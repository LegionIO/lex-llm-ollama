# frozen_string_literal: true

require 'uri'
require 'faraday'

require 'legion/logging/helper'
require 'legion/extensions/llm/ollama/helpers/callable'
require 'legion/extensions/llm/ollama/provider'

module Legion
  module Extensions
    module Llm
      module Ollama
        module Helpers
          # Ollama discovery implementation: ONLY the Ollama-specific work. Reconcile,
          # claim, activate, probe (cadence + reactive), replace, weight
          # publication, dormant-weight tracking, and health display are all
          # mixed in from the shared Discovery::Pipeline. Weight is NOT computed
          # here — the shared WeightReconciler recomputes the write-time weight
          # from live settings at publish.
          #
          # Ollama is local (no auth). Its catalog is GET /api/tags -> body[:models]
          # with the model id under :name (not :id). Readiness is a non-inference
          # GET /api/tags. Per-model detail (context window, capabilities, embedding
          # dimensions) is optional enrichment from POST /api/show.
          module Discovery
            include Legion::Logging::Helper

            def refresh(**)
              log.info { '[ollama][discovery] action=refresh_start' }
              result = super()
              log.info { '[ollama][discovery] action=refresh_complete' }
              result
            end

            # ── Ollama instance config / connection ───────────────────────────

            def catalog_base_url(instance_cfg:, **)
              (instance_cfg[:base_url] || instance_cfg[:endpoint]).to_s
            end

            def health_path = '/api/tags'

            # /api/tags lists models under :name, not :id.
            def model_id_from(model_data)
              (model_data[:name] || model_data['name']).to_s
            end

            # /api/tags -> body[:models] (not /v1/models -> body[:data]).
            def fetch_raw_models(instance_cfg:, **)
              conn = build_connection(base_url: catalog_base_url(instance_cfg: instance_cfg),
                                      instance_cfg: instance_cfg, timeout: 15, open_timeout: 5)
              response = conn.get('/api/tags')
              unless response.status.between?(
                200, 299
              )
                raise Legion::Extensions::Llm::Discovery::Pipeline::CatalogFetchFailure,
                      "ollama /api/tags returned HTTP #{response.status}"
              end

              models = catalog_models(body: Legion::JSON.load(response.body))
              log.debug { "[ollama][discovery] action=catalog_complete model_count=#{models.length}" }
              models
            end

            def catalog_models(body:, **)
              unless body.is_a?(Hash) && body[:models].is_a?(Array)
                raise Legion::Extensions::Llm::Discovery::Pipeline::CatalogFetchFailure,
                      'ollama /api/tags must return a models array'
              end

              body[:models]
            end

            def build_callable(instance_cfg:, **)
              Legion::Extensions::Llm::Ollama::Helpers::Callable.new(instance_cfg: instance_cfg, logger: log)
            end

            # Secondary PHYSICAL id (dedup/diagnostics), not identity: the exact
            # host:port the operator configured. No host or port fallback (a
            # fallback physical id would mask a missing endpoint).
            def derive_physical_id(instance_cfg:, **)
              base_url = instance_cfg[:base_url] || instance_cfg[:endpoint]
              unless base_url.is_a?(String) && !base_url.strip.empty?
                raise ArgumentError, 'ollama instance has no endpoint'
              end

              extract_host_port(url: base_url)
            end

            def extract_host_port(url:, **)
              uri = URI.parse(url.to_s)
              host = uri.host
              raise ArgumentError, 'ollama instance endpoint has no host' if host.nil? || host.empty?

              "#{host}:#{uri.port}"
            rescue URI::InvalidURIError => e
              handle_exception(e, level: :warn, handled: true, operation: 'ollama.runner.discovery.extract_host_port',
                                  invalid_endpoint: true)
              raise
            end

            # ── Offering draft (evidence + metadata; NO weight) ───────────────

            def build_offering_draft(instance_cfg:, instance_key:, model_id:, model_data:, **)
              tier = Legion::Extensions::Llm::Ollama.normalize_instance_config(instance_cfg)[:tier]

              detail = fetch_model_detail_safe(model_name: model_id, instance_cfg: instance_cfg)
              support = model_operation_support(model_name: model_id, model_data: model_data, detail: detail)
              embed_supported = support[:embed]
              unknown = absent_value_evidence

              Legion::Extensions::Llm::Inventory::OfferingDraft.new(
                provider_native_key: model_id,
                model: model_id,
                tier: tier,
                operation_evidence: build_operation_evidence(embed_supported: embed_supported,
                                                             chat_supported: support[:chat], source: support[:source]),
                capability_evidence: build_capability_evidence(model_name: model_id, model_data: model_data,
                                                               detail: detail, support: support),
                context_evidence: build_context_evidence(detail: detail),
                max_output_evidence: unknown,
                embedding_dimensions_evidence: build_embedding_dimensions_evidence(embed_supported: embed_supported,
                                                                                   detail: detail),
                model_revision_evidence: build_model_revision_evidence(model_data: model_data),
                tokenizer_evidence: unknown,
                quota_domains: {},
                metadata: build_offering_metadata(model_name: model_id, model_data: model_data,
                                                  instance_key: instance_key),
                publication_source: :provider_catalog
              )
            end

            # Per-model detail is optional enrichment; a transport or
            # body-parse failure degrades that model's evidence to :unknown
            # without failing the discovery. Programming errors propagate.
            def fetch_model_detail_safe(model_name:, instance_cfg:, **)
              conn = build_detail_connection(base_url: catalog_base_url(instance_cfg: instance_cfg))
              log.debug { "[ollama][discovery] action=model_detail_start model=#{model_name}" }
              response = conn.post('/api/show', Legion::JSON.dump({ model: model_name }))
              parse_model_detail(body: model_detail_body(response: response))
            rescue Faraday::Error, Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, operation: 'ollama.runner.discovery.fetch_model_detail',
                                  model: model_name)
              nil
            end

            def model_detail_body(response:, **)
              unless response.status.between?(200, 299)
                raise Faraday::Error, "ollama /api/show returned HTTP #{response.status}"
              end

              body = Legion::JSON.load(response.body)
              raise Faraday::ParsingError, 'ollama /api/show detail must be an object' unless body.is_a?(Hash)
              raise Faraday::Error, 'ollama /api/show returned an error' if body.key?(:error)

              body
            end

            def build_detail_connection(base_url:, **)
              Faraday.new(url: base_url) do |f|
                f.options.timeout = 15
                f.options.open_timeout = 5
                f.headers['Accept'] = 'application/json'
                f.headers['Content-Type'] = 'application/json'
                f.adapter Faraday.default_adapter
              end
            end

            def parse_model_detail(body:, **)
              ctx = extract_context_window_from_detail(body: body)
              caps = body[:capabilities]
              detail = { context_window: ctx,
                         embedding_dimensions: embedding_dimensions_from_detail(body: body) }.compact
              detail[:capabilities] = caps if body.key?(:capabilities)
              detail
            end

            def embedding_dimensions_from_detail(body:, **)
              dimensions = body[:embedding_dimensions]
              return dimensions if dimensions.is_a?(Array) && !dimensions.empty?

              # /api/show can also describe auxiliary components. Use the model's own architecture.
              info = body[:model_info]
              return unless info.is_a?(Hash)

              width = native_embedding_width(info: info)
              [width] if width
            end

            def native_embedding_width(info:, **)
              architecture = info[:'general.architecture']
              return unless architecture.is_a?(String)
              return if architecture.empty?

              width = info[:"#{architecture}.embedding_length"]
              width if width.is_a?(Integer) && width.positive?
            end

            def extract_context_window_from_detail(body:, **)
              model_info = body[:model_info] || body['model_info']
              context = context_from_model_info(model_info: model_info)
              return context if context

              parameters = body[:parameters] || body['parameters']
              match = parameters.match(/num_ctx\s+(\d+)/) if parameters.is_a?(String)
              match[1].to_i if match
            end

            def context_from_model_info(model_info:, **)
              return unless model_info.is_a?(Hash)

              value = Legion::Extensions::Llm::Ollama::Translator.context_value_from_model_info(model_info: model_info)
              return unless value

              count = value.to_i
              count if count.positive?
            end

            # Native operation facts remain independent, including dual models.
            # Missing-list compatibility is resolved before evidence construction;
            # explicit empty or malformed lists remain unknown.
            def build_operation_evidence(embed_supported:, chat_supported: !embed_supported,
                                         source: :provider_implementation, **)
              now = Time.now.freeze
              chat_status = support_status(value: chat_supported)
              embed_status = support_status(value: embed_supported)

              {
                chat: op_evidence(operation: :chat, status: chat_status, observed_at: now, source: source),
                stream_chat: op_evidence(operation: :stream_chat, status: chat_status, observed_at: now,
                                         source: source),
                embed: op_evidence(operation: :embed, status: embed_status, observed_at: now, source: source),
                image: op_evidence(operation: :image, status: :unsupported, observed_at: now),
                transcribe: op_evidence(operation: :transcribe, status: :unsupported, observed_at: now),
                translate: op_evidence(operation: :translate, status: :unsupported, observed_at: now),
                speak: op_evidence(operation: :speak, status: :unsupported, observed_at: now),
                moderate: op_evidence(operation: :moderate, status: :unsupported, observed_at: now),
                count_tokens: op_evidence(operation: :count_tokens, status: :unknown, observed_at: now)
              }
            end

            def op_evidence(operation:, status:, observed_at:, source: :provider_implementation, **)
              source = :default_false if status == :unknown
              Legion::Extensions::Llm::Inventory::OperationEvidence.new(
                operation: operation, status: status, source: source, observed_at: observed_at
              )
            end

            def build_capability_evidence(model_name:, model_data:, detail:, support: nil, **)
              support ||= model_operation_support(model_name: model_name, model_data: model_data, detail: detail)
              evidence = base_capability_evidence(support: support)
              evidence[:tools] = resolve_tools_evidence(detail: detail)
              evidence[:thinking] = resolve_thinking_evidence(detail: detail)
              evidence[:vision] = resolve_vision_evidence(model_data: model_data, detail: detail)
              evidence[:structured_output] = resolve_structured_output_evidence(
                model_name: model_name, model_data: model_data, detail: detail
              )
              if support[:embed]
                evidence[:embedding] =
                  cap_evidence(capability: :embedding, status: :supported, source: :provider_implementation)
              end
              evidence
            end

            def base_capability_evidence(support:, **)
              status = support_status(value: support[:chat])
              source = status == :unknown ? :default_false : support[:source]
              %i[completion streaming].to_h do |capability|
                [capability, cap_evidence(capability: capability, status: status, source: source)]
              end
            end

            def cap_evidence(capability:, status:, source:, **)
              Legion::Extensions::Llm::Inventory::CapabilityEvidence.new(
                capability: capability, status: status, source: source, observed_at: Time.now.freeze
              )
            end

            def resolve_tools_evidence(detail:, **)
              return cap_evidence(capability: :tools, status: :unknown, source: :default_false) unless detail

              caps = detail[:capabilities]
              if caps.is_a?(Array) && (caps.include?('tools') || caps.include?(:tools))
                cap_evidence(capability: :tools, status: :supported, source: :provider_catalog)
              else
                cap_evidence(capability: :tools, status: :unknown, source: :default_false)
              end
            end

            def resolve_thinking_evidence(detail:, **)
              return cap_evidence(capability: :thinking, status: :unknown, source: :default_false) unless detail

              caps = detail[:capabilities]
              if caps.is_a?(Array) && (caps.include?('thinking') || caps.include?(:thinking))
                cap_evidence(capability: :thinking, status: :supported, source: :provider_catalog)
              else
                cap_evidence(capability: :thinking, status: :unknown, source: :default_false)
              end
            end

            def resolve_vision_evidence(model_data:, detail: nil, **)
              caps = detail&.[](:capabilities) || model_data[:capabilities] || model_data['capabilities']
              if caps.is_a?(Array) && (caps.include?('vision') || caps.include?(:vision))
                cap_evidence(capability: :vision, status: :supported, source: :provider_catalog)
              else
                cap_evidence(capability: :vision, status: :unknown, source: :default_false)
              end
            end

            # Only successful completion capability evidence establishes native
            # structured-output support. Embedding-only detail is authoritative
            # regardless of the catalog name; missing evidence stays unknown.
            def resolve_structured_output_evidence(model_name:, model_data:, detail:, **)
              support = model_operation_support(model_name: model_name, model_data: model_data, detail: detail)
              capabilities = detail&.[](:capabilities)
              status = if capabilities.is_a?(Array) && capabilities.map(&:to_s).include?('completion')
                         :supported
                       elsif support[:chat] == false
                         :unsupported
                       else
                         :unknown
                       end
              cap_evidence(capability: :structured_output, status: status,
                           source: status == :unknown ? :default_false : :provider_implementation)
            end

            def support_status(value:, **)
              return :unknown if value.nil?

              value ? :supported : :unsupported
            end

            # Native capability facts take precedence over legacy name hints.
            # Preserve the prior fallback only when no native list is available.
            def model_operation_support(model_name:, model_data:, detail:, **)
              capabilities, present = native_model_capabilities(model_data: model_data, detail: detail)
              if present
                unless capabilities.is_a?(Array) && !capabilities.empty?
                  return { chat: nil, embed: nil,
                           source: :default_false }
                end

                names = capabilities.map(&:to_s)
                return { chat: names.include?('completion'), embed: names.include?('embedding'),
                         source: :provider_catalog }
              end

              embedding = embedding_model?(model_name: model_name, model_data: model_data)
              { chat: !embedding, embed: embedding, source: :provider_implementation }
            end

            def native_model_capabilities(model_data:, detail:, **)
              [detail, model_data].compact.each do |data|
                next unless data.key?(:capabilities) || data.key?('capabilities')

                return [data[:capabilities] || data['capabilities'], true]
              end
              [nil, false]
            end

            def embedding_model?(model_name:, model_data:, **)
              caps = model_data[:capabilities] || model_data['capabilities']
              return true if caps.is_a?(Array) && (caps.include?('embedding') || caps.include?(:embedding))

              model_name.to_s.match?(/embed/i)
            end

            def build_context_evidence(detail:, **)
              return absent_value_evidence unless detail

              ctx = detail[:context_window]
              if ctx.is_a?(Integer) && ctx.positive?
                Legion::Extensions::Llm::Inventory::ValueEvidence.new(status: :known, value: ctx,
                                                                      source: :provider_catalog)
              else
                absent_value_evidence
              end
            end

            def build_embedding_dimensions_evidence(embed_supported:, detail:, **)
              return absent_value_evidence unless embed_supported && detail

              dimensions = detail[:embedding_dimensions]
              return absent_value_evidence unless valid_embedding_dimensions?(dimensions: dimensions)

              Legion::Extensions::Llm::Inventory::ValueEvidence.new(
                status: :known, value: dimensions.uniq.sort, source: :provider_catalog
              )
            end

            def valid_embedding_dimensions?(dimensions:, **)
              dimensions.is_a?(Array) && !dimensions.empty? && dimensions.all? do |value|
                value.is_a?(Integer) && value.positive?
              end
            end

            def build_model_revision_evidence(model_data:, **)
              digest = model_data[:digest] || model_data['digest']
              if digest.is_a?(String) && !digest.strip.empty?
                Legion::Extensions::Llm::Inventory::ValueEvidence.new(status: :known, value: digest.strip,
                                                                      source: :provider_catalog)
              else
                absent_value_evidence
              end
            end

            def build_offering_metadata(model_name:, model_data:, instance_key: nil, **)
              meta = { raw_model: model_name }
              meta[:instance_id] = instance_key.instance_id if instance_key
              family = model_data.dig(:details, :family) || model_data.dig('details', 'family')
              meta[:family] = family.to_s if family
              size = model_data[:size] || model_data['size']
              meta[:size_bytes] = size if size.is_a?(Integer)
              meta
            end

            def absent_value_evidence
              @absent_value_evidence ||= Legion::Extensions::Llm::Inventory::ValueEvidence.new(status: :unknown,
                                                                                               source: :absent)
            end
          end
        end
      end
    end
  end
end
