# frozen_string_literal: true

require 'legion/extensions/llm/discovery/pipeline'
require 'legion/extensions/llm/ollama/helpers/discovery'

module Legion
  module Extensions
    module Llm
      module Ollama
        module Runners
          # Local discovery uses the shared lifecycle and provider-owned hooks.
          # Hooks are inherited, so they are not registered as remote operations.
          module Discovery
            include Legion::Extensions::Llm::Discovery::Pipeline
            include Legion::Extensions::Llm::Ollama::Helpers::Discovery
            extend Legion::Extensions::Llm::Discovery::Pipeline
            extend Legion::Extensions::Llm::Ollama::Helpers::Discovery
          end
        end
      end
    end
  end
end
