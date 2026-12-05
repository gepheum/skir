defmodule SkirExample.Store do
  @moduledoc "A supervised in-memory registry. Restarting this process clears its users."
  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, %{}, opts)
  def get(id, server \\ __MODULE__), do: GenServer.call(server, {:get, id})
  def put(user, server \\ __MODULE__), do: GenServer.call(server, {:put, user})

  @impl true
  def init(users), do: {:ok, users}

  @impl true
  def handle_call({:get, id}, _from, users), do: {:reply, Map.get(users, id), users}

  def handle_call({:put, user}, _from, users) do
    # ponytail: one process serializes writes; use durable storage when data must survive restarts.
    {:reply, :ok, Map.put(users, user.user_id, user)}
  end
end
