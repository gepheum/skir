# frozen_string_literal: true

require_relative "lib/skir_rpc/version"

Gem::Specification.new do |spec|
  spec.name          = "skir-rpc"
  spec.version       = SkirRpc::VERSION
  spec.authors       = ["Gepheum"]
  spec.email         = ["gepheum@gmail.com"]

  spec.summary       = "Official Ruby HTTP/2 server and streaming client for SkirRPC"
  spec.description   = "Standalone HTTP/2 + HTTP/1.1 RpcServer and multiplexed HTTP/2 StreamingRpcClient for Skir."
  spec.homepage      = "https://github.com/gepheum/skir"
  spec.license       = "MIT"
  spec.required_ruby_version = ">= 3.1.0"

  spec.files         = Dir["lib/**/*.rb", "README.md", "LICENSE"]
  spec.require_paths = ["lib"]

  spec.add_dependency "base64"
  spec.add_dependency "http-2", "~> 1.0"
  spec.add_dependency "logger"
  spec.add_dependency "skir-client", ">= 0.1.15"
  spec.add_dependency "sorbet-runtime", ">= 0.5"
  spec.add_development_dependency "minitest", ">= 5.0"
  spec.add_development_dependency "rake", ">= 13.0"
  spec.add_development_dependency "sorbet", ">= 0.5"
end
