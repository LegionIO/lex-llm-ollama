# lex-llm-ollama

Ollama provider adapter for LegionIO. Requires Ruby 3.4 or later and
`lex-llm >= 0.8.14`. The optional `legion-llm` host owns higher-level routing;
this gem owns Ollama request translation, NDJSON parsing and provider discovery.

## Installation

Add `gem 'lex-llm-ollama'` to the application's Gemfile, then run `bundle install`.
Load the extension with `require 'legion/extensions/llm/ollama'`.

## Provider operations

| Operation | Ollama endpoint | Result |
| --- | --- | --- |
| `chat` | `POST /api/chat` | `Legion::Extensions::Llm::Canonical::Response` |
| `stream_chat` | `POST /api/chat` | Canonical chunks, then the accumulated Canonical response |
| `embed` | `POST /api/embed` | Hash containing `text`, `model`, `embedding` and available usage |
| `discover_offerings` | Activated registry snapshot | Published offerings for the configured instance |
| `list_running_models` | `GET /api/ps` | Running model hashes |
| `show_model`, `fetch_model_detail` | `POST /api/show` | Native details or normalized context/capability details |
| `pull_model` | `POST /api/pull` | Native pull response |

Chat accepts Canonical messages and `Canonical::Params` sampling controls; noncanonical sampling hashes fail before HTTP submission.
Single canonical images and image arrays retain the admitted base64 data in native image fields. Structured output accepts
a raw schema or the canonical `json_schema` envelope; both rendering paths send
the raw JSON Schema in Ollama's `format` field. `json_object` maps to `"json"` and
`text` omits the field. Tools and thinking use the shared Canonical contracts.
Both request paths use the same native wire projection. Unspecified thinking omits
`think` and leaves the backend default intact; explicit disabled/enabled thinking
sends `false`/`true`. Earlier direct-provider releases sent `think: false` for an
unspecified value, so clients requiring thinking off must now request it explicitly.

```ruby
require 'legion/extensions/llm/ollama'

provider = Legion::Extensions::Llm::Ollama::Provider.new(
  base_url: 'http://127.0.0.1:11434'
)
messages = [
  Legion::Extensions::Llm::Canonical::Message.build(role: :user, content: 'Hello')
]
params = Legion::Extensions::Llm::Canonical::Params.build(temperature: 0.7)

response = provider.chat(messages, model: 'example:latest', params: params)
provider.stream_chat(messages, model: 'example:latest', params: params) do |chunk|
  print chunk.delta if chunk.text_delta?
end
embedding = provider.embed(text: 'Hello', model: 'example-embed:latest')
provider.disconnect
```

With a callback, `stream_chat` uses Ollama's NDJSON protocol. Without a callback,
the native funnel returns one JSON completion as a Canonical response; Fleet v3
uses that final-response contract. Streaming retains, tool and thinking chunks, shared
response accumulation, usage, one terminal done chunk, and typed failures.
Assistant tool-call history and named results are preserved on subsequent turns.
All tool calls in a native frame remain distinct, including repeated function
names; a final frame is consumed even without a trailing newline. Malformed JSON
lines raise through native exception handling instead of producing partial success. Native error frames raise
through the shared provider failure path and emit an error chunk without a
successful terminal chunk. The provider finishes each request’s NDJSON framing at
HTTP completion before returning the canonical aggregate and terminal chunk.
The shared SDK owns the connection, canonical callbacks, accumulation and typed
failure mapping; no additional SDK version or EOF hook is required.

## Retries and unsupported options

Registry callables preserve explicitly configured `max_retries`, retry timing
and timeout settings on the shared provider connection. Omitted controls retain
the native connection defaults. An ordinary call can perform multiple physical
submissions. This adapter does not establish a one-physical-submission guarantee. The withdrawn
`submit_once` callable option is rejected whenever supplied, including `false`
or `nil`, before provider dispatch. It is never forwarded or folded into model
parameters. Operations requiring a stronger submission bound remain unavailable
until their execution owner establishes that contract.

## Discovery and configuration

Discovery reads instances present in the native settings tree, including a merged
`instances.default`. It does not scan ports or create entries from endpoint fallbacks. Endpoint aliases `endpoint`, `api_base` and
`ollama_api_base` normalize to `base_url`.

```yaml
extensions:
  llm:
    ollama:
      instances:
        local:
          endpoint: http://127.0.0.1:11434
          tier: local
          fleet:
            enabled: false
            respond_to_requests: false
```

`Actor::Discovery` inherits the shared discovery lifecycle.
`Runners::Discovery` reads `/api/tags` and enriches models through `/api/show`.
Its non-runner discovery helper publishes per-model operation and capability
evidence through the existing shared registry lifecycle. Malformed catalogs keep
the last snapshot; an explicit empty models array removes the published lanes.
Native completion and embedding facts are independent of the model alias and
can publish both operations. Missing, explicitly empty or malformed capability
lists remain unknown and publish no supported operation. Model names and operator
permissions never establish backend support. Older servers that omit capabilities
from both tags and successful show responses therefore publish no operation lanes;
explicit standalone calls with a model remain available.

Structured output requires successful model detail explicitly declaring completion
capability. Embedding-only detail declares it unsupported regardless of the model
name; otherwise, failed or uninformative detail leaves it unknown. A later refresh
can restore supported evidence. Embedding widths use explicit supported dimensions
or the model's declared architecture, excluding auxiliary component widths.
Offering reads use the activated registry snapshot for the exact configured
instance ID without a live request. A zero-weight lane remains visible in that
catalog; selection eligibility belongs to the shared routing owner.

Fleet execution uses `Actor::FleetWorker`, `Runners::FleetWorker` and the shared
responder with its existing policy, identity and exact-selection validation.
Enable `fleet.respond_to_requests` only for the intended configured instance.
Discovery remains local. Generated meta subscriptions and MCP projection of raw
fleet envelopes are disabled; the literal authenticated fleet callback remains
available only through its existing explicit instance opt-in. Ordinary applications
can use this provider without GAIA or agentic extensions.

## Source layout

- `provider.rb`: Ollama endpoints, rendering and NDJSON callback.
- `translator.rb`: Canonical request, response and chunk translation.
- `helpers/callable.rb`: native callable parameter and outcome delegation.
- `helpers/ndjson_stream.rb`: request-owned native framing and EOF validation.
- `helpers/discovery.rb`: Ollama catalog and evidence extraction.
- `runners/discovery.rb`: local native lifecycle integration, with inherited hooks.
- `actors/discovery.rb`: shared discovery actor specialization.
- `actors/fleet_worker.rb` and `runners/fleet_worker.rb`: native fleet execution.

These files live under `lib/legion/extensions/llm/ollama/`. The extension entry
point is `lib/legion/extensions/llm/ollama.rb`.

## Development

Dependencies resolve from RubyGems. Specs keep HTTP and socket boundaries offline.
Run the complete repository gates:

```sh
bundle install
bundle exec rspec --format json --out tmp/rspec_results.json --format progress --out tmp/rspec_progress.txt
bundle exec rubocop -A
```

Runtime dependencies are declared in the gemspec: `lex-llm`, `legion-json`,
`legion-logging`, `legion-settings` and `legion-transport`. No runtime dependency
on `legion-llm` is required.

## License

MIT
