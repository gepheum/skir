defmodule SkirExample.StandaloneServer do
  @moduledoc """
  Standalone HTTP/2 + HTTP/1.1 SkirRPC server (`SkirRpc.RpcServer` from `skir_elixir_rpc`).

  Demonstrates:
    1. Unary RPCs (`AddUser`, `GetUser`) with response headers, trailers, and
       structured `Skir.RpcError` validation details (`InvalidUserDetail`)
    2. Response-streaming RPC (`WatchUsers`) via `RpcServer.using_stream_writer/1`
       pushing live user-creation events until the client cancels
    3. Request-streaming RPC (`BatchAddUsers`) consuming a stream of `User` structs
    4. Full-duplex bidirectional-streaming RPC (`SupportChat`)
    5. Auth header extraction (`:auth_extractor`), server interceptors, gzip
       compression, health status (`/myapi/healthz?service=users`), Skir Studio
       (`/myapi?studio`), and HTTP/1.1 `Skir.SimpleRpcClient` compatibility on the
       same port.
  """

  alias Skir.{Headers, RpcError}
  alias SkirExample.Protocol.{ServiceSkir, UserSkir}

  alias ServiceSkir.{
    AddUserRequest,
    AddUserResponse,
    BatchAddUsersSummary,
    ChatMessage,
    GetUserRequest,
    GetUserResponse,
    InvalidUserDetail,
    UserAddedEvent,
    WatchUsersRequest
  }

  alias SkirRpc.{RpcServer, ServerCallContext, ServerInterceptCall, StreamWriter}
  alias UserSkir.User

  @doc """
  Starts a standalone `SkirRpc.RpcServer` with isolated in-memory state.

  Options:
  - `:host` — listen address (default `"127.0.0.1"`)
  - `:port` — listen port (default `8787`; pass `0` for an ephemeral port)
  - `:quiet` — disable request logging interceptor (default `false`)

  Returns `{:ok, %{server: server, address: address, state_pid: state_pid}}`.
  """
  def start(opts \\ []) do
    host = Keyword.get(opts, :host, "127.0.0.1")
    port = Keyword.get(opts, :port, 8787)
    quiet = Keyword.get(opts, :quiet, false)

    {:ok, state_pid} =
      Agent.start_link(fn ->
        %{users: %{}, watchers: %{}}
      end)

    interceptors =
      if quiet do
        []
      else
        [
          fn %ServerInterceptCall{} = call, next ->
            start_us = System.monotonic_time(:microsecond)

            try do
              next.(call)
            after
              elapsed_ms = (System.monotonic_time(:microsecond) - start_us) / 1000.0
              caller = call.context.auth.caller_name

              IO.puts(
                "[RpcServer] #{call.method.name} from '#{caller}' finished in #{Float.round(elapsed_ms, 1)}ms"
              )
            end
          end
        ]
      end

    server =
      RpcServer.new(
        base_path: "/myapi",
        response_compression: "gzip",
        interceptors: interceptors,
        auth_extractor: fn headers ->
          caller = Headers.get_first(headers, "x-client-name") || "anonymous"
          {:ok, %{caller_name: caller}}
        end
      )
      |> RpcServer.add_method(ServiceSkir.add_user_method(), fn %AddUserRequest{user: user},
                                                                ctx ->
        case store_user(state_pid, user) do
          {:ok, count} ->
            ServerCallContext.set_response_header(ctx, "x-handled-by", "rpc-server")
            ServerCallContext.set_response_trailer(ctx, "x-total-users", Integer.to_string(count))
            {:ok, AddUserResponse.default()}

          {:error, %RpcError{} = err} ->
            {:error, err}
        end
      end)
      |> RpcServer.add_method(ServiceSkir.get_user_method(), fn %GetUserRequest{user_id: user_id},
                                                                ctx ->
        ServerCallContext.set_response_header(ctx, "x-handled-by", "rpc-server")
        found = Agent.get(state_pid, fn st -> Map.get(st.users, user_id) end)
        {:ok, GetUserResponse.new(user: found)}
      end)
      |> RpcServer.add_method(
        ServiceSkir.watch_users_method(),
        RpcServer.using_stream_writer(fn %WatchUsersRequest{include_existing: include_existing},
                                         writer,
                                         ctx ->
          ServerCallContext.set_response_header(ctx, "x-stream-mode", "live")
          ServerCallContext.flush_response_headers(ctx)

          if include_existing do
            existing_users = Agent.get(state_pid, fn st -> Map.values(st.users) end)

            Enum.each(existing_users, fn existing ->
              StreamWriter.write(
                writer,
                UserAddedEvent.new(user: existing, added_at: System.system_time(:millisecond))
              )
            end)
          end

          owner = self()
          ref = make_ref()

          Agent.update(state_pid, fn st ->
            %{st | watchers: Map.put(st.watchers, ref, owner)}
          end)

          ServerCallContext.on_cancel(ctx, fn -> send(owner, {:watch_cancelled, ref}) end)

          try do
            watch_loop(ref, writer, ctx)
          after
            Agent.update(state_pid, fn st ->
              %{st | watchers: Map.delete(st.watchers, ref)}
            end)
          end
        end)
      )
      |> RpcServer.add_method(ServiceSkir.batch_add_users_method(), fn req_stream, ctx ->
        result =
          Enum.reduce_while(req_stream, {:ok, []}, fn user, {:ok, acc} ->
            case store_user(state_pid, user) do
              {:ok, _count} -> {:cont, {:ok, [user.user_id | acc]}}
              {:error, %RpcError{} = err} -> {:halt, {:error, err}}
            end
          end)

        case result do
          {:ok, reversed_ids} ->
            added_ids = Enum.reverse(reversed_ids)
            total = Agent.get(state_pid, fn st -> map_size(st.users) end)
            ServerCallContext.set_response_trailer(ctx, "x-total-users", Integer.to_string(total))

            {:ok,
             BatchAddUsersSummary.new(
               added_count: length(added_ids),
               user_ids: added_ids
             )}

          {:error, %RpcError{} = err} ->
            {:error, err}
        end
      end)
      |> RpcServer.add_method(
        ServiceSkir.support_chat_method(),
        RpcServer.using_stream_writer(fn req_stream, writer, ctx ->
          StreamWriter.write(
            writer,
            ChatMessage.new(
              sender: "bot",
              text: "Welcome #{ctx.auth.caller_name}! How can I help?"
            )
          )

          Enum.each(req_stream, fn %ChatMessage{sender: sender, text: text} ->
            known_users = Agent.get(state_pid, fn st -> map_size(st.users) end)

            StreamWriter.write(
              writer,
              ChatMessage.new(
                sender: "bot",
                text: ~s[Echo to #{sender}: "#{text}" (currently #{known_users} users stored)]
              )
            )
          end)
        end)
      )

    with {:ok, server, address} <- RpcServer.listen(server, host: host, port: port) do
      :ok = RpcServer.set_health_status(server, "users", "SERVING")
      {:ok, %{server: server, address: address, state_pid: state_pid}}
    end
  end

  @doc "Gracefully shuts down the standalone server and stops its in-memory state agent."
  def stop(%{server: server, state_pid: state_pid}, opts \\ []) do
    RpcServer.shutdown(server, opts)
    if Process.alive?(state_pid), do: Agent.stop(state_pid, :normal)
    :ok
  catch
    :exit, _ -> :ok
  end

  defp store_user(state_pid, %User{user_id: user_id, name: name} = user) do
    cond do
      user_id <= 0 ->
        detail_json =
          Skir.encode_json!(
            InvalidUserDetail.type(),
            InvalidUserDetail.new(
              field: "user_id",
              reason: "user_id must be a positive integer"
            )
          )

        err =
          RpcError.new(:invalid_argument, "Invalid user_id: #{user_id}")
          |> RpcError.with_detail(detail_json)

        {:error, err}

      String.trim(name) == "" ->
        detail_json =
          Skir.encode_json!(
            InvalidUserDetail.type(),
            InvalidUserDetail.new(
              field: "name",
              reason: "name must not be empty"
            )
          )

        err =
          RpcError.new(:invalid_argument, "User name must not be empty")
          |> RpcError.with_detail(detail_json)

        {:error, err}

      true ->
        event = UserAddedEvent.new(user: user, added_at: System.system_time(:millisecond))

        {count, watchers} =
          Agent.get_and_update(state_pid, fn st ->
            users = Map.put(st.users, user_id, user)
            {{map_size(users), st.watchers}, %{st | users: users}}
          end)

        Enum.each(watchers, fn {ref, pid} ->
          send(pid, {:user_added, ref, event})
        end)

        {:ok, count}
    end
  end

  defp watch_loop(ref, writer, ctx) do
    if ServerCallContext.cancelled?(ctx) do
      :ok
    else
      receive do
        {:user_added, ^ref, event} ->
          case StreamWriter.write(writer, event) do
            :ok -> watch_loop(ref, writer, ctx)
            {:error, _} -> :ok
          end

        {:watch_cancelled, ^ref} ->
          :ok
      after
        500 ->
          watch_loop(ref, writer, ctx)
      end
    end
  end
end
