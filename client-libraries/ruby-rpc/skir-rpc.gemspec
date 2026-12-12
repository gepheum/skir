# frozen_string_literal: true

require_relative "lib/skir_rpc/version"

Gem::Specification.new do |spec|
  spec.name          = "skir-rpc"
  spec.version       = SkirRpc::VERSION
  spec.authors       = ["Gepheum"]
  spec.email         = ["gepheum@gmail.com"]

  spec.summary       = "HTTP/2 streaming RPC server and client for SkirRPC in Ruby — alternative to gRPC"
  spec.description   = "Standalone single-port HTTP/2 + HTTP/1.1 RpcServer and multiplexed HTTP/2 StreamingRpcClient for Skir across 20 languages. Supports unary, server, client, and bidirectional streaming, TLS/mTLS, deadlines, compression, interceptors, health checks, browser fetch() without Envoy, and built-in RPC Studio."
  spec.homepage      = "https://skir.build/docs/skirrpc"
  spec.license       = "MIT"
  spec.required_ruby_version = ">= 3.1.0"

  spec.metadata = {
    "homepage_uri"      => "https://skir.build/docs/skirrpc",
    "source_code_uri"   => "https://github.com/gepheum/skir/tree/main/client-libraries/ruby-rpc",
    "documentation_uri" => "https://skir.build/docs/ruby",
    "bug_tracker_uri"   => "https://github.com/gepheum/skir/issues"
  }

  spec.files         = Dir["lib/**/*.rb", "README.md", "LICENSE"]
  spec.require_paths = ["lib"]

  spec.add_dependency "base64"
  spec.add_dependency "http-2", "~> 1.0"
  spec.add_dependency "logger"
  spec.add_dependency "skir-client", ">= 0.1.17"
  spec.add_dependency "sorbet-runtime", ">= 0.5"
  spec.add_development_dependency "minitest", ">= 5.0"
  spec.add_development_dependency "rake", ">= 13.0"
  spec.add_development_dependency "sorbet", ">= 0.5"
end
