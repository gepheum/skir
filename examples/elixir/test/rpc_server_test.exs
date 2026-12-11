defmodule SkirExample.RpcServerTest do
  use ExUnit.Case, async: false

  alias Skir.{Headers, RpcError, SimpleRpcClient}
  alias SkirExample.Protocol.{ServiceSkir, UserSkir}
  alias SkirExample.StandaloneServer

  alias ServiceSkir.{
    AddUserRequest,
    BatchAddUsersSummary,
    ChatMessage,
    GetUserRequest,
    GetUserResponse,
    InvalidUserDetail,
    UserAddedEvent,
    WatchUsersRequest
  }

  alias SkirRpc.{
    BidiDuplexCall,
    ClientWritableCall,
    ServerStreamingCall,
    StreamingRpcClient
  }

  alias UserSkir.User

  setup do
    {:ok, handle} = StandaloneServer.start(host: "127.0.0.1", port: 0, quiet: true)

    client =
      StreamingRpcClient.new!(handle.address.url,
        default_headers: %{"x-client-name" => "elixir-test-client"},
        request_compression: "gzip"
      )

    simple_client =
      SimpleRpcClient.new!(handle.address.url,
        default_headers: %{"x-client-name" => "simple-test-client"},
        timeout_ms: 5_000
      )

    on_exit(fn ->
      StreamingRpcClient.close(client)
      StandaloneServer.stop(handle, grace_period_ms: 1_000)
    end)

    {:ok, url: handle.address.url, client: client, simple_client: simple_client}
  end

  test "health check reports SERVING for users and overall server", %{client: client, url: url} do
    assert {:ok, "SERVING"} = StreamingRpcClient.check_health(client, "users")
    assert {:ok, "SERVING"} = StreamingRpcClient.check_health(client, "")

    {:ok, {{_, status, _}, _, body}} =
      :httpc.request(
        :get,
        {String.to_charlist("#{url}/healthz?service=users"), []},
        [timeout: 2_000],
        body_format: :binary
      )

    assert status == 200
    assert body == "SERVING"
  end

  test "unary AddUser and GetUser return headers, trailers, and stored users", %{client: client} do
    parent = self()
    tarzan = UserSkir.tarzan_const()

    assert {:ok, _} =
             StreamingRpcClient.invoke_remote(
               client,
               ServiceSkir.add_user_method(),
               AddUserRequest.new(user: tarzan),
               on_headers: fn hdrs ->
                 send(parent, {:hdr, Headers.get_first(hdrs, "x-handled-by")})
               end,
               on_trailers: fn trailers ->
                 send(parent, {:trl, Headers.get_first(trailers, "x-total-users")})
               end
             )

    assert_receive {:hdr, "rpc-server"}, 1_000
    assert_receive {:trl, "1"}, 1_000

    assert {:ok, %GetUserResponse{user: %User{user_id: 123, name: "Tarzan"}}} =
             StreamingRpcClient.invoke_remote(
               client,
               ServiceSkir.get_user_method(),
               GetUserRequest.new(user_id: 123)
             )

    assert {:ok, %GetUserResponse{user: nil}} =
             StreamingRpcClient.invoke_remote(
               client,
               ServiceSkir.get_user_method(),
               GetUserRequest.new(user_id: 999)
             )
  end

  test "invalid users return structured RpcError with InvalidUserDetail JSON", %{client: client} do
    assert {:error, %RpcError{code: :invalid_argument} = err1} =
             StreamingRpcClient.invoke_remote(
               client,
               ServiceSkir.add_user_method(),
               AddUserRequest.new(user: User.partial(user_id: 0, name: "Bad Id"))
             )

    assert err1.detail != ""

    assert %InvalidUserDetail{field: "user_id"} =
             Skir.decode_json!(InvalidUserDetail.type(), err1.detail)

    assert {:error, %RpcError{code: :invalid_argument} = err2} =
             StreamingRpcClient.invoke_remote(
               client,
               ServiceSkir.add_user_method(),
               AddUserRequest.new(user: User.partial(user_id: 5, name: "   "))
             )

    assert err2.detail != ""

    assert %InvalidUserDetail{field: "name"} =
             Skir.decode_json!(InvalidUserDetail.type(), err2.detail)
  end

  test "request-streaming BatchAddUsers works via enumerable and open_stream", %{client: client} do
    assert {:ok, %BatchAddUsersSummary{added_count: 2, user_ids: [10, 11]}} =
             StreamingRpcClient.invoke_remote(
               client,
               ServiceSkir.batch_add_users_method(),
               [
                 User.partial(user_id: 10, name: "Jane"),
                 User.partial(user_id: 11, name: "Porter")
               ]
             )

    assert {:ok, upload} =
             StreamingRpcClient.open_stream(client, ServiceSkir.batch_add_users_method())

    assert :ok = ClientWritableCall.write(upload, User.partial(user_id: 12, name: "Kala"))
    assert :ok = ClientWritableCall.write(upload, User.partial(user_id: 13, name: "Terk"))
    assert :ok = ClientWritableCall.end_stream(upload)

    assert {:ok, %BatchAddUsersSummary{added_count: 2, user_ids: [12, 13]}} =
             ClientWritableCall.response(upload)
  end

  test "response-streaming WatchUsers emits existing and live events and cancels cleanly", %{
    client: client
  } do
    assert {:ok, _} =
             StreamingRpcClient.invoke_remote(
               client,
               ServiceSkir.add_user_method(),
               AddUserRequest.new(user: User.partial(user_id: 1, name: "Existing"))
             )

    {:ok, watch_existing} =
      StreamingRpcClient.invoke_remote(
        client,
        ServiceSkir.watch_users_method(),
        WatchUsersRequest.new(include_existing: true)
      )

    assert {:ok, hdrs} = ServerStreamingCall.headers(watch_existing)
    assert Headers.get_first(hdrs, "x-stream-mode") == "live"

    assert [%UserAddedEvent{user: %User{user_id: 1, name: "Existing"}}] =
             Enum.take(watch_existing, 1)

    {:ok, watch_live} =
      StreamingRpcClient.invoke_remote(
        client,
        ServiceSkir.watch_users_method(),
        WatchUsersRequest.new(include_existing: false)
      )

    assert {:ok, _} = ServerStreamingCall.headers(watch_live)

    task =
      Task.async(fn ->
        StreamingRpcClient.invoke_remote(
          client,
          ServiceSkir.add_user_method(),
          AddUserRequest.new(user: User.partial(user_id: 99, name: "Tantor"))
        )
      end)

    assert [%UserAddedEvent{user: %User{user_id: 99, name: "Tantor"}}] = Enum.take(watch_live, 1)
    assert {:ok, _} = Task.await(task)
  end

  test "bidi-streaming SupportChat exchanges welcome and echo messages", %{client: client} do
    assert {:ok, chat} =
             StreamingRpcClient.open_stream(client, ServiceSkir.support_chat_method())

    assert {:ok, %ChatMessage{sender: "bot", text: welcome}} = BidiDuplexCall.recv(chat)
    assert welcome =~ "elixir-test-client"

    assert :ok =
             BidiDuplexCall.write(chat, ChatMessage.new(sender: "alice", text: "Hello bot"))

    assert {:ok, %ChatMessage{sender: "bot", text: reply}} = BidiDuplexCall.recv(chat)
    assert reply =~ ~s[Echo to alice: "Hello bot"]

    assert :ok = BidiDuplexCall.end_stream(chat)
    assert :eof = BidiDuplexCall.recv(chat)
  end

  test "SimpleRpcClient works over HTTP/1.1 against standalone RpcServer", %{
    simple_client: simple_client
  } do
    assert {:ok, _} =
             SimpleRpcClient.invoke_remote(
               simple_client,
               ServiceSkir.add_user_method(),
               AddUserRequest.new(user: User.partial(user_id: 42, name: "John Doe"))
             )

    assert {:ok, %GetUserResponse{user: %User{user_id: 42, name: "John Doe"}}} =
             SimpleRpcClient.invoke_remote(
               simple_client,
               ServiceSkir.get_user_method(),
               GetUserRequest.new(user_id: 42)
             )
  end
end
