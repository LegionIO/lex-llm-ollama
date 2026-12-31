# frozen_string_literal: true

require 'legion/extensions/llm'
require 'legion/extensions/llm/ollama/provider'
require 'legion/extensions/llm/ollama/translator'
require 'legion/extensions/llm/ollama/version'
require 'legion/logging/helper'
require 'legion/settings/helper'
require 'legion/extensions/llm/ollama/helpers/callable'
require 'legion/extensions/llm/ollama/actors/discovery'

module Legion
  module Extensions
    module Llm
      # Ollama provider extension namespace.
      module Ollama
        extend Legion::Logging::Helper
        extend Legion::Settings::Helper
        extend Legion::Extensions::Llm::AutoRegistration

        PROVIDER_FAMILY = :ollama

        def self.default_settings
          ::Legion::Extensions::Llm.provider_settings(
            family: PROVIDER_FAMILY,
            instance: {
              endpoint: 'http://127.0.0.1:11434',
              tier: :local,
              transport: :http,
              credentials: {},
              usage: { inference: true, image: false },
              limits: { concurrency: 1 },
              fleet: {
                enabled: false,
                respond_to_requests: false,
                capabilities: %i[chat stream_chat embed tools]
              }
            }
          )
        end

        # Discovery is local state ownership. The explicitly configured fleet
        # subscription remains a literal actor; helpers must not spawn queues.
        def self.remote_invocable?(**) = false

        # Raw fleet protocol envelopes are not human-facing MCP tools.
        def self.mcp_tools?(**) = false

        def self.provider_class
          Legion::Extensions::Llm::Ollama::Provider
        end

        # Single source of truth for Ollama instance discovery. The SSOT
        # discovery actor and the fleet responder both read this: only
        # operator-configured instances, no port-scanning, no fabricated
        # instances, no tier override.
        def self.discover_instances
          configured_instances
        end

        def self.configured_instances
          instances = {}
          cfg_instances = settings[:instances]
          return instances unless cfg_instances.is_a?(Hash)

          cfg_instances.each do |name, config|
            normalized = claimable_instance_config(name: name, config: config)
            instances[name.to_sym] = normalized unless normalized.nil?
          end

          log.debug { "ollama discovery returning instance_count=#{instances.size}" }
          instances
        end

        # Only instances the operator actually configured are claimable.
        # Only entries actually present in the native settings tree are read.
        # No port scan or endpoint fallback creates another instance.
        def self.claimable_instance_config(name:, config:, **)
          return nil unless config.is_a?(Hash)

          normalized = normalize_instance_config(config)
          return nil if normalized[:enabled] == false

          unless normalized[:base_url].is_a?(String) && !normalized[:base_url].strip.empty?
            log.warn("[ollama][discovery] action=skip_instance instance=#{name} reason=missing_endpoint")
            return nil
          end

          normalized.merge(instance_id: name.to_s, capabilities: {}, provider_capabilities: { streaming: true })
        end

        # Compatibility comparison for the extension's own registered instance
        # defaults (endpoint http://127.0.0.1:11434 + fleet/limits blocks),
        # deep-merged into instances.default by provider_settings. This
        # comparison does not create or suppress configured instances.
        def self.unconfigured_default?(name:, normalized:, **)
          name.to_sym == :default && normalized == normalized_synthetic_default_instance
        end

        def self.normalized_synthetic_default_instance
          @normalized_synthetic_default_instance ||= normalize_instance_config(
            default_settings[:instances][:default]
          )
        end

        def self.normalize_instance_config(config)
          raw = config.to_h.transform_keys { |key| key.respond_to?(:to_sym) ? key.to_sym : key }
          tier = raw.delete(:tier)
          normalized = default_settings[:instances][:default].slice(:tier).merge(raw)
          normalized[:tier] = tier unless tier.nil?
          normalize_endpoint_aliases(normalized: normalized)
        end

        def self.normalize_endpoint_aliases(normalized:, **)
          normalized[:base_url] ||= normalized.delete(:ollama_api_base)
          normalized[:base_url] ||= normalized.delete(:api_base)
          normalized[:base_url] ||= normalized.delete(:endpoint)
          normalized
        end
      end
    end
  end
end
