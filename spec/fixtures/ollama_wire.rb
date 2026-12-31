# frozen_string_literal: true

# Literal native Ollama inputs and independent canonical expectations. Ollama
# exposes neither thinking signatures nor a separate thinking-token count.
module OllamaWireFixtures
  CASES = {
    'canonical_simple_text_response' => {
      wire: { model: 'example', message: { role: 'assistant', content: 'Hello, world!' }, done: true,
              done_reason: 'stop', prompt_eval_count: 12, eval_count: 8 },
      expected: { text: 'Hello, world!', model: 'example', stop_reason: :end_turn,
                  usage: { input_tokens: 12, output_tokens: 8 } }
    },
    'canonical_tool_use_response' => {
      wire: { model: 'example', message: { role: 'assistant', content: '', tool_calls: [
        { id: 'tool-1', function: { name: 'lookup', arguments: { q: 'one' } } }
      ] }, done: true, done_reason: 'stop', prompt_eval_count: 12, eval_count: 8 },
      expected: { text: '', model: 'example', stop_reason: :end_turn,
                  usage: { input_tokens: 12, output_tokens: 8 },
                  tool_calls: [{ id: 'tool-1', name: 'lookup', arguments: { q: 'one' }, source: :client }] }
    },
    'canonical_thinking_response' => {
      wire: { model: 'example', message: { role: 'assistant', content: 'Answer.', thinking: 'Reasoning.' },
              done: true, done_reason: 'stop', prompt_eval_count: 12, eval_count: 8 },
      expected: { text: 'Answer.', model: 'example', stop_reason: :end_turn,
                  thinking: { content: 'Reasoning.', signature: nil },
                  usage: { input_tokens: 12, output_tokens: 8, thinking_tokens: nil } }
    },
    'canonical_error_response' => {
      wire: { error: 'Model unavailable' },
      expected: { text: '', stop_reason: :error, metadata: { error: 'Model unavailable' }, usage: {} }
    },
    'canonical_empty_response' => {
      wire: { model: 'example', message: { role: 'assistant', content: '' }, done: true, done_reason: 'stop' },
      expected: { text: '', model: 'example', stop_reason: :end_turn, usage: {} }
    },
    'canonical_streaming_text_chunks' => {
      wire: [
        { message: { content: 'Hello, ' } },
        { message: { content: 'world!' } },
        { done: true, done_reason: 'stop', prompt_eval_count: 12, eval_count: 8 }
      ],
      expected: { chunks: [
        { type: :text_delta, index: 0, delta: 'Hello, ', request_id: nil },
        { type: :text_delta, index: 0, delta: 'world!', request_id: nil },
        { type: :done, index: 0, request_id: nil, stop_reason: :end_turn,
          usage: { input_tokens: 12, output_tokens: 8 } }
      ] }
    },
    'canonical_streaming_thinking_chunks' => {
      wire: [
        { message: { thinking: 'Reasoning.' } },
        { message: { content: 'Answer.' } },
        { done: true, done_reason: 'stop', prompt_eval_count: 12, eval_count: 8 }
      ],
      expected: { chunks: [
        { type: :thinking_delta, index: 0, delta: 'Reasoning.', signature: nil, request_id: nil },
        { type: :text_delta, index: 0, delta: 'Answer.', request_id: nil },
        { type: :done, index: 0, request_id: nil, stop_reason: :end_turn,
          usage: { input_tokens: 12, output_tokens: 8 } }
      ] }
    },
    'canonical_streaming_tool_call_chunks' => {
      wire: [
        { message: { tool_calls: [{ id: 'tool-1',
                                    function: { name: 'lookup', arguments: { q: 'one' }, index: 0 } }] } },
        { done: true, done_reason: 'stop' }
      ],
      expected: { chunks: [
        { type: :tool_call_delta, index: 0, request_id: nil,
          tool_call: { id: 'tool-1', name: 'lookup', arguments: '{"q":"one"}', index: 0 } },
        { type: :done, index: 0, request_id: nil, stop_reason: :end_turn, usage: {} }
      ] }
    },
    'canonical_streaming_error_chunks' => {
      wire: [{ error: 'Generation failed' }],
      expected: { chunks: [{ type: :error, index: 0, request_id: nil, stop_reason: :error,
                             metadata: { error: 'Generation failed' } }] }
    }
  }.freeze
end
