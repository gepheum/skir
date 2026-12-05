defmodule SkirExample.StoreTest do
  use ExUnit.Case, async: true
  alias SkirExample.Store
  alias SkirExample.Protocol.UserSkir.User

  test "independent concurrent writes survive and existing users can be replaced" do
    store = start_supervised!(Store)
    assert Store.get(42, store) == nil

    1..32
    |> Task.async_stream(fn id ->
      Store.put(User.partial(user_id: id, name: "User #{id}"), store)
    end)
    |> Enum.each(fn result -> assert result == {:ok, :ok} end)

    for id <- 1..32, do: assert(Store.get(id, store).name == "User #{id}")
    assert :ok = Store.put(User.partial(user_id: 1, name: "Updated"), store)
    assert Store.get(1, store).name == "Updated"
  end
end
