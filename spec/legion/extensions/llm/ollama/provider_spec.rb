# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/llm/ollama/provider'

RSpec.describe Legion::Extensions::Llm::Ollama::Provider do
  subject(:provider) { described_class.new(config) }

  let(:config) do
    { base_url: 'http://127.0.0.1:11434', request_timeout: 60, stream_timeout: 300,
      instance_id: :default, tier: :local, transport: :http }
  end

  # -----------------------------------------------------------------------
  # Helpers shared across streaming examples
  # -----------------------------------------------------------------------
  def ndjson(obj)
    "#{Legion::JSON.dump(obj)}\n"
  end

  def build_chunk(data)
    provider.send(:build_chunk, data)
  end

  def stub_response(body)
    instance_double(Faraday::Response, body: body)
  end

  def completion_response(content:, model: 'qwen3:latest', thinking: nil, tokens: [10, 5],
                          done: nil, tool_calls: nil, **)
    message = { 'role' => 'assistant', 'content' => content }
    message['thinking'] = thinking if thinking
    message['tool_calls'] = tool_calls if tool_calls
    body = {
      'model' => model,
      'message' => message,
      'prompt_eval_count' => tokens[0],
      'eval_count' => tokens[1]
    }
    body['done'] = done if done
    body['done_reason'] = 'stop' if done
    provider.send(:parse_completion_response, stub_response(body))
  end

  # -----------------------------------------------------------------------
  # One chunk-parse boundary — build_chunk (08 R2, asserted by type)
  # -----------------------------------------------------------------------
  describe '#build_chunk' do
    it 'returns a Canonical::Chunk text delta with the wire content' do
      chunk = build_chunk('message' => { 'content' => 'word' })
      expect(chunk).to be_a(Legion::Extensions::Llm::Canonical::Chunk)
      expect(chunk).to be_text_delta
      expect(chunk.delta).to eq('word')
    end

    it 'returns a Canonical::Chunk thinking delta when the thinking field is present' do
      chunk = build_chunk('message' => { 'content' => '', 'thinking' => 'reasoning' })
      expect(chunk).to be_thinking_delta
      expect(chunk.delta).to eq('reasoning')
    end

    it 'returns a Canonical::Chunk tool-call delta carrying the accumulator fragment' do
      tc = [{ 'function' => { 'name' => 'greet', 'arguments' => { 'name' => 'world' } } }]
      chunk = build_chunk('message' => { 'content' => '', 'tool_calls' => tc })
      expect(chunk).to be_tool_call_delta
      expect(chunk.tool_call).to be_a(Hash)
      expect(chunk.tool_call[:name]).to eq('greet')
      expect(chunk.tool_call[:arguments]).to be_a(String)
      expect(Legion::JSON.load(chunk.tool_call[:arguments])).to eq(name: 'world')
    end

    it 'returns a done chunk with usage and stop reason on the final wire line' do
      chunk = build_chunk('message' => { 'content' => '' }, 'done' => true, 'done_reason' => 'stop',
                          'prompt_eval_count' => 7, 'eval_count' => 4)
      expect(chunk).to be_done
      expect(chunk.stop_reason).to eq(:end_turn)
      expect(chunk.usage.input_tokens).to eq(7)
      expect(chunk.usage.output_tokens).to eq(4)
    end
  end

  # -----------------------------------------------------------------------
  # NDJSON request framing under the inherited canonical stream callback.
  # -----------------------------------------------------------------------
  describe '#build_on_data_handler' do
    let(:emitted) { [] }
    let(:handler) { provider.send(:handle_stream) { |chunk| emitted << chunk } }

    def feed(handler, bytes)
      handler.call(bytes, bytes.bytesize, Faraday::Env.new(status: 200))
    end

    it 'emits complete native lines as canonical chunks in order' do
      feed(handler, ndjson(message: { content: 'a' }) + ndjson(message: { content: 'b' }))
      expect(emitted).to all(be_a(Legion::Extensions::Llm::Canonical::Chunk))
      expect(emitted.map(&:delta)).to eq(%w[a b])
    end

    it 'retains the native Faraday 1 callback shape through the shared handler' do
      frames = []
      callback = Legion::Extensions::Llm::Ollama::Helpers::NdjsonStream.new(
        on_frame: frames.method(:push), on_error: provider.method(:handle_json_error_chunk),
        on_failed_response: provider.method(:handle_failed_response), faraday_v1: true
      )
      bytes = ndjson(message: { content: 'legacy callback' })
      callback.call(bytes, bytes.bytesize)
      expect(frames).to eq([{ message: { content: 'legacy callback' } }])
    end

    it 'holds a partial line until the remaining bytes arrive' do
      feed(handler, '{"message":{"con')
      expect(emitted).to be_empty
      feed(handler, %(tent":"world"}}\n))
      expect(emitted.map(&:delta)).to eq(['world'])
    end

    it 'keeps framing state independent for interleaved requests on the same provider' do
      other = []
      other_handler = provider.send(:handle_stream) { |chunk| other << chunk }
      feed(handler, '{"message":{"content":"fir')
      feed(other_handler, ndjson(message: { content: 'second' }))
      feed(handler, 'st"}}')
      handler.finish
      other_handler.finish
      expect(emitted.map(&:delta)).to eq(['first'])
      expect(other.map(&:delta)).to eq(['second'])
    end

    it 'skips blank lines without dropping native data' do
      feed(handler, "\n\n#{ndjson(message: { content: 'valid' })}")
      expect(emitted.map(&:delta)).to eq(['valid'])
    end

    it 'raises the existing parse error for malformed complete frames' do
      expect { feed(handler, "not json\n") }.to raise_error(Legion::JSON::ParseError)
    end
  end

  # -----------------------------------------------------------------------
  # Streaming contract — stream_response (05 O5, 08 R2)
  # -----------------------------------------------------------------------
  describe '#stream_response' do
    def fake_streaming_connection(lines, status: 200, **)
      connection = Object.new
      connection.define_singleton_method(:post) do |_path, _payload, &request_block|
        req = Struct.new(:headers, :options).new({}, Struct.new(:on_data).new(nil))
        request_block&.call(req)
        env = Faraday::Env.new
        env.status = status
        lines.each { |line| req.options.on_data.call(line, line.bytesize, env) }
        nil
      end
      connection
    end

    # Drives the PUBLIC funnel (stream_chat -> complete -> render_payload ->
    # stream_response) so the whole production path executes; the fake
    # connection replaces only the HTTP boundary.
    def run_stream(lines, status: 200, **)
      provider.instance_variable_set(:@connection, fake_streaming_connection(lines, status: status))
      chunks = []
      messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]
      response = provider.stream_chat(messages, model: 'qwen3:8b') { |chunk| chunks << chunk }
      [response, chunks]
    end

    it 'yields Canonical::Chunk and ends in exactly one done chunk' do
      _response, chunks = run_stream(
        [
          ndjson('message' => { 'content' => 'hel' }),
          ndjson('message' => { 'content' => 'lo' }),
          ndjson('message' => { 'content' => '' }, 'done' => true, 'done_reason' => 'stop',
                 'prompt_eval_count' => 7, 'eval_count' => 4)
        ]
      )

      expect(chunks).to all(be_a(Legion::Extensions::Llm::Canonical::Chunk))
      expect(chunks.count(&:done?)).to eq(1)
      expect(chunks.last).to be_done
    end

    it 'returns the accumulated Canonical::Response (assembled by the shared accumulator)' do
      response, = run_stream(
        [
          ndjson('message' => { 'content' => 'hel' }),
          ndjson('message' => { 'content' => 'lo' }),
          ndjson('message' => { 'content' => '' }, 'done' => true, 'done_reason' => 'stop',
                 'prompt_eval_count' => 7, 'eval_count' => 4)
        ]
      )

      expect(response).to be_a(Legion::Extensions::Llm::Canonical::Response)
      expect(response.text).to eq('hello')
      expect(response.model).to eq('qwen3:8b')
      expect(response.stop_reason).to eq(:end_turn)
      expect(response.usage.input_tokens).to eq(7)
      expect(response.usage.output_tokens).to eq(4)
    end

    it 'assembles thinking deltas from the wire thinking field' do
      response, = run_stream(
        [
          ndjson('message' => { 'content' => '', 'thinking' => 'step 1' }),
          ndjson('message' => { 'content' => '', 'thinking' => ' step 2' }),
          ndjson('message' => { 'content' => 'answer' }, 'done' => true, 'done_reason' => 'stop')
        ]
      )

      expect(response.text).to eq('answer')
      expect(response.thinking).to be_a(Legion::Extensions::Llm::Canonical::Thinking)
      expect(response.thinking.content).to eq('step 1 step 2')
    end

    it 'retains every tool call and co-present text/thinking from a native frame' do
      calls = [
        { function: { index: 0, name: 'lookup', arguments: { q: 'one' } } },
        { function: { index: 1, name: 'lookup', arguments: { q: 'two' } } },
        { id: 'wire_3', function: { index: 2, name: 'lookup', arguments: { q: 'three' } } }
      ]
      response, chunks = run_stream([
                                      ndjson(message: { content: 'answer', thinking: 'reasoning', tool_calls: calls },
                                             done: true, done_reason: 'stop', prompt_eval_count: 7, eval_count: 4)
                                    ])
      expect(response.text).to eq('answer')
      expect(response.thinking.content).to eq('reasoning')
      expect(response.tool_calls.map(&:arguments)).to eq([{ 'q' => 'one' }, { 'q' => 'two' }, { 'q' => 'three' }])
      expect(response.tool_calls.map(&:id).uniq.size).to eq(3)
      expect(response.tool_calls.last.id).to eq('wire_3')
      expect(chunks.select(&:tool_call_delta?).map { |chunk| chunk.tool_call[:index] }).to eq([0, 1, 2])
      expect(chunks.count(&:done?)).to eq(1)
      expect(response.usage.input_tokens).to eq(7)
    end

    it 'preserves existing string fragments and their native function indexes' do
      calls = [
        { id: 'a', function: { index: 0, name: 'lookup', arguments: '{"q":' } },
        { id: 'b', function: { index: 1, name: 'lookup', arguments: '{"q":' } },
        { function: { index: 0, arguments: '"one"}' } },
        { function: { index: 1, arguments: '"two"}' } }
      ]
      frames = calls.map { |call| ndjson(message: { tool_calls: [call] }) }
      response, = run_stream(frames + [ndjson(done: true, done_reason: 'stop')])
      expect(response.tool_calls.map(&:id)).to eq(%w[a b])
      expect(response.tool_calls.map(&:arguments)).to eq([{ 'q' => 'one' }, { 'q' => 'two' }])
    end

    it 'drains a split final frame without a newline before publishing the terminal chunk' do
      line = ndjson(message: { content: 'tail' }, done: true, done_reason: 'stop',
                    prompt_eval_count: 7, eval_count: 4).chomp
      response, chunks = run_stream([line[0, 17], line[17..]])
      expect(response.text).to eq('tail')
      expect(response.usage.output_tokens).to eq(4)
      expect(chunks.count(&:done?)).to eq(1)
      expect(chunks.last).to be_done
    end

    it 'raises for a truncated final frame before successful terminal publication' do
      frames = [ndjson(message: { content: 'partial' }), '{"message":']
      provider.instance_variable_set(:@connection, fake_streaming_connection(frames))
      chunks = []
      messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]
      expect do
        provider.stream_chat(messages, model: 'example') { |chunk| chunks << chunk }
      end.to raise_error(Legion::JSON::ParseError)
      expect(chunks.count(&:error?)).to eq(1)
      expect(chunks).not_to include(be_done)
    end

    it 'does not emit a second terminal signal when the done callback itself raises' do
      provider.instance_variable_set(:@connection, fake_streaming_connection([ndjson(done: true, done_reason: 'stop')]))
      chunks = []
      messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]
      expect do
        provider.stream_chat(messages, model: 'example') do |chunk|
          chunks << chunk
          raise 'terminal callback failed' if chunk.done?
        end
      end.to raise_error(RuntimeError, 'terminal callback failed')
      expect(chunks.count(&:done?)).to eq(1)
      expect(chunks).not_to include(be_error)
    end

    it 'ends malformed-frame failure with an error chunk and raise, never successful done' do
      provider.instance_variable_set(:@connection, fake_streaming_connection(["not json\n"]))
      chunks = []
      messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]
      expect do
        provider.stream_chat(messages, model: 'example') { |chunk| chunks << chunk }
      end.to raise_error(Legion::JSON::ParseError)
      expect(chunks.count(&:error?)).to eq(1)
      expect(chunks).not_to include(be_done)
    end

    [true, false].each do |newline|
      it "reports native in-band errors without a successful terminal chunk (newline: #{newline})" do
        line = ndjson(error: 'Server busy')
        line = line.chomp unless newline
        chunks = []
        provider.instance_variable_set(:@connection, fake_streaming_connection([line]))
        messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]
        expect do
          provider.stream_chat(messages, model: 'qwen3:8b') { |chunk| chunks << chunk }
        end.to raise_error(Legion::Extensions::Llm::ServerError)
        expect(chunks.count(&:error?)).to eq(1)
        expect(chunks).not_to include(be_done)
      end
    end

    it 'raises the typed error and emits an error chunk on a non-200 stream' do
      chunks = []
      error_lines = [ndjson('error' => 'Server busy')]
      provider.instance_variable_set(:@connection, fake_streaming_connection(error_lines, status: 503))
      messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]
      expect do
        provider.stream_chat(messages, model: 'qwen3:8b') { |chunk| chunks << chunk }
      end.to raise_error(Legion::Extensions::Llm::ServerError)

      expect(chunks.last).to be_a(Legion::Extensions::Llm::Canonical::Chunk)
      expect(chunks.last).to be_error
    end
  end

  # -----------------------------------------------------------------------
  # One response-parse boundary — parse_completion_response (08 R2, by type)
  # -----------------------------------------------------------------------
  describe '#parse_completion_response' do
    it 'returns a Canonical::Response with think tags stripped into thinking' do
      msg = completion_response(content: 'step by step
</think>
final answer')
      expect(msg).to be_a(Legion::Extensions::Llm::Canonical::Response)
      expect(msg.text).to eq('final answer')
      expect(msg.thinking).to be_a(Legion::Extensions::Llm::Canonical::Thinking)
      expect(msg.thinking.content).to eq('step by step')
    end

    it 'populates thinking from message-level thinking metadata' do
      msg = completion_response(content: 'answer', thinking: 'metadata reasoning')
      expect(msg.text).to eq('answer')
      expect(msg.thinking.content).to eq('metadata reasoning')
    end

    it 'returns nil thinking when content has no think tags and no metadata' do
      msg = completion_response(content: 'plain response')
      expect(msg.thinking).to be_nil
      expect(msg.text).to eq('plain response')
    end

    it 'records usage from prompt_eval_count and eval_count' do
      msg = completion_response(content: 'ok', tokens: [12, 6])
      expect(msg.usage).to be_a(Legion::Extensions::Llm::Canonical::Usage)
      expect(msg.usage.input_tokens).to eq(12)
      expect(msg.usage.output_tokens).to eq(6)
    end

    it 'gives separate canonical identities to repeated id-less native function calls' do
      calls = %w[one two].map { |value| { 'function' => { 'name' => 'lookup', 'arguments' => { 'q' => value } } } }
      response = completion_response(content: '', tool_calls: calls)
      expect(response.tool_calls.map(&:id).uniq.size).to eq(2)
      expect(response.tool_calls.map(&:arguments)).to eq([{ 'q' => 'one' }, { 'q' => 'two' }])
    end

    it 'maps the done_reason wire spelling to the canonical stop reason' do
      msg = completion_response(content: 'ok', done: true)
      expect(msg.stop_reason).to eq(:end_turn)
    end

    it 'parses structured tool calls into Array<Canonical::ToolCall>' do
      tc = [{ 'function' => { 'name' => 'lookup', 'arguments' => { 'q' => 'foo' } } }]
      msg = completion_response(content: '', tool_calls: tc)
      expect(msg.tool_call?).to be(true)
      expect(msg.tool_calls).to all(be_a(Legion::Extensions::Llm::Canonical::ToolCall))
      expect(msg.tool_calls.first.name).to eq('lookup')
      expect(msg.tool_calls.first.arguments).to eq('q' => 'foo')
    end
  end

  # -----------------------------------------------------------------------
  # Render boundary — render_payload (08 R1: renders FROM canonical values)
  # -----------------------------------------------------------------------
  describe '#render_payload' do
    def render(messages, **overrides)
      kwargs = {
        tools: {}, params: nil, model: 'qwen3:8b', stream: false, schema: nil,
        thinking: nil, tool_prefs: nil
      }.merge(overrides)
      provider.send(:render_payload, messages, **kwargs)
    end

    let(:user_message) { Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hello') }

    it 'renders canonical params into the Ollama options wire keys' do
      params = Legion::Extensions::Llm::Canonical::Params.build(temperature: 0.2, max_tokens: 1024)
      payload = render([user_message], params: params)
      expect(payload[:options]).to eq(temperature: 0.2, num_predict: 1024)
    end

    it 'renders empty options and leaves unspecified thinking to the backend' do
      payload = render([user_message])
      expect(payload[:options]).to eq({})
      expect(payload).not_to have_key(:think)
    end

    it 'renders think: true for an enabled Thinking::Config' do
      thinking = Legion::Extensions::Llm::Canonical::Thinking::Config.build(effort: 'medium')
      payload = render([user_message], thinking: thinking)
      expect(payload[:think]).to be(true)
    end

    it 'renders canonical messages in the Ollama message format' do
      payload = render([user_message])
      expect(payload[:messages]).to eq([{ role: 'user', content: 'hello' }])
      expect(payload[:model]).to eq('qwen3:8b')
      expect(payload[:stream]).to be(false)
    end

    it 'renders image content blocks as the Ollama images array, not the content string' do
      image = Legion::Extensions::Llm::Canonical::ContentBlock.image(data: 'aGk=', media_type: 'image/png')
      message = Legion::Extensions::Llm::Canonical::Message.build(
        role: :user, content: [Legion::Extensions::Llm::Canonical::ContentBlock.text('hi'), image]
      )
      payload = render([message])
      expect(payload[:messages].first[:content]).to eq('hi')
      expect(payload[:messages].first[:images]).to eq(['aGk='])

      single = Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: image)
      expect(render([single])[:messages].first).to eq(role: 'user', content: '', images: ['aGk='])
    end

    it 'renders tool-role messages with their tool_call_id' do
      message = Legion::Extensions::Llm::Canonical::Message.build(
        role: :tool, content: 'result', tool_call_id: 'call_1'
      )
      payload = render([message])
      expect(payload[:messages].first).to eq(role: 'tool', content: 'result', tool_call_id: 'call_1')
    end

    context 'with structured output (Executor-shaped response_format)' do
      let(:json_schema) do
        {
          type: 'json_schema',
          json_schema: {
            name: 'review',
            schema: {
              type: 'object',
              properties: { score: { type: 'integer' }, summary: { type: 'string' } },
              required: %w[score summary]
            }
          }
        }
      end

      it 'unwraps the canonical json_schema envelope into the raw schema for the Ollama format key' do
        params = Legion::Extensions::Llm::Canonical::Params.build(response_format: json_schema)
        payload = render([user_message], params: params)

        expect(payload[:format]).to eq(
          type: 'object',
          properties: { score: { type: 'integer' }, summary: { type: 'string' } },
          required: %w[score summary]
        )
      end

      it 'renders the raw schema directly when passed as the schema kwarg (legacy path)' do
        raw_schema = { type: 'object', properties: { name: { type: 'string' } } }
        payload = render([user_message], schema: raw_schema)

        expect(payload[:format]).to eq(raw_schema)
      end

      it 'renders json_object type as the bare "json" string' do
        params = Legion::Extensions::Llm::Canonical::Params.build(
          response_format: { type: 'json_object' }
        )
        payload = render([user_message], params: params)

        expect(payload[:format]).to eq('json')
      end

      it 'omits the format key when response_format type is text' do
        params = Legion::Extensions::Llm::Canonical::Params.build(
          response_format: { type: 'text' }
        )
        payload = render([user_message], params: params)

        expect(payload).not_to have_key(:format)
      end

      it 'omits the format key when neither schema nor response_format is present' do
        payload = render([user_message])
        expect(payload).not_to have_key(:format)
      end
    end
  end
end
