# Sends unary RPCs over HTTP/1.1 using `Skir.SimpleRpcClient` (`skir_elixir`),
# which has zero third-party dependencies and is compatible with BOTH:
#   - Embedded HTTP/1.1 `Skir.RPC.Service` (`iex -S mix`)
#   - Standalone HTTP/2 `SkirRpc.RpcServer` (`mix run --no-start scripts/standalone_server.exs`)
#
# Run with:
#   mix run --no-start scripts/simple_client.exs

alias Skir.SimpleRpcClient
alias SkirExample.Protocol.{ServiceSkir, UserSkir}
alias ServiceSkir.{AddUserRequest, GetUserRequest, GetUserResponse}
alias UserSkir.User

service_url = System.get_env("SKIR_URL", "http://127.0.0.1:8787/myapi")

client =
  SimpleRpcClient.new!(service_url,
    default_headers: %{"x-client-name" => "simple-client"},
    timeout_ms: 3_000
  )

IO.puts("Adding 2 users: John Doe and Tarzan")

{:ok, _} =
  SimpleRpcClient.invoke_remote(
    client,
    ServiceSkir.add_user_method(),
    AddUserRequest.new(user: User.partial(user_id: 42, name: "John Doe"))
  )

{:ok, _} =
  SimpleRpcClient.invoke_remote(
    client,
    ServiceSkir.add_user_method(),
    AddUserRequest.new(user: UserSkir.tarzan_const())
  )

IO.puts("Done")

{:ok, %GetUserResponse{user: found}} =
  SimpleRpcClient.invoke_remote(
    client,
    ServiceSkir.get_user_method(),
    GetUserRequest.new(user_id: 123)
  )

IO.puts("Found user:\n#{User.encode_json!(found, format: :readable)}")
