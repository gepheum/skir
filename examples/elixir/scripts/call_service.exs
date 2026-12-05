# Start the server in another terminal: iex -S mix
# Then run: mix run --no-start scripts/call_service.exs
alias SkirExample.Protocol.{ServiceSkir, UserSkir}
alias ServiceSkir.{AddUserRequest, GetUserRequest, GetUserResponse}
alias UserSkir.User

client = Skir.RPC.ServiceClient.new!(System.get_env("SKIR_URL", "http://127.0.0.1:8787/myapi"))
john = User.partial(user_id: 42, name: "John Doe", subscription_status: :free)
tarzan = UserSkir.tarzan_const()

for user <- [john, tarzan] do
  {:ok, _} = ServiceSkir.add_user(client, AddUserRequest.new(user: user), timeout: 3_000)
  IO.puts("Added #{user.name}")
end

{:ok, %GetUserResponse{user: %User{name: "Tarzan"} = found}} =
  ServiceSkir.get_user(client, GetUserRequest.new(user_id: 123),
    http_method: :get,
    headers: [{"x-request-id", "elixir-example"}],
    timeout: 3_000
  )

IO.puts("Retrieved:\n#{User.encode_json!(found, format: :readable)}")
