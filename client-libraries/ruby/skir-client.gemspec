# frozen_string_literal: true

require_relative "lib/skir/version"

Gem::Specification.new do |spec|
  spec.name          = "skir-client"
  spec.version       = Skir::VERSION
  spec.authors       = ["Gepheum"]
  spec.email         = ["gepheum@gmail.com"]

  spec.summary       = "Ruby runtime for Skir — schema language, serialization & RPC alternative to Protobuf/gRPC"
  spec.description   = "Runtime library for Skir-generated Ruby code across 20 languages. Provides deeply immutable structs, tagged unions with Sorbet exhaustiveness, rename-safe dense JSON and compact binary serialization, keyed arrays, and built-in HTTP/1.1 RPCs."
  spec.homepage      = "https://skir.build/docs/ruby"
  spec.license       = "MIT"
  spec.required_ruby_version = ">= 3.1.0"

  spec.metadata = {
    "homepage_uri"      => "https://skir.build/docs/ruby",
    "source_code_uri"   => "https://github.com/gepheum/skir/tree/main/client-libraries/ruby",
    "documentation_uri" => "https://skir.build/docs/ruby",
    "bug_tracker_uri"   => "https://github.com/gepheum/skir/issues"
  }

  spec.files         = Dir["lib/**/*.rb", "README.md", "LICENSE"]
  spec.require_paths = ["lib"]

  spec.add_dependency "base64"
  spec.add_dependency "logger"
  spec.add_dependency "sorbet-runtime", ">= 0.5"
  spec.add_development_dependency "minitest", ">= 5.0"
  spec.add_development_dependency "rake", ">= 13.0"
  spec.add_development_dependency "rubocop", ">= 1.0"
  spec.add_development_dependency "sorbet", ">= 0.5"
end
