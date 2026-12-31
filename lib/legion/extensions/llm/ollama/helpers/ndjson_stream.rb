# frozen_string_literal: true

require 'legion/extensions/llm/streaming'
require 'legion/json'
require 'legion/logging/helper'

module Legion
  module Extensions
    module Llm
      module Ollama
        module Helpers
          # One request's native Ollama framing state. The SDK owns HTTP,
          # canonical chunk delivery, accumulation, terminal signals and errors.
          class NdjsonStream
            include Legion::Logging::Helper

            def initialize(on_frame:, on_error:, on_failed_response:, faraday_v1:, **)
              @buffer = +''
              @on_frame = on_frame
              @on_error = on_error
              @on_failed_response = on_failed_response
              @on_data = Legion::Extensions::Llm::Streaming::FaradayHandlers.build(
                faraday_v1: faraday_v1, on_chunk: method(:feed), on_failed_response: method(:failed_response)
              )
            end

            def call(*)
              @on_data.call(*)
            end

            def feed(chunk, _env)
              @buffer << chunk.to_s
              last_complete = @buffer.rindex("\n")
              return unless last_complete

              @buffer.slice!(..last_complete).each_line { |line| emit_line(line) }
            end

            def failed_response(chunk, env)
              @on_failed_response.call(chunk, @buffer, env)
            end

            def finish
              emit_line(@buffer)
              @buffer.clear
            end

            def emit_line(row)
              line = row.strip
              return if line.empty?

              parsed = Legion::JSON.load(line)
              raise Faraday::ParsingError, 'ollama stream frame must be an object' unless parsed.is_a?(Hash)

              log.debug { "[ollama] action=stream_frame terminal=#{parsed[:done] == true} bytes=#{line.bytesize}" }
              @on_error.call(line, nil) if parsed.key?(:error)
              @on_frame.call(parsed)
            rescue Legion::JSON::ParseError => e
              handle_exception(e, level: :warn, handled: false, operation: 'ollama.stream_parse')
              raise
            end
          end
        end
      end
    end
  end
end
