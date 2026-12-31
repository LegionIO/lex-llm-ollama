# frozen_string_literal: true

require 'legion/extensions/llm/fleet/callable_params'
require 'legion/extensions/llm/ollama/provider'

module Legion
  module Extensions
    module Llm
      module Ollama
        module Helpers
          # Callable wrapper for an Ollama provider instance. Implements the
          # fleet dispatch ops (chat/stream_chat/embed/count_tokens) by delegating
          # to a per-instance Ollama::Provider, plus the disconnect and
          # normalize_dispatch_error contracts required by Inventory::CallableHandle
          # and Routing::ProviderOutcome. Dispatch errors propagate untouched so
          # normalize_dispatch_error can classify them.
          class Callable
            include Legion::Logging::Helper
            include Legion::Extensions::Llm::Fleet::CallableParams

            def initialize(instance_cfg:, provider: nil, **)
              @instance_cfg = instance_cfg
              @provider = provider
              @disconnected = false
            end

            def disconnected? = @disconnected

            def disconnect(**)
              @disconnected = true
              @provider&.disconnect
              log.debug { '[ollama][callable] disconnected' }
            end

            # Fleet and SelectionDispatch pass model as a RAW STRING (the
            # offering's model id). Ollama's render path is string-tolerant
            # (model.respond_to?(:id) ? model.id : model) for chat and embed,
            # embed places the model verbatim in the 05 §3 embedding artifact,
            # and count_tokens ignores it — so the model passes through
            # UNWRAPPED on every op.
            # 0.8.0 callable contract: chat/stream_chat take the rehydrated
            # message array positionally (WorkerExecution dispatch shape);
            # count_tokens takes the messages: kwarg (worker_execution.rb);
            # the Selection-derived model is a bare String.
            def chat(messages, model:, **rest)
              reject_withdrawn_options!(**rest)
              provider.chat(messages, model: model, **completion_kwargs(**rest))
            end

            def stream_chat(messages, model:, **rest, &)
              reject_withdrawn_options!(**rest)
              provider.stream_chat(messages, model: model, **completion_kwargs(**rest), &)
            end

            def embed(text:, model:, **rest)
              reject_withdrawn_options!(**rest)
              named, params = split_fleet_kwargs(options: rest, named_keys: %i[dimensions headers])
              provider.embed(text: text, model: model, params: params, **named)
            end

            def count_tokens(messages:, model:, **rest)
              reject_withdrawn_options!(**rest)
              _named, params = split_fleet_kwargs(options: rest)
              provider.count_tokens(messages: messages, model: model, params: params)
            end

            def normalize_dispatch_error(error:, **)
              raise error if error.is_a?(ArgumentError) || error.is_a?(NameError) ||
                             error.is_a?(TypeError) || error.is_a?(NotImplementedError)

              provider.normalize_dispatch_error(error: error)
            end

            def reject_withdrawn_options!(**options)
              return unless options.key?(:submit_once)

              raise ArgumentError, 'submit_once is not supported; configure max_retries on the provider connection'
            end

            def provider
              @provider ||= build_provider
            end

            def build_provider
              Legion::Extensions::Llm::Ollama::Provider.new(provider_config)
            end

            def provider_config
              cfg = @instance_cfg.to_h.transform_keys(&:to_sym)
              base_url = cfg[:base_url] || cfg[:endpoint]
              cfg = cfg.except(:base_url, :endpoint)
              cfg[:base_url] = base_url if base_url.is_a?(String) && !base_url.strip.empty?
              cfg
            end
          end
        end
      end
    end
  end
end
