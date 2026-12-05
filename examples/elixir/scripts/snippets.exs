# Run with: mix run --no-start scripts/snippets.exs
alias SkirExample.Protocol.{ServiceSkir, UserSkir}
alias UserSkir.{SubscriptionStatus, User, UserRegistry}

# Native structs: new/1 requires all fields; partial/1 defaults omitted fields.
john =
  User.new(
    user_id: 42,
    name: "John Doe",
    quote: "Coffee is just a socially acceptable form of rage.",
    pets: [
      User.Pet.new(
        name: "Dumbo",
        height_in_meters: 1.0,
        picture: "🐘"
      )
    ],
    subscription_status: :free
  )

jane = User.partial(user_id: 43, name: "Jane Doe")
"" = jane.quote

# Elixir structs are immutable. Use struct update syntax to make a copy.
updated = %{john | name: "John Smith"}
"John Doe" = john.name
"John Smith" = updated.name
"" = User.default().name

# Constant enum cases are atoms; wrapper cases are {:variant, payload} tuples.
:free = SubscriptionStatus.from_json!(1)
start_time = ~U[2025-04-02 11:13:29Z] |> DateTime.to_unix(:millisecond)
trial = {:trial, SubscriptionStatus.Trial.new(start_time: start_time)}
{:trial, %{start_time: ^start_time}} = trial

# Dense JSON preserves field numbers; readable JSON is 2-space indented for debugging.
json = User.encode_json!(john)
^john = User.decode_json!(json)
IO.puts("Dense JSON: #{json}")
IO.puts("Readable JSON:\n#{User.encode_json!(john, format: :readable)}")

# Skir binary also round-trips.
binary = User.encode!(john)
^john = User.decode!(binary)
IO.puts("Binary: #{byte_size(binary)} bytes")

# Schema constants and key-indexed arrays (duplicate keys keep the last entry).
tarzan = UserSkir.tarzan_const()
"Tarzan" = tarzan.name
registry = UserRegistry.new(users: [john, jane, tarzan])
%{42 => ^john, 43 => ^jane, 123 => ^tarzan} = UserRegistry.index_users(registry)

# Runtime reflection and generated RPC method descriptors.
descriptor_json = Skir.RPC.TypeDescriptor.to_json(User.type())
{:ok, parsed_descriptor} = Skir.RPC.TypeDescriptor.from_json(descriptor_json)
^descriptor_json = Skir.RPC.TypeDescriptor.to_json(parsed_descriptor)
%Skir.Method{name: "GetUser", number: 12_345} = ServiceSkir.get_user_method()

IO.puts("PASS: structs, enums, timestamps, JSON, binary, constants, keyed arrays, and reflection")
