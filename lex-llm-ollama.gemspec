# frozen_string_literal: true

require File.expand_path('lib/legion/extensions/llm/ollama/version', __dir__)

Gem::Specification.new do |spec|
  spec.name          = 'lex-llm-ollama'
  spec.version       = Legion::Extensions::Llm::Ollama::VERSION
  spec.authors       = ['LegionIO']
  spec.summary       = 'LegionIO LLM Ollama provider extension'
  spec.description   = 'Ollama provider integration for the LegionIO LLM routing framework.'
  spec.homepage      = 'https://github.com/LegionIO/lex-llm-ollama'
  spec.license       = 'MIT'
  spec.required_ruby_version = '>= 3.4'

  spec.metadata['homepage_uri'] = spec.homepage
  spec.metadata['source_code_uri'] = spec.homepage
  spec.metadata['documentation_uri'] = spec.homepage
  spec.metadata['changelog_uri'] = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata['bug_tracker_uri'] = "#{spec.homepage}/issues"
  spec.metadata['rubygems_mfa_required'] = 'true'

  spec.files = `git ls-files -z`.split("\x0").reject { |file| file.match(%r{^(spec|test|features|tmp|coverage)/}) }
  spec.require_paths = ['lib']

  spec.add_dependency 'legion-json', '>= 1.2.1'
  spec.add_dependency 'legion-logging', '>= 1.5.0'
  spec.add_dependency 'legion-settings', '>= 1.4.2'
  spec.add_dependency 'legion-transport', '>= 1.4.14'
  # Fleet::CallableParams is the native canonical dispatch boundary from 0.8.14.
  spec.add_dependency 'lex-llm', '>= 0.8.14'
end
