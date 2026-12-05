defmodule SkirExample.RPC do
  @moduledoc "Registers business handlers using the generated Skir method helpers."
  alias SkirExample.Store
  alias SkirExample.Protocol.ServiceSkir
  alias ServiceSkir.{AddUserResponse, GetUserResponse}
  alias Skir.RPC.Service
  require Logger

  def service(store \\ Store) do
    Service.new(
      error_logger: fn info -> Logger.warning("#{info.method_name}: #{info.message}") end
    )
    |> ServiceSkir.add_get_user(fn request, _metadata ->
      {:ok, GetUserResponse.new(user: Store.get(request.user_id, store))}
    end)
    |> ServiceSkir.add_add_user(fn request, _metadata ->
      cond do
        request.user.user_id == 0 ->
          {:error, Skir.RPC.error(400, "user_id must be non-zero")}

        String.trim(request.user.name) == "" ->
          {:error, Skir.RPC.error(400, "name must not be blank")}

        true ->
          :ok = Store.put(request.user, store)
          {:ok, AddUserResponse.new()}
      end
    end)
  end
end
