# frozen_string_literal: true

require 'spec_helper'
require_relative '../../../../fixtures/ollama_wire'
require 'legion/extensions/llm/ollama/translator'

RSpec.describe Legion::Extensions::Llm::Ollama::Translator do
  subject(:translator) { described_class.new }

  describe 'native wire responses and independent canonical expectations' do
    OllamaWireFixtures::CASES.reject { |name, _| name.include?('streaming') }.each do |name, fixture|
      it "preserves all canonical fields for #{name}" do
        response = translator.parse_response(fixture.fetch(:wire))
        expected = Legion::Extensions::Llm::Canonical::Response.from_hash(fixture.fetch(:expected))
        expect(response).to be_a(Legion::Extensions::Llm::Canonical::Response)
        expect(response.to_h).to eq(expected.to_h)
      end
    end
  end

  describe 'native wire frames and independent canonical expectations' do
    OllamaWireFixtures::CASES.select { |name, _| name.include?('streaming') }.each do |name, fixture|
      it "preserves all canonical fields for #{name}" do
        chunks = fixture.fetch(:wire).flat_map { |frame| Array(translator.parse_chunk(frame)) }
        expected = fixture.fetch(:expected).fetch(:chunks).map do |fields|
          Legion::Extensions::Llm::Canonical::Chunk.from_hash(fields)
        end
        expect(chunks).to all(be_a(Legion::Extensions::Llm::Canonical::Chunk))
        expect(chunks.map(&:to_h)).to eq(expected.map(&:to_h))
      end
    end
  end

  { 'text' => 'simple_text', 'thinking' => 'thinking' }.each do |stream_name, response_name|
    it "matches accumulated native #{stream_name} chunks with the native non-streaming response" do
      frames = OllamaWireFixtures::CASES.fetch("canonical_streaming_#{stream_name}_chunks").fetch(:wire)
      wire = OllamaWireFixtures::CASES.fetch("canonical_#{response_name}_response").fetch(:wire)
      accumulator = Legion::Extensions::Llm::StreamAccumulator.new
      frames.flat_map { |frame| Array(translator.parse_chunk(frame)) }.each { |chunk| accumulator.add(chunk) }
      response = translator.parse_response(wire)
      aggregate = accumulator.to_response(model: 'example')
      expect(aggregate.text).to eq(response.text)
      expect(aggregate.thinking&.to_h).to eq(response.thinking&.to_h)
      expect(aggregate.usage.to_h).to eq(response.usage.to_h)
      expect(aggregate.stop_reason).to eq(response.stop_reason)
    end
  end

  describe '#render_request thinking config' do
    let(:base_request_hash) do
      {
        messages: [{ role: 'user', content: 'hello' }],
        stream: false,
        metadata: { model: 'qwen3:8b' }
      }
    end

    it 'emits think: true when Thinking::Config is enabled' do
      thinking = Legion::Extensions::Llm::Canonical::Thinking::Config.build(enabled: true, effort: 'medium')
      request = Legion::Extensions::Llm::Canonical::Request.from_hash(base_request_hash.merge(thinking: thinking.to_h))
      wire = translator.render_request(request)

      expect(wire[:think]).to be(true)
    end

    it 'emits think: false when Thinking::Config is disabled' do
      thinking = Legion::Extensions::Llm::Canonical::Thinking::Config.build(enabled: false)
      request = Legion::Extensions::Llm::Canonical::Request.from_hash(base_request_hash.merge(thinking: thinking.to_h))
      wire = translator.render_request(request)

      expect(wire[:think]).to be(false)
    end

    it 'omits think key when no thinking config is set' do
      request = Legion::Extensions::Llm::Canonical::Request.from_hash(base_request_hash)
      wire = translator.render_request(request)

      expect(wire).not_to have_key(:think)
    end
  end

  [nil, false, true].each do |enabled|
    it "uses one native projection for both request hooks with thinking #{enabled.inspect}" do
      thinking = if enabled.nil?
                   nil
                 else
                   Legion::Extensions::Llm::Canonical::Thinking::Config.build(enabled: enabled)
                 end
      messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hello')]
      params = Legion::Extensions::Llm::Canonical::Params.build(temperature: 0.2)
      request = Legion::Extensions::Llm::Canonical::Request.build(messages: messages, params: params,
                                                                  thinking: thinking, metadata: { model: 'alias' })
      provider = Legion::Extensions::Llm::Ollama::Provider.new({})
      direct = provider.render_payload(messages, model: 'alias', stream: false, params: params, tools: {},
                                                 thinking: thinking, schema: nil, tool_prefs: nil)
      expect(direct).to eq(translator.render_request(request))
      if enabled.nil?
        expect(direct).not_to have_key(:think)
      else
        expect(direct[:think]).to be(enabled)
      end
    end
  end

  it 'renders canonical assistant tool history and the matching named result' do
    call = Legion::Extensions::Llm::Canonical::ToolCall.build(id: 'call_1', name: 'lookup', arguments: { q: 'one' })
    messages = [
      Legion::Extensions::Llm::Canonical::Message.build(role: :assistant, tool_calls: [call]),
      Legion::Extensions::Llm::Canonical::Message.build(role: :tool, name: 'lookup',
                                                        tool_call_id: 'call_1', content: 'found')
    ]
    request = Legion::Extensions::Llm::Canonical::Request.build(messages: messages)
    expected = [
      { role: 'assistant', content: '',
        tool_calls: [{ id: 'call_1', function: { name: 'lookup', arguments: { q: 'one' } } }] },
      { role: 'tool', content: 'found', tool_name: 'lookup', tool_call_id: 'call_1' }
    ]
    expect(translator.render_request(request)[:messages]).to eq(expected)
  end

  it 'preserves a single admitted canonical image without leaking its representation into text' do
    image = Legion::Extensions::Llm::Canonical::ContentBlock.image(data: 'aGk=', media_type: 'image/png')
    message = Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: image)
    request = Legion::Extensions::Llm::Canonical::Request.build(messages: [message])
    expect(translator.render_request(request)[:messages]).to eq([{ role: 'user', content: '', images: ['aGk='] }])
  end

  describe '#options_for' do
    it 'does not reference max_thinking_tokens on Canonical::Params' do
      params = Legion::Extensions::Llm::Canonical::Params.build(temperature: 0.5)
      expect(params).not_to respond_to(:max_thinking_tokens)

      # Should not raise NoMethodError
      expect { translator.options_for(params) }.not_to raise_error
    end
  end

  describe '#render_request structured output' do
    let(:base_request_hash) do
      {
        messages: [{ role: 'user', content: 'hello' }],
        stream: false,
        metadata: { model: 'qwen3:8b' }
      }
    end

    it 'unwraps the canonical json_schema envelope into the Ollama format key' do
      schema = {
        type: 'json_schema',
        json_schema: {
          name: 'review',
          schema: { type: 'object', properties: { ok: { type: 'boolean' } }, required: ['ok'] }
        }
      }
      params = Legion::Extensions::Llm::Canonical::Params.build(response_format: schema)
      request = Legion::Extensions::Llm::Canonical::Request.from_hash(base_request_hash.merge(params: params.to_h))
      wire = translator.render_request(request)

      expect(wire[:format]).to eq(type: 'object', properties: { ok: { type: 'boolean' } }, required: ['ok'])
    end

    it 'omits the format key when no response_format is present' do
      request = Legion::Extensions::Llm::Canonical::Request.from_hash(base_request_hash)
      wire = translator.render_request(request)

      expect(wire).not_to have_key(:format)
    end
  end

  describe '#response_format_for' do
    it 'extracts the raw schema from the canonical json_schema envelope' do
      format = {
        type: 'json_schema',
        json_schema: {
          name: 'score',
          schema: { type: 'object', properties: { v: { type: 'integer' } } }
        }
      }
      expect(translator.response_format_for(params: nil, schema: format)).to eq(
        type: 'object', properties: { v: { type: 'integer' } }
      )
    end

    it 'returns the raw schema unchanged when no envelope wraps it' do
      raw = { type: 'object', properties: { x: { type: 'string' } } }
      expect(translator.response_format_for(params: nil, schema: raw)).to eq(raw)
    end

    it 'maps json_object type to the bare "json" string' do
      expect(translator.response_format_for(params: nil, schema: { type: 'json_object' })).to eq('json')
    end

    it 'returns nil for text type' do
      expect(translator.response_format_for(params: nil, schema: { type: 'text' })).to be_nil
    end

    it 'reads response_format from Canonical::Params when no schema kwarg is given' do
      params = Legion::Extensions::Llm::Canonical::Params.build(
        response_format: { type: 'json_schema', json_schema: { schema: { type: 'object' } } }
      )
      expect(translator.response_format_for(params: params)).to eq(type: 'object')
    end

    it 'prefers the explicit schema kwarg over Params response_format' do
      params = Legion::Extensions::Llm::Canonical::Params.build(response_format: { type: 'json_object' })
      explicit = { type: 'object', properties: {} }
      expect(translator.response_format_for(params: params, schema: explicit)).to eq(explicit)
    end

    it 'returns nil when both params and schema are absent' do
      expect(translator.response_format_for(params: nil)).to be_nil
    end
  end
end
