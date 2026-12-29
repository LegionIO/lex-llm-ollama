# frozen_string_literal: true

require 'spec_helper'

RSpec.describe Legion::Extensions::Llm::Ollama::Helpers::Callable do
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
    messages = [
      Legion::Extensions::Llm::Canonical::Message.build(role: :system, content: 'authoritative system'),
      Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hello')
    ]

    callable.chat(messages, model: 'qwen3:8b')

    expect(captured.one?).to be(true)
    expect(captured.first[:path]).to eq('/api/chat')
    expect(captured.first[:payload][:messages]).to eq(
      [
        { role: 'system', content: 'authoritative system' },
        { role: 'user', content: 'hello' }
      ]
    )
  ensure
    callable&.disconnect
  end

  it 'forwards submit_once as a named Provider kwarg, not folded into Canonical::Params' do
    provider = Legion::Extensions::Llm::Ollama::Provider.new(base_url: 'http://127.0.0.1:11435')
    received_kwargs = nil
    allow(provider).to receive(:chat) do |_messages, **kwargs|
      received_kwargs = kwargs
      Legion::Extensions::Llm::Canonical::Response.build(
        text: 'ok', tool_calls: [], usage: nil, stop_reason: :end_turn, model: 'qwen3:8b'
      )
    end
    callable = described_class.new(
      instance_cfg: { base_url: 'http://127.0.0.1:11435' },
      logger: Logger.new(File::NULL),
      provider: provider
    )
    messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]

    callable.chat(messages, model: 'qwen3:8b', submit_once: true)

    expect(received_kwargs[:submit_once]).to be(true)
    # submit_once must NOT appear inside the Canonical::Params
    params = received_kwargs[:params]
    expect(params).to be_a(Legion::Extensions::Llm::Canonical::Params)
    expect(params.to_h).not_to have_key(:submit_once)
  ensure
    callable&.disconnect
  end
end
