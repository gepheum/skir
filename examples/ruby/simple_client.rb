# typed: strict
# frozen_string_literal: true

# Sends unary RPCs over HTTP/1.1 using `Skir::SimpleRpcClient` (`skir-client`),
# which has zero extra dependencies and is compatible with BOTH:
#   - Embedded HTTP/1.1 `Skir::Service` (`bundle exec ruby start_service.rb`)
#   - Standalone HTTP/2 `SkirRpc::RpcServer` (`bundle exec ruby standalone_server.rb`)
#
# Run with:
#   bundle exec ruby simple_client.rb

require "skir"
require_relative "skirout/service_skir"
require_relative "skirout/user_skir"

service_url = ENV.fetch("SKIR_URL", "http://127.0.0.1:8787/myapi")

client = Skir::SimpleRpcClient.new(
  service_url,
  headers: { "x-client-name" => "simple-client" }
)

puts "Adding 2 users: John Doe and Tarzan"

client.invoke_remote(
  Skirout::ServiceSkir::AddUser,
  Skirout::ServiceSkir::AddUserRequest.new(
    user: Skirout::UserSkir::User.partial(user_id: 42, name: "John Doe")
  )
)

client.invoke_remote(
  Skirout::ServiceSkir::AddUser,
  Skirout::ServiceSkir::AddUserRequest.new(user: Skirout::UserSkir::TARZAN)
)

puts "Done"

found_user = client.invoke_remote(
  Skirout::ServiceSkir::GetUser,
  Skirout::ServiceSkir::GetUserRequest.new(user_id: 123)
)

puts "Found user: #{found_user.user}"
