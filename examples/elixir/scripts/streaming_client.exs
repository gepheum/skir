# Elixir HTTP/2 SkirRPC client (`SkirRpc.StreamingRpcClient` from `skir_elixir_rpc`).
#
# Prerequisite — start the standalone HTTP/2 SkirRPC server in another terminal:
#   mix run --no-start scripts/standalone_server.exs
#
# Then run:
#   mix run --no-start scripts/streaming_client.exs

alias Skir.{Headers, RpcError}
alias SkirExample.Protocol.{ServiceSkir, UserSkir}

alias ServiceSkir.{
  AddUserRequest,
  ChatMessage,
  GetUserRequest,
  InvalidUserDetail,
  WatchUsersRequest
}

alias SkirRpc.{
  BidiDuplexCall,
  ClientWritableCall,
  ServerStreamingCall,
  StreamingRpcClient
}

alias UserSkir.User

service_url = System.get_env("SKIR_URL", "http://127.0.0.1:8787/myapi")

client =
  StreamingRpcClient.new!(service_url,
    default_headers: %{"x-client-name" => "elixir-h2-client"},
    request_compression: "gzip"
  )

try do
  # 1. Built-in health check
  {:ok, health} = StreamingRpcClient.check_health(client, "users")
  IO.puts("1. Health status of 'users': #{health}")

  # 2. Unary RPCs with response headers & trailers
  parent = self()

  {:ok, _} =
    StreamingRpcClient.invoke_remote(
      client,
      ServiceSkir.add_user_method(),
      AddUserRequest.new(user: UserSkir.tarzan_const()),
      on_headers: fn hdrs ->
        IO.puts("2. AddUser handled by: #{Headers.get_first(hdrs, "x-handled-by") || "?"}")
      end,
      on_trailers: fn trailers ->
        send(parent, {:total_users, Headers.get_first(trailers, "x-total-users") || "?"})
      end
    )

  total_users_trailer =
    receive do
      {:total_users, val} -> val
    after
      1_000 -> "?"
    end

  {:ok, fetched} =
    StreamingRpcClient.invoke_remote(
      client,
      ServiceSkir.get_user_method(),
      GetUserRequest.new(user_id: UserSkir.tarzan_const().user_id)
    )

  IO.puts(
    "   Retrieved user: #{fetched.user && fetched.user.name} (total users trailer: #{total_users_trailer})"
  )

  # 3. Structured `Skir.RpcError` with JSON detail payload
  {:error, %RpcError{code: :invalid_argument} = err} =
    StreamingRpcClient.invoke_remote(
      client,
      ServiceSkir.add_user_method(),
      AddUserRequest.new(user: User.partial(user_id: 0, name: "Invalid"))
    )

  detail =
    case err.detail do
      "" -> nil
      json -> Skir.decode_json!(InvalidUserDetail.type(), json)
    end

  IO.puts(
    ~s[3. Caught expected #{err.code}: "#{err.message}" -> detail: field='#{detail && detail.field}', reason='#{detail && detail.reason}']
  )

  # 4. Request-streaming RPC (`BatchAddUsers`)
  # Option A: pass an Enumerable directly to `invoke_remote`
  {:ok, summary1} =
    StreamingRpcClient.invoke_remote(
      client,
      ServiceSkir.batch_add_users_method(),
      [
        User.partial(user_id: 10, name: "Jane Porter"),
        User.partial(user_id: 11, name: "Professor Porter")
      ]
    )

  IO.puts(
    "4a. BatchAddUsers (enumerable): added #{summary1.added_count} users (#{Enum.join(summary1.user_ids, ", ")})"
  )

  # Option B: push messages imperatively with `open_stream`
  {:ok, upload} = StreamingRpcClient.open_stream(client, ServiceSkir.batch_add_users_method())
  :ok = ClientWritableCall.write(upload, User.partial(user_id: 12, name: "Kala"))
  :ok = ClientWritableCall.write(upload, User.partial(user_id: 13, name: "Terk"))
  :ok = ClientWritableCall.end_stream(upload)
  {:ok, summary2} = ClientWritableCall.response(upload)

  IO.puts(
    "4b. BatchAddUsers (open_stream): added #{summary2.added_count} users (#{Enum.join(summary2.user_ids, ", ")})"
  )

  # 5. Response-streaming RPC (`WatchUsers`)
  {:ok, watch_call} =
    StreamingRpcClient.invoke_remote(
      client,
      ServiceSkir.watch_users_method(),
      WatchUsersRequest.new(include_existing: false)
    )

  {:ok, _watch_headers} = ServerStreamingCall.headers(watch_call)

  insert_task =
    Task.async(fn ->
      StreamingRpcClient.invoke_remote(
        client,
        ServiceSkir.add_user_method(),
        AddUserRequest.new(user: User.partial(user_id: 99, name: "Tantor"))
      )
    end)

  # Enum.take(1) automatically sends HTTP/2 RST_STREAM(CANCEL) after reading 1 event!
  [event] = Enum.take(watch_call, 1)

  IO.puts(
    "5. WatchUsers live event: user ##{event.user.user_id} (#{event.user.name}) added at #{event.added_at}"
  )

  {:ok, _} = Task.await(insert_task)

  # 6. Full-duplex bidirectional-streaming RPC (`SupportChat`)
  {:ok, chat} = StreamingRpcClient.open_stream(client, ServiceSkir.support_chat_method())

  {:ok, welcome} = BidiDuplexCall.recv(chat)
  IO.puts("6. SupportChat [#{welcome.sender}]: #{welcome.text}")

  for text <- ["Hi there!", "Are my users saved?"] do
    :ok = BidiDuplexCall.write(chat, ChatMessage.new(sender: "alice", text: text))
    {:ok, reply} = BidiDuplexCall.recv(chat)
    IO.puts("6. SupportChat [#{reply.sender}]: #{reply.text}")
  end

  :ok = BidiDuplexCall.end_stream(chat)
  :eof = BidiDuplexCall.recv(chat)
after
  StreamingRpcClient.close(client)
end
