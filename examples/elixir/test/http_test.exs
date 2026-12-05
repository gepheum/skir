defmodule SkirExample.HTTPTest do
  use ExUnit.Case, async: false
  alias SkirExample.{Router, Store}
  alias SkirExample.Protocol.ServiceSkir
  alias ServiceSkir.{AddUserRequest, GetUserRequest, GetUserResponse}
  alias SkirExample.Protocol.UserSkir.User
  alias Skir.RPC.{RpcError, ServiceClient}

  setup context do
    store = if context[:application_store], do: Store, else: start_supervised!(Store)

    server =
      start_supervised!({Bandit, plug: {Router, store: store}, ip: {127, 0, 0, 1}, port: 0})

    {:ok, {_address, port}} = ThousandIsland.listener_info(server)
    base = "http://127.0.0.1:#{port}"
    {:ok, base: base, client: ServiceClient.new!(base <> "/myapi")}
  end

  test "Elixir clients add, retrieve, and replace nested users over real HTTP", %{client: client} do
    user =
      User.partial(
        user_id: 42,
        name: "Ada 🌍",
        pets: [User.Pet.partial(name: "Mo", height_in_meters: 1.5)]
      )

    assert {:ok, _} = ServiceSkir.add_user(client, AddUserRequest.new(user: user))

    for method <- [:post, :get] do
      assert {:ok, %GetUserResponse{user: ^user}} =
               ServiceSkir.get_user(client, GetUserRequest.new(user_id: 42), http_method: method)
    end

    assert {:ok, _} =
             ServiceSkir.add_user(client, AddUserRequest.new(user: %{user | name: "Updated"}))

    assert {:ok, %GetUserResponse{user: %User{name: "Updated"}}} =
             ServiceSkir.get_user(client, GetUserRequest.new(user_id: 42))

    assert {:ok, %GetUserResponse{user: nil}} =
             ServiceSkir.get_user(client, GetUserRequest.new(user_id: 999))
  end

  test "invalid additions return HTTP 400 without overwriting existing data", %{client: client} do
    valid = User.partial(user_id: 42, name: "Ada")
    assert {:ok, _} = ServiceSkir.add_user(client, AddUserRequest.new(user: valid))

    for user <- [User.partial(user_id: 0, name: "Ada"), %{valid | name: "   "}] do
      assert {:error, %RpcError{status_code: 400}} =
               ServiceSkir.add_user(client, AddUserRequest.new(user: user))
    end

    assert {:ok, %GetUserResponse{user: ^valid}} =
             ServiceSkir.get_user(client, GetUserRequest.new(user_id: 42))
  end

  test "health, Studio, method discovery, and unknown routes have distinct responses", %{
    base: base
  } do
    assert {200, "OK"} = get(base <> "/health")
    assert {200, landing} = get(base <> "/")
    assert landing =~ "/myapi?studio"
    assert {200, studio} = get(base <> "/myapi?studio")
    assert studio =~ "<skir-studio-app>"
    assert {200, body} = get(base <> "/myapi?list")
    assert Enum.map(JSON.decode!(body)["methods"], & &1["method"]) == ["GetUser", "AddUser"]
    assert {404, _} = get(base <> "/missing")
  end

  @tag application_store: true
  test "HTTP requests recover after supervision restarts the store with empty state", %{
    client: client
  } do
    old = Process.whereis(Store)

    assert {:ok, _} =
             ServiceSkir.add_user(
               client,
               AddUserRequest.new(user: User.partial(user_id: 77, name: "Before restart"))
             )

    monitor = Process.monitor(old)
    Process.exit(old, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^old, :killed}
    new = restarted_store(old, 100)
    assert is_pid(new)

    assert {:ok, %GetUserResponse{user: nil}} =
             ServiceSkir.get_user(client, GetUserRequest.new(user_id: 77))

    assert {:ok, _} =
             ServiceSkir.add_user(
               client,
               AddUserRequest.new(user: User.partial(user_id: 77, name: "After restart"))
             )

    assert {:ok, %GetUserResponse{user: %User{name: "After restart"}}} =
             ServiceSkir.get_user(client, GetUserRequest.new(user_id: 77))
  end

  defp restarted_store(_old, 0), do: flunk("store did not restart")

  defp restarted_store(old, attempts) do
    case Process.whereis(Store) do
      pid when is_pid(pid) and pid != old ->
        pid

      _ ->
        Process.sleep(10)
        restarted_store(old, attempts - 1)
    end
  end

  defp get(url) do
    {:ok, {{_, status, _}, _, body}} =
      :httpc.request(:get, {String.to_charlist(url), []}, [timeout: 2_000], body_format: :binary)

    {status, body}
  end
end
