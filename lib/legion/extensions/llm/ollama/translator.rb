# frozen_string_literal: true

require 'legion/extensions/llm/canonical'
require 'legion/extensions/llm/responses/thinking_extractor'
require 'legion/json'
require 'legion/logging'

module Legion
  module Extensions
    module Llm
      module Ollama
        # Canonical provider translator for Ollama (/api/chat NDJSON wire format).
        #
        # Implements render_request, parse_response, parse_chunk, and capabilities.
        # Ollama uses NDJSON streaming (not SSE), native tool calling, and the `think`
        # flag for extended thinking support.
        #
        # Ollama quirks (declared in capabilities):
        # - tool_calls_as_text: false — Ollama returns structured tool_calls natively.
        # - forced_tool_choice: false — Ollama does not support forced tool selection.
        # - assistant_prefill: false — Ollama does not support assistant prefill.
        class Translator
          include Legion::Logging::Helper
          # Shared stop_reason vocabulary. Ollama returns structured tool_calls and
          # OpenAI-style done_reason strings; inherits the common map.
          include Legion::Extensions::Llm::StopReasonMapping

          FALLBACK_STOP_REASON = :end_turn

          # G18 parameter mapping: canonical params -> Ollama options keys.
          PARAM_OPTIONS_KEYS = {
            max_tokens: :num_predict,
            temperature: :temperature,
            top_p: :top_p,
            top_k: :top_k,
            stop_sequences: :stop,
            seed: :seed,
            frequency_penalty: :frequency_penalty,
            presence_penalty: :presence_penalty
          }.freeze

          SUPPORTED_PARAMS = %i[
            max_tokens temperature top_p top_k stop_sequences
            seed frequency_penalty presence_penalty
          ].freeze

          def initialize(config: nil)
            @config = config
          end

          # Render a canonical request into Ollama /api/chat wire payload.
          def render_request(request)
            model = request.metadata&.dig(:model)
            messages = format_messages(request)
            payload = {
              model: model,
              messages: messages,
              stream: request.stream
            }

            payload[:tools] = format_tools(request.tools) unless request.tools.to_h.empty?
            apply_options(payload, request.params)
            apply_thinking_config(payload, request)
            payload[:format] = response_format_for(params: request.params)

            log.debug do
              "[llm][ollama-translator] action=render_request model=#{model} stream=#{request.stream} " \
                "message_count=#{messages.size} tools=#{request.tools&.size || 0}"
            end

            payload.compact
          end

          # Parse an Ollama /api/chat completion response into a Legion::Extensions::Llm::Canonical::Response.
          def parse_response(wire)
            return canonical_error_response(wire) unless wire.is_a?(Hash)
            return Legion::Extensions::Llm::Canonical::Response.from_hash(wire) if canonical_response?(wire)

            message = wire[:message] || wire['message'] || {}
            content = message[:content] || message['content'] || ''
            tool_calls_raw = message[:tool_calls] || message['tool_calls']
            model = wire[:model] || wire['model']
            done_reason = wire[:done_reason] || wire['done_reason']
            done = wire[:done] || wire['done']

            extraction = Legion::Extensions::Llm::Responses::ThinkingExtractor.extract(
              content,
              metadata: thinking_metadata(message)
            )

            text = extraction.content || ''
            thinking = build_canonical_thinking(extraction)
            tool_calls = parse_tool_calls(tool_calls_raw)
            stop_reason = map_stop_reason(done_reason, done)

            usage = Legion::Extensions::Llm::Canonical::Usage.build(
              input_tokens: wire[:prompt_eval_count] || wire['prompt_eval_count'],
              output_tokens: wire[:eval_count] || wire['eval_count']
            )

            Legion::Extensions::Llm::Canonical::Response.build(
              text: text.to_s,
              thinking: thinking,
              tool_calls: tool_calls,
              usage: usage,
              stop_reason: stop_reason,
              model: model,
              metadata: {}
            )
          rescue StandardError => e
            handle_exception(e, level: :error, handled: false, operation: 'ollama.translator.parse_response')
            raise
          end

          # Parse one native frame into canonical chunks, or nil when it carries no delta.
          def parse_chunk(raw)
            return nil if raw.nil?

            data = normalize_chunk_input(raw)
            return nil if data.nil?

            # Handle canonical-form chunks (from conformance fixtures)
            return handle_canonical_chunk(data) if data['type'] || data[:type]

            parse_ollama_chunk(data)
          rescue StandardError => e
            handle_exception(e, level: :error, handled: false, operation: 'ollama.translator.parse_chunk')
            raise
          end

          # Declared capabilities for the Ollama provider.
          def capabilities
            {
              provider: 'ollama',
              streaming: true,
              tool_calls: true,
              thinking: true,
              vision: true,
              embeddings: true,
              tool_calls_as_text: false,
              forced_tool_choice: false,
              assistant_prefill: false
            }.freeze
          end

          # Canonical Params -> Ollama options wire keys. The ONE G18 mapping
          # (03 O03a): render_request and the provider's render_payload seam
          # both run through this — no second key table in the gem.
          def options_for(params)
            return {} unless params.is_a?(Legion::Extensions::Llm::Canonical::Params)

            options = {}
            SUPPORTED_PARAMS.each do |param_key|
              value = params.public_send(param_key)
              next if value.nil?

              wire_key = PARAM_OPTIONS_KEYS[param_key]
              options[wire_key] = case param_key
                                  when :stop_sequences
                                    Array(value)
                                  else
                                    value
                                  end
            end

            options
          end

          # Ollama accepts the JSON Schema itself, not the canonical named
          # json_schema envelope. Both render boundaries use this mapping.
          def response_format_for(params:, schema: nil, **)
            format = schema || (params.response_format if params.is_a?(Legion::Extensions::Llm::Canonical::Params))
            format = format.to_h if format && !format.is_a?(Hash) && format.respond_to?(:to_h)
            return format unless format.is_a?(Hash)

            type = format[:type] || format['type']
            return 'json' if type.to_s == 'json_object'
            return nil if type.to_s == 'text'

            envelope = format[:json_schema] || format['json_schema'] || format
            return envelope unless envelope.is_a?(Hash)

            envelope[:schema] || envelope['schema'] || envelope
          end

          # Canonical assistant history uses the same native tool-call shape
          # at both request-render boundaries; arguments stay structured.
          def tool_calls_for(tool_calls:, **)
            Array(tool_calls).map do |call|
              { id: call.id, function: { name: call.name, arguments: call.arguments } }.compact
            end
          end

          private

          attr_reader :config

          # -- Message formatting --

          def format_messages(request)
            messages = format_request_messages(request.messages)

            if request.system.to_s.strip.empty?
              messages
            else
              [{ role: 'system', content: request.system.strip }] + messages
            end
          end

          def format_request_messages(messages)
            return [] if messages.nil? || messages.empty?

            messages.map { |msg| format_message(msg) }
          end

          def format_message(msg)
            role = msg.role.to_s
            content = format_message_content(msg)
            result = { role: role, content: content }

            images = extract_images(msg.content)
            result[:images] = images unless images.empty?

            result[:tool_call_id] = msg.tool_call_id if msg.tool_call_id
            result[:tool_name] = msg.name if msg.role.to_sym == :tool && msg.name
            tool_calls = tool_calls_for(tool_calls: msg.tool_calls)
            result[:tool_calls] = tool_calls unless tool_calls.empty?
            result.compact
          end

          def format_message_content(msg)
            content = msg.content
            return content if content.is_a?(String)

            case content
            when Array
              extract_text_from_blocks(content)
            when Legion::Extensions::Llm::Canonical::ContentBlock
              content.text? ? content.text.to_s : content.to_s
            else
              content.to_s
            end
          end

          def extract_text_from_blocks(blocks)
            parts = blocks.filter_map do |block|
              case block
              when Legion::Extensions::Llm::Canonical::ContentBlock
                format_content_block_text(block)
              when Hash
                block_hash = block.transform_keys(&:to_sym)
                block_hash[:text]&.to_s
              else
                block.to_s
              end
            end
            parts.join
          end

          def format_content_block_text(block)
            case block.type
            when :text, :thinking
              block.text.to_s
            when :tool_use
              Legion::JSON.dump({ name: block.name, arguments: block.input || {} })
            when :tool_result
              block.text.to_s
            end
          end

          def extract_images(content)
            return [] unless content.is_a?(Array)

            content.filter_map do |block|
              next unless block.is_a?(Legion::Extensions::Llm::Canonical::ContentBlock) && block.type == :image

              block.data
            end
          end

          # -- Tool formatting --

          def format_tools(tools)
            return nil if tools.to_h.empty?

            tools.to_h.values.map do |tool|
              tool_hash = if tool.is_a?(Legion::Extensions::Llm::Canonical::ToolDefinition)
                            { name: tool.name, description: tool.description, parameters: tool.parameters }
                          elsif tool.is_a?(Hash)
                            tool.transform_keys(&:to_sym)
                          else
                            tool
                          end

              name = tool_hash[:name] || tool_hash['name']
              description = (tool_hash[:description] || tool_hash['description'] || '').to_s
              raw_params = tool_hash[:parameters] || tool_hash[:input_schema]
              raw_params = raw_params.to_h if raw_params.respond_to?(:to_h) && !raw_params.is_a?(Hash)
              parameters = Legion::Extensions::Llm::Canonical::ToolDefinition.normalize_parameters(raw_params)

              {
                type: 'function',
                function: {
                  name: name.to_s,
                  description: description,
                  parameters: parameters
                }
              }
            end
          end

          # -- Parameter mapping (G18) --

          def apply_options(payload, params)
            return unless params.is_a?(Legion::Extensions::Llm::Canonical::Params)

            options = options_for(params)
            payload[:options] = options unless options.empty?
          end

          # -- Thinking configuration --

          def apply_thinking_config(payload, request)
            return unless request.thinking.is_a?(Legion::Extensions::Llm::Canonical::Thinking::Config)

            payload[:think] = request.thinking.enabled?
          end

          # -- Response parsing --

          def canonical_response?(wire)
            wire.key?(:text) || wire.key?('text') || wire.key?(:stop_reason) || wire.key?('stop_reason')
          end

          def canonical_error_response(wire)
            body = wire.is_a?(Hash) ? wire : {}
            error_info = body['error'] || body[:error] ||
                         { type: 'parse_error', message: 'Failed to parse response' }

            Legion::Extensions::Llm::Canonical::Response.build(
              text: '',
              tool_calls: [],
              usage: Legion::Extensions::Llm::Canonical::Usage.from_hash(body['usage'] || body[:usage] || {}),
              stop_reason: :error,
              model: body['model'] || body[:model],
              metadata: { error: error_info }
            )
          end

          def thinking_metadata(message)
            thinking = message[:thinking] || message['thinking']
            return {} unless thinking

            { thinking: thinking }
          end

          def build_canonical_thinking(extraction)
            return nil unless extraction.thinking || extraction.signature

            Legion::Extensions::Llm::Canonical::Thinking.build(content: extraction.thinking,
                                                               signature: extraction.signature)
          end

          def parse_tool_calls(tool_calls_raw)
            return [] unless tool_calls_raw.is_a?(Array) && !tool_calls_raw.empty?

            tool_calls_raw.map do |call|
              call = call.transform_keys(&:to_sym) if call.is_a?(Hash)
              function = call[:function] || call['function'] || {}
              function = function.transform_keys(&:to_sym) if function.is_a?(Hash)

              name = function[:name] || function['name']
              id = call[:id] || call['id']
              args = parse_tool_arguments(function[:arguments] || function['arguments'])

              Legion::Extensions::Llm::Canonical::ToolCall.build(
                id: id&.to_s,
                name: name.to_s,
                arguments: args,
                source: :client
              )
            end
          end

          # Tool arguments (10 U2): a structured wire object passes through as
          # the canonical Hash; a JSON String goes through the ONE shared
          # strict parser — invalid JSON raises, never a fabricated {}.
          def parse_tool_arguments(arguments)
            return arguments if arguments.is_a?(::Hash)

            Legion::Extensions::Llm::Responses::ToolArguments.parse!(arguments)
          end

          def map_stop_reason(done_reason, done = nil)
            if done_reason
              stop_reason_lookup(done_reason) || FALLBACK_STOP_REASON
            elsif done
              FALLBACK_STOP_REASON
            end
          end

          # -- Chunk parsing --

          def normalize_chunk_input(raw)
            return nil if raw.is_a?(String) && raw.strip.empty?

            raw.is_a?(Hash) ? raw : parse_json_safely(raw)
          end

          def handle_canonical_chunk(data)
            normalized = data.is_a?(Hash) && data.keys.first.is_a?(Symbol) ? data : data.transform_keys(&:to_sym)
            Legion::Extensions::Llm::Canonical::Chunk.from_hash(normalized)
          end

          def parse_ollama_chunk(data)
            message = data[:message] || data['message'] || {}
            done = data[:done] || data['done']
            done_reason = data[:done_reason] || data['done_reason']
            request_id = data[:request_id] || data['request_id'] || data[:id] || data['id']

            chunk_stop_reason = done_reason ? map_stop_reason(done_reason, done) : nil
            chunk_usage = done ? build_chunk_usage(data) : nil

            chunks = []
            thinking_content = message[:thinking] || message['thinking']
            unless thinking_content.to_s.empty?
              chunks << Legion::Extensions::Llm::Canonical::Chunk.thinking_delta(
                delta: thinking_content.to_s, request_id: request_id,
                stop_reason: chunk_stop_reason, usage: chunk_usage
              )
            end

            content = message[:content] || message['content']
            unless content.to_s.empty?
              chunks << Legion::Extensions::Llm::Canonical::Chunk.text_delta(
                delta: content.to_s, request_id: request_id,
                stop_reason: chunk_stop_reason, usage: chunk_usage
              )
            end

            Array(message[:tool_calls] || message['tool_calls']).each do |call|
              chunks << build_tool_call_chunk(call, request_id, stop_reason: chunk_stop_reason, usage: chunk_usage)
            end
            return build_done_chunk(data, done_reason, request_id) if done && chunks.empty?
            return nil if chunks.empty?

            chunks.one? ? chunks.first : chunks
          end

          def build_chunk_usage(data)
            Legion::Extensions::Llm::Canonical::Usage.from_hash(
              {
                input_tokens: data[:prompt_eval_count] || data['prompt_eval_count'],
                output_tokens: data[:eval_count] || data['eval_count']
              }
            )
          end

          def build_done_chunk(data, done_reason, request_id)
            Legion::Extensions::Llm::Canonical::Chunk.done(
              request_id: request_id,
              usage: build_chunk_usage(data),
              stop_reason: map_stop_reason(done_reason, true)
            )
          end

          # Native Ollama tool calls carry complete argument objects. Assign
          # missing ids through the canonical owner so separate calls (including
          # repeated function names) remain separate in the shared accumulator.
          # Existing string fragments and provider-issued ids remain intact.
          def build_tool_call_chunk(call, request_id, stop_reason: nil, usage: nil)
            call = call.transform_keys(&:to_sym)
            function = (call[:function] || {}).transform_keys(&:to_sym)
            arguments = function[:arguments]
            id = call[:id]
            if arguments.is_a?(::Hash)
              id ||= Legion::Extensions::Llm::Canonical::ToolCall.build(name: function[:name].to_s,
                                                                        arguments: arguments).id
              arguments = Legion::JSON.dump(arguments)
            end

            Legion::Extensions::Llm::Canonical::Chunk.tool_call_delta(
              tool_call: {
                id: id, name: function[:name], arguments: arguments.to_s,
                index: call[:index] || function[:index]
              },
              request_id: request_id, stop_reason: stop_reason, usage: usage
            )
          end

          # -- JSON helpers --

          def parse_json_safely(raw)
            return nil unless raw.is_a?(String)

            Legion::JSON.load(raw)
          rescue Legion::JSON::ParseError => e
            handle_exception(e, level: :warn, operation: 'ollama.translator.parse_json')
            nil
          end
        end
      end
    end
  end
end
