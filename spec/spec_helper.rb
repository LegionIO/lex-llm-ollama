# frozen_string_literal: true

require 'bundler/setup'
require 'logger'
require 'net/http'
require 'socket'
require 'legion/settings'

Legion::Settings.loader ||= Legion::Settings::Loader.new
require 'legion/extensions/llm'

# Stub the LegionIO host-runtime pieces that are not available in the provider
# gem's spec environment before loading Ollama (the production host always
# loads them; a missing actor runtime must fail loud at require time — the
# production files raise LoadError, these stubs only satisfy that guard).
module Legion
  module Extensions
    module Actors
      unless const_defined?(:Every, false)
        class Every
          def self.spec_stub? = true
        end
      end

      unless const_defined?(:Subscription, false)
        class Subscription
          def initialize(*) = true
        end
      end
    end

    module Core; end unless const_defined?(:Core, false)

    module Helpers
      # Only the absent host inclusion boundary is represented here. Settings
      # and exception handling use their real declared native helpers.
      module Lex
        include Legion::Settings::Helper
        include Legion::Logging::Helper
      end
    end
  end
end

require 'legion/extensions/llm/ollama'

# Load the shared example groups from the lex-llm gem's spec/ directory
# (spec/ ships in the gem but is NOT on the load path). Only the
# example-group files this suite consumes — the kit directory also contains
# lex-llm's own self-test specs, which must not run inside a provider gem's
# suite.
# The kit loads by EXPLICIT file list (kit contract, 09 §5 — the documented
# **/*.rb glob loads lex-llm's own self-test specs, which LoadError outside
# the repo). conformance.rb is the Canonical::Conformance fixture module;
# the *_examples.rb files are the shared example groups; ssot_contract_*
# carries the B/F/R boundary groups (B1/B2 run in this suite against the
# real callable boundary).
%w[
  conformance.rb
  canonical_type_examples.rb
  client_translator_examples.rb
  provider_translator_examples.rb
  provider_tool_rendering_examples.rb
  ssot_contract_examples.rb
  ssot_provider_examples.rb
].each do |kit_file|
  path = File.join(Gem.loaded_specs.fetch('lex-llm').full_gem_path,
                   'spec/legion/extensions/llm/conformance', kit_file)
  require path
end

# The discovery path (Ollama.configured_instances) reads the live
# Legion::Settings tree through the native helper; ensure the ollama
# node exists for specs to populate.
settings_tree = Legion::Settings.loader.settings
settings_tree[:extensions][:llm] ||= {}
settings_tree[:extensions][:llm][:ollama] ||= {}

Legion::Logging.setup(
  level: 'debug',
  format: :text,
  async: false,
  trace: false,
  trace_size: 0,
  extended: false,
  log_file: File::NULL,
  log_stdout: false,
  include_pid: false,
  color: false
)

RSpec.configure do |config|
  # A developer can have a live Ollama daemon on the fixture ports. Keep
  # discovery, reachability probes and provider tests offline by default.
  config.before do
    Legion::Settings.loader.load_module_default(
      extensions: { llm: { ollama: Legion::Extensions::Llm::Ollama.default_settings } }
    )
    allow(Socket).to receive(:tcp).and_raise(Errno::ECONNREFUSED)
    allow(Net::HTTP).to receive(:new).and_raise(Errno::ECONNREFUSED)
    allow(Faraday).to receive(:new).and_wrap_original do |constructor, *args, **kwargs, &block|
      connection = constructor.call(*args, **kwargs, &block)
      allow(connection).to receive(:run_request).and_raise(Faraday::ConnectionFailed, 'offline test boundary')
      connection
    end
  end
end
