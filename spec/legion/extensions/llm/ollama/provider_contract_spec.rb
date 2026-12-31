# frozen_string_literal: true

require 'spec_helper'
require 'legion/extensions/llm/ollama/provider'

RSpec.describe Legion::Extensions::Llm::Ollama::Provider do
  # 0.8.0 funnel law (08 F3): the base Provider defines the canonical
  # completion entry points (positional `messages` + kwargs). The gem must
  # inherit the funnel unchanged, and must not add positional canonical
  # arguments to the methods it does define.
  it 'inherits the 0.8.0 completion funnel from the base without redefining it' do
    %i[chat stream_chat complete].each do |method_name|
      owner = described_class.instance_method(method_name).owner
      expect(owner).to eq(Legion::Extensions::Llm::Provider),
                       "#{method_name} must be the base 0.8.0 funnel, not a gem redefinition"
    end
  end

  it 'does not expose positional canonical arguments on its own methods' do
    canonical_methods.each { |method_name| expect_keyword_compatible(method_name) }
  end

  def canonical_methods = %i[embed image discover_offerings health count_tokens]

  def expect_keyword_compatible(method_name)
    return unless described_class.method_defined?(method_name)

    params = described_class.instance_method(method_name).parameters
    expect(params).not_to include(%i[req messages]), "#{method_name} still has positional messages"
    expect(params).not_to include(%i[req text]), "#{method_name} still has positional text"
    expect(params).not_to include(%i[req prompt]), "#{method_name} still has positional prompt"
  end
  it 'uses native live extension settings with the correct gem namespace' do
    provider = described_class.new(base_url: 'http://offline.invalid')
    settings = Legion::Settings.loader.settings[:extensions][:llm][:ollama]
    settings[:keep_alive] = '5m'
    expect(provider.settings).to equal(settings)
    expect(provider.ollama_keep_alive).to eq('5m')
  ensure
    provider&.disconnect
  end

  it 'preserves standalone endpoint defaults without fabricating a configured instance' do
    settings = Legion::Settings.loader.settings[:extensions][:llm][:ollama]
    previous = settings.delete(:instances)
    provider = described_class.new({})
    expect(provider.api_base).to eq('http://127.0.0.1:11434')
    expect(Legion::Extensions::Llm::Ollama.discover_instances).to eq({})
  ensure
    settings[:instances] = previous
    provider&.disconnect
  end

  it 'rejects noncanonical sampling input before any native HTTP submission' do
    provider = described_class.new(base_url: 'http://offline.invalid')
    allow(provider.connection).to receive(:post)
    messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]
    expect { provider.chat(messages, model: 'example', params: { temperature: 0.1 }) }
      .to raise_error(ArgumentError, /Canonical::Params/)
    expect(provider.connection).not_to have_received(:post)
  ensure
    provider&.disconnect
  end

  it 'retains central model deny enforcement before ordinary public HTTP inference' do
    provider = described_class.new(base_url: 'http://offline.invalid', model_blacklist: ['inactive'])
    allow(provider.connection).to receive(:post)
    messages = [Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'hi')]

    expect { provider.chat(messages, model: 'inactive') }.to raise_error(Legion::Extensions::Llm::ModelNotAllowedError)
    expect(provider.connection).not_to have_received(:post)
  ensure
    provider&.disconnect
  end

  it 'retains native canonical validation on the count operation without a second callable check' do
    callable = Legion::Extensions::Llm::Ollama::Helpers::Callable.new(instance_cfg: {})
    expect { callable.count_tokens(messages: [{ role: :user, content: 'hi' }], model: 'example') }
      .to raise_error(ArgumentError, /Canonical::Message/)
  ensure
    callable&.disconnect
  end

  it 'retains no explicit owned private implementation methods and accepts additive keyword context' do
    owners = [described_class, Legion::Extensions::Llm::Ollama::Translator,
              Legion::Extensions::Llm::Ollama::Helpers::Callable,
              Legion::Extensions::Llm::Ollama::Helpers::Discovery,
              Legion::Extensions::Llm::Ollama::Helpers::NdjsonStream,
              Legion::Extensions::Llm::Ollama.singleton_class,
              Legion::Extensions::Llm::Ollama::Runners::FleetWorker.singleton_class,
              Legion::Extensions::Llm::Ollama::Provider::Capabilities.singleton_class]
    owners.each do |owner|
      expect(owner.private_instance_methods(false) - [:initialize]).to be_empty
      (owner.instance_methods(false) + owner.private_instance_methods(false)).uniq.each do |name|
        parameters = owner.instance_method(name).parameters
        next unless parameters.any? { |kind, _| %i[key keyreq].include?(kind) }

        expect(parameters.map(&:first)).to include(:keyrest), "#{owner}##{name} lacks keyword catchall"
      end
    end
  end

  it 'keeps implementation hooks out of discovery operation reflection and preserves the literal fleet operation' do
    require 'legion/extensions/llm/ollama/runners/fleet_worker'
    runner = Legion::Extensions::Llm::Ollama::Runners::Discovery
    expect(runner.public_instance_methods(false)).to be_empty
    expect(runner.methods(false)).to be_empty
    expect(runner).to respond_to(:refresh, :build_offering_draft)
    expect(Legion::Extensions::Llm::Ollama.remote_invocable?).to be(false)
    expect(Legion::Extensions::Llm::Ollama.mcp_tools?).to be(false)
    fleet = Legion::Extensions::Llm::Ollama::Runners::FleetWorker
    expect(fleet.public_instance_methods(false)).to be_empty
    expect(fleet.singleton_methods(false)).to eq([:handle_fleet_request])
  end
end
