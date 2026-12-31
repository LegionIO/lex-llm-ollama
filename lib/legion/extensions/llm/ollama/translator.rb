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

          # The two native detail readers share one dialect context-field mapping.
          def self.context_value_from_model_info(model_info:, **)
            info = model_info.transform_keys(&:to_sym)
            info[:num_ctx] || info.find { |key, _| key.to_s.end_with?('.context_length') }&.last
          end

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

          def initialize(config: nil, **)
            @config = config
          end

          # Render a canonical request into Ollama /api/chat wire payload.
          def render_request(request)
            unless request.is_a?(Legion::Extensions::Llm::Canonical::Request)
              raise ArgumentError, 'ollama translator requires Canonical::Request'
            end

            payload = request_payload(request: request)
            log.debug do
              "[llm][ollama-translator] action=render_request stream=#{request.stream} " \
                "message_count=#{request.messages.size}"
            end
            payload
          end

          def request_payload(request:, **)
            completion_payload(messages: request.messages, model: request.metadata&.dig(:model),
                               stream: request.stream, params: request.params, tools: request.tools,
                               thinking: request.thinking, system: request.system)
          end

          # Both native request hooks project canonical values directly through
          # this dialect owner. No intermediate Canonical request is rebuilt.
          def completion_payload(messages:, model:, stream:, params:, tools:, thinking:, system: nil,
                                 schema: nil, keep_alive: nil, tool_prefs: nil, **)
            native_messages = format_request_messages(messages)
            native_messages.unshift({ role: 'system', content: system.strip }) unless system.to_s.strip.empty?
            {
              model: model,
              messages: messages_for(messages: messages, system: system),
              stream: stream,
              think: thinking&.enabled?,
              keep_alive: keep_alive,
              format: response_format_for(params: params, schema: schema),
              options: options_for(params),
              tools: format_tools(tools),
              tool_choice: tool_choice(tool_prefs)
            }.compact
          end

          def tool_choice(tool_prefs)
            return nil unless tool_prefs

            tool_prefs[:choice] || tool_prefs['choice']
          end

          # Parse an Ollama /api/chat completion response into a Legion::Extensions::Llm::Canonical::Response.
          def parse_response(wire)
            return canonical_error_response(wire) unless wire.is_a?(Hash)

            data = wire.transform_keys(&:to_sym)
            return canonical_error_response(data) if data.key?(:error)

            response_from_native(data: data)
          rescue StandardError => e
            handle_exception(e, level: :error, handled: false, operation: 'ollama.translator.parse_response')
            raise
          end

          def response_from_native(data:, **)
            message = (data[:message] || {}).transform_keys(&:to_sym)
            extraction = Legion::Extensions::Llm::Responses::ThinkingExtractor.extract(
              message[:content] || '', metadata: thinking_metadata(message)
            )
            Legion::Extensions::Llm::Canonical::Response.build(
              text: extraction.content.to_s,
              thinking: build_canonical_thinking(extraction),
              tool_calls: parse_tool_calls(message[:tool_calls]),
              usage: build_chunk_usage(data),
              stop_reason: map_stop_reason(data[:done_reason], data[:done]),
              model: data[:model], metadata: {}
            )
          end

          # Parse one native frame into canonical chunks, or nil when it carries no delta.
          def parse_chunk(raw)
            return nil if raw.nil?

            data = normalize_chunk_input(raw)
            return nil if data.nil?

            if data.key?(:error)
              return Legion::Extensions::Llm::Canonical::Chunk.error_chunk(error: data[:error],
                                                                           request_id: data[:request_id])
            end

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
            return {} if params.nil?
            unless params.is_a?(Legion::Extensions::Llm::Canonical::Params)
              raise ArgumentError, 'ollama params must be Canonical::Params'
            end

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

            hash_response_format(format: format)
          end

          def hash_response_format(format:, **)
            case (format[:type] || format['type']).to_s
            when 'json_object' then 'json'
            when 'text' then nil
            else schema_envelope(format: format)
            end
          end

          def schema_envelope(format:, **)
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

          attr_reader :config

          # -- Message formatting --

          def format_messages(request)
            messages_for(messages: request.messages, system: request.system)
          end

          def messages_for(messages:, system: nil, **)
            native_messages = format_request_messages(messages)
            native_messages.unshift({ role: 'system', content: system.strip }) unless system.to_s.strip.empty?
            native_messages
          end

          def format_request_messages(messages)
            return [] if messages.nil? || messages.empty?

            messages.map { |msg| format_message(msg) }
          end

          def format_message(msg)
            { role: msg.role.to_s, content: format_message_content(msg) }.merge(message_fields(message: msg))
          end

          def message_fields(message:, **)
            images = extract_images(message.content)
            calls = tool_calls_for(tool_calls: message.tool_calls)
            {
              images: images.empty? ? nil : images,
              tool_call_id: message.tool_call_id,
              tool_name: (message.name if message.role.to_sym == :tool),
              tool_calls: calls.empty? ? nil : calls
            }.compact
          end

          def format_message_content(msg)
            content = msg.content
            return content if content.is_a?(String)

            case content
            when Array
              extract_text_from_blocks(content)
            when Legion::Extensions::Llm::Canonical::ContentBlock
              return '' if content.type == :image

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
            when :text, :thinking, :tool_result
              block.text.to_s
            when :tool_use
              Legion::JSON.dump({ name: block.name, arguments: block.input || {} })
            end
          end

          def extract_images(content)
            blocks = content.is_a?(Array) ? content : [content]
            blocks.filter_map do |block|
              next unless block.is_a?(Legion::Extensions::Llm::Canonical::ContentBlock) && block.type == :image

              block.data
            end
          end

          # -- Tool formatting --

          def format_tools(tools)
            return nil if tools.empty?

            tools.values.map do |tool|
              {
                type: 'function',
                function: {
                  name: Legion::Extensions::Llm::Canonical::ToolSchema.tool_name(tool),
                  description: Legion::Extensions::Llm::Canonical::ToolSchema.tool_description(tool),
                  parameters: Legion::Extensions::Llm::Canonical::ToolSchema.extract(tool)
                }
              }
            end
          end

          # -- Response parsing --

          def canonical_error_response(wire)
            body = wire.is_a?(Hash) ? wire.transform_keys(&:to_sym) : {}
            error_info = body[:error] || { type: 'parse_error', message: 'Failed to parse response' }
            Legion::Extensions::Llm::Canonical::Response.build(
              text: '', tool_calls: [],
              usage: Legion::Extensions::Llm::Canonical::Usage.from_hash(body[:usage] || {}),
              stop_reason: :error, model: body[:model], metadata: { error: error_info }
            )
          end

          def thinking_metadata(message)
            thinking = message[:thinking]
            return {} unless thinking

            { thinking: thinking }
          end

          def build_canonical_thinking(extraction)
            return nil unless extraction.thinking || extraction.signature

            Legion::Extensions::Llm::Canonical::Thinking.build(content: extraction.thinking,
                                                               signature: extraction.signature)
          end

          def parse_tool_calls(tool_calls_raw)
            return [] unless tool_calls_raw.is_a?(Array)

            tool_calls_raw.map { |call| parse_tool_call(raw: call) }
          end

          def parse_tool_call(raw:, **)
            call = raw.transform_keys(&:to_sym)
            function = (call[:function] || {}).transform_keys(&:to_sym)
            Legion::Extensions::Llm::Canonical::ToolCall.build(
              id: call[:id]&.to_s, name: function[:name].to_s,
              arguments: parse_tool_arguments(function[:arguments]), source: :client
            )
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

            data = raw.is_a?(Hash) ? raw : parse_json_safely(raw)
            data&.transform_keys(&:to_sym)
          end

          def parse_ollama_chunk(data)
            message = (data[:message] || {}).transform_keys(&:to_sym)
            context = chunk_context(data: data)
            chunks = message_delta_chunks(message: message, **context)
            chunks.concat(tool_delta_chunks(calls: message[:tool_calls], **context))
            return build_done_chunk(data, data[:done_reason], context[:request_id]) if data[:done] && chunks.empty?
            return nil if chunks.empty?

            chunks.one? ? chunks.first : chunks
          end

          def chunk_context(data:, **)
            {
              request_id: data[:request_id] || data[:id],
              stop_reason: (map_stop_reason(data[:done_reason], data[:done]) if data[:done_reason]),
              usage: (build_chunk_usage(data) if data[:done])
            }
          end

          def message_delta_chunks(message:, request_id:, stop_reason:, usage:, **)
            { thinking: :thinking_delta, content: :text_delta }.filter_map do |field, constructor|
              delta = message[field].to_s
              next if delta.empty?

              Legion::Extensions::Llm::Canonical::Chunk.public_send(
                constructor, delta: delta, request_id: request_id, stop_reason: stop_reason, usage: usage
              )
            end
          end

          def tool_delta_chunks(calls:, request_id:, stop_reason:, usage:, **)
            Array(calls).map do |call|
              build_tool_call_chunk(call, request_id, stop_reason: stop_reason, usage: usage)
            end
          end

          def build_chunk_usage(data)
            Legion::Extensions::Llm::Canonical::Usage.build(
              input_tokens: data[:prompt_eval_count], output_tokens: data[:eval_count]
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
          def build_tool_call_chunk(call, request_id, stop_reason: nil, usage: nil, **)
            Legion::Extensions::Llm::Canonical::Chunk.tool_call_delta(
              tool_call: tool_fragment(raw: call), request_id: request_id, stop_reason: stop_reason, usage: usage
            )
          end

          def tool_fragment(raw:, **)
            call = raw.transform_keys(&:to_sym)
            function = (call[:function] || {}).transform_keys(&:to_sym)
            arguments = function[:arguments]
            {
              id: tool_fragment_id(id: call[:id], name: function[:name], arguments: arguments),
              name: function[:name],
              arguments: arguments.is_a?(Hash) ? Legion::JSON.dump(arguments) : arguments.to_s,
              index: call[:index] || function[:index]
            }
          end

          def tool_fragment_id(id:, name:, arguments:, **)
            return id if id
            return unless arguments.is_a?(Hash)

            Legion::Extensions::Llm::Canonical::ToolCall.build(name: name.to_s, arguments: arguments).id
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
