# frozen_string_literal: true

require 'spec_helper'
require 'faraday/adapter/test'

RSpec.describe Legion::Extensions::Llm::Ollama::Helpers::Callable do
  let(:unsupported_values) { [true, false, nil] }

  it 'renders Task-01 folded system content as the leading Ollama system message' do
    captured = []
    connection = Object.new
    connection.define_singleton_method(:post) do |path, payload, &request_block|
      captured << { path: path, payload: payload }
      request_block&.call(Struct.new(:headers).new({}))
      Struct.new(:body).new(
        {
          'model' => 'qwen3:8b',
          'message' => { 'role' => 'assistant', 'content' => 'ok' },
          'done' => true
        }
      )
    end
    connection.define_singleton_method(:close) { true }
    provider = Legion::Extensions::Llm::Ollama::Provider.new(base_url: 'http://127.0.0.1:11435')
    provider.instance_variable_set(:@connection, connection)
    callable = described_class.new(
      instance_cfg: { base_url: 'http://127.0.0.1:11435' },
      logger: Logger.new(File::NULL),
      provider: provider
    )
    tool_call = Legion::Extensions::Llm::Canonical::ToolCall.build(id: 'call_1', name: 'lookup',
                                                                   arguments: { q: 'one' })
    messages = [
      Legion::Extensions::Llm::Canonical::Message.build(role: :system, content: 'authoritative system'),
      Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hello'),
      Legion::Extensions::Llm::Canonical::Message.build(role: :assistant, tool_calls: [tool_call]),
      Legion::Extensions::Llm::Canonical::Message.build(role: :tool, content: 'found', name: 'lookup',
                                                        tool_call_id: 'call_1')
    ]

    callable.chat(messages, model: 'qwen3:8b')

    expect(captured.one?).to be(true)
    expect(captured.first[:path]).to eq('/api/chat')
    expect(captured.first[:payload][:messages]).to eq(
      [
        { role: 'system', content: 'authoritative system' },
        { role: 'user', content: 'hello' },
        { role: 'assistant', content: '',
          tool_calls: [{ id: 'call_1', function: { name: 'lookup', arguments: { q: 'one' } } }] },
        { role: 'tool', content: 'found', tool_name: 'lookup', tool_call_id: 'call_1' }
      ]
    )
  ensure
    callable&.disconnect
  end

  [:omitted, nil, 0, 1].each do |retry_limit|
    it "preserves #{retry_limit.inspect} retries and explicit timeouts through the real connection" do
      attempts = 0
      timeouts = []
      idle_timeouts = []
      budget = retry_limit.is_a?(Integer) ? retry_limit : 2 # Unchanged Faraday default for omitted/nil controls.
      stubs = Faraday::Adapter::Test::Stubs.new do |stub|
        stub.post('/api/chat') do |env|
          attempts += 1
          timeouts << [env.request.timeout, env.request.open_timeout]
          raise Faraday::TimeoutError, 'offline lost response' if attempts <= budget + 1

          body = Legion::JSON.dump({ message: { content: 'ok' }, done: true })
          if env.request.on_data
            idle_timeouts << env.request.read_timeout
            env.request.on_data.call("#{body}\n", body.bytesize + 1, Faraday::Env.new(status: 200))
          end
          [200, { 'content-type' => 'application/json' }, body]
        end
      end
      allow(Faraday).to receive(:new).and_wrap_original do |constructor, *args, **kwargs, &block|
        connection = constructor.call(*args, **kwargs, &block)
        connection.adapter(:test, stubs)
        allow(connection).to receive(:run_request).and_call_original
        connection
      end
      config = { endpoint: 'http://offline.invalid', request_timeout: 19, open_timeout: 3, stream_idle_timeout: 7,
                 retry_interval: 0, retry_interval_randomness: 0, retry_backoff_factor: 1 }
      config[:max_retries] = retry_limit unless retry_limit == :omitted
      callable = described_class.new(instance_cfg: config.freeze)
      messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]
      expect { callable.chat(messages, model: 'example') }.to raise_error(Faraday::TimeoutError)
      expect(attempts).to eq(budget + 1)
      expect(callable.chat(messages, model: 'example').text).to eq('ok')
      expect(attempts).to eq(budget + 2)
      expect(callable.stream_chat(messages, model: 'example') { |_chunk| nil }.text).to eq('ok')
      expect(idle_timeouts).to eq([7])
      expect(timeouts).to all(eq([19, 3]))
    ensure
      callable&.disconnect
    end
  end

  %i[chat stream_chat].each do |operation|
    it "rejects unsupported submit_once on #{operation} before provider dispatch" do
      provider = Legion::Extensions::Llm::Ollama::Provider.new(base_url: 'http://127.0.0.1:11435')
      callable = described_class.new(instance_cfg: {}, provider: provider)
      messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]
      allow(provider).to receive(operation)

      unsupported_values.each do |value|
        expect do
          callable.public_send(operation, messages, model: 'qwen3:8b', submit_once: value)
        end.to raise_error(ArgumentError, /submit_once is not supported/)
      end
      expect(provider).not_to have_received(operation)
    ensure
      callable&.disconnect
    end
  end
end
