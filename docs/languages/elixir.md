# Elixir

This guide explains how to use Skir in an Elixir project. Targets Elixir 1.18+ and Erlang/OTP 27+, running natively on the BEAM.

## Set up

In your `skir.yml` file, add the following snippet under `generators`:

```yaml
- mod: skir-elixir-gen
  outDir: ./lib/skirout
  config: {}
  # Or with a custom module namespace prefix (defaults to Skir.Generated):
  # config:
  #   namespace: SkirExample.Protocol
```

The generated code has a runtime dependency on [`skir_elixir`](https://hex.pm/packages/skir_elixir). Add it to the dependencies in your `mix.exs`:

```elixir
{:skir_elixir, "~> 1.0"}
```

```bash
mix deps.get
npx skir gen
mix compile
```

For more information, see this Elixir project [example](https://github.com/gepheum/skir-elixir-example).

## Generated code guide

The examples below are for the code generated from [this `.skir` file](https://github.com/gepheum/skir-elixir-example/blob/main/skir-src/user.skir). Runnable examples are in [`scripts/snippets.exs`](https://github.com/gepheum/skir-elixir-example/blob/main/scripts/snippets.exs).

### Referring to generated symbols

Each source file generates a module containing constants and RPC helpers. Records have their own nested modules.

```elixir
# Modules generated from "user.skir".
alias SkirExample.Protocol.UserSkir
alias UserSkir.{SubscriptionStatus, User, UserRegistry}

# The nested User.Pet record has its own module.
alias User.Pet
```

### Structs

Skir generates a native Elixir struct for every struct in the `.skir` file. Call `new/1` with a keyword list or map specifying all fields, or `partial/1` when you want omitted fields to default to their zero values.

```elixir
john =
  User.new(
    user_id: 42,
    name: "John Doe",
    quote: "Coffee is just a socially acceptable form of rage.",
    pets: [Pet.new(name: "Dumbo", height_in_meters: 1.0, picture: "🐘")],
    subscription_status: :free
  )

IO.puts(john.name)
# John Doe

# With partial/1, omitted fields default to their zero values.
jane = User.partial(%{user_id: 43, name: "Jane Doe"})
"" = jane.quote
[] = jane.pets

# default/0 returns a struct with every field set to its zero value.
%User{user_id: 0, name: "", pets: [], subscription_status: :unknown} = User.default()
```

Unknown keys raise `KeyError` in both `new/1` and `partial/1`, and missing fields in `new/1` raise `ArgumentError`. Field values are validated during serialization; generated typespecs describe the types for tools such as Dialyzer.

#### Creating modified copies

```elixir
# Elixir structs are immutable. Use struct update syntax to make a copy.
evil_john = %{john | name: "Evil John", quote: "I solemnly swear I am up to no good."}

"Evil John" = evil_john.name
42 = evil_john.user_id
"John Doe" = john.name
```

### Enums

The definition of the `SubscriptionStatus` enum in the `.skir` file is:

```skir
enum SubscriptionStatus {
  free;
  trial: Trial;
  premium;

  struct Trial {
    start_time: timestamp;
  }
}
```

Constant variants are atoms; variants carrying a value are `{:variant, payload}` tuples. Every enum has an implicit `:unknown` default.

#### Constructing enum values

```elixir
# Timestamps are integers representing Unix milliseconds.
start_time = ~U[2025-04-02 11:13:29Z] |> DateTime.to_unix(:millisecond)
trial_status = {:trial, SubscriptionStatus.Trial.new(start_time: start_time)}

statuses = [SubscriptionStatus.default(), :free, :premium, trial_status]
[:unknown, :free, :premium, {:trial, %SubscriptionStatus.Trial{}}] = statuses
```

#### Pattern matching on enums

```elixir
get_info_text = fn
  :free -> "Free user"
  :premium -> "Premium user"
  {:trial, trial} -> "On trial since " <> Integer.to_string(trial.start_time)
  :unknown -> "Unknown subscription status"
  {:unknown, _metadata} -> "Unrecognized subscription status"
end

"Free user" = get_info_text.(john.subscription_status)
"On trial since 1743592409000" = get_info_text.(trial_status)
```

### Serialization

Generated record modules expose JSON and binary codecs. Non-bang functions return `{:ok, value}` or `{:error, %Skir.Error{}}`. Functions ending in `!` return the value directly or raise `Skir.Error`.

```elixir
# Dense JSON uses field numbers rather than names (the default).
# Use this format when you plan to deserialize the value later.
{:ok, john_json} = User.encode_json(john)
{:ok, ^john} = User.decode_json(john_json)

# Readable JSON uses 2-space indented objects with field names (for debugging only).
IO.puts(User.encode_json!(john, format: :readable))

# JSON terms and JSON strings are separate APIs.
term = User.to_json!(john)
^john = User.from_json!(term)

# Skir binary is compact and compatible across all Skir runtimes.
binary = User.encode!(john)
^john = User.decode!(binary)
```

Pass `unknown_fields: :preserve` to `decode/2`, `decode_json/2`, or `from_json/2` when forwarding trusted data so unrecognized dense-JSON or binary fields survive round-trips in the same format.

#### Primitive serializers

Use `Skir` functions with a type handle to serialize primitive values. Timestamps use Unix milliseconds; bytes use Elixir binaries.

```elixir
1 = Skir.to_json!(:bool, true)
3 = Skir.to_json!(:int32, 3)
"9223372036854775807" = Skir.to_json!(:int64, 9_223_372_036_854_775_807)
1.5 = Skir.to_json!(:float32, 1.5)
1.5 = Skir.to_json!(:float64, 1.5)
"Foo" = Skir.to_json!(:string, "Foo")
1_743_592_409_000 = Skir.to_json!(:timestamp, start_time)
```

#### Composite serializers

Optional values use `nil`; arrays use lists.

```elixir
# Optional serializer:
"foo" = Skir.to_json!({:optional, :string}, "foo")
nil = Skir.to_json!({:optional, :string}, nil)

# List serializer:
[1, 0] = Skir.to_json!({:array, :bool}, [true, false])

# Lists of generated records use the record's type handle.
{:ok, users_json} = Skir.encode_json({:array, User.type()}, [john, jane])
{:ok, [^john, ^jane]} = Skir.decode_json({:array, User.type()}, users_json)
```

### Constants

```elixir
# Schema constants are zero-arity functions on the source-file module.
tarzan = UserSkir.tarzan_const()
"Tarzan" = tarzan.name
123 = tarzan.user_id
IO.puts(User.encode_json!(tarzan, format: :readable))
```

### Keyed arrays

Arrays with a key field generate an `index_<field>/1` helper returning a map. If duplicate keys are present, the last item wins.

```skir
struct UserRegistry {
  users: [User|user_id];
}
```

```elixir
registry = UserRegistry.new(users: [john, tarzan])
users_by_id = UserRegistry.index_users(registry)

^john = Map.fetch!(users_by_id, 42)
^tarzan = Map.fetch!(users_by_id, 123)
```

### SkirRPC services

#### Starting a server

Use `SkirRpc.RpcServer` (from `skir_elixir_rpc`) to run a standalone HTTP/2 + HTTP/1.1 server with streaming support:

```elixir
alias SkirExample.Protocol.ServiceSkir
alias ServiceSkir.{ChatMessage, GetUserRequest, GetUserResponse}
alias SkirRpc.{RpcServer, StreamWriter}

server =
  RpcServer.new(base_path: "/myapi")
  |> RpcServer.add_method(ServiceSkir.get_user_method(), fn %GetUserRequest{user_id: id}, _ctx ->
    {:ok, GetUserResponse.new(user: Map.get(users, id))}
  end)
  |> RpcServer.add_method(
    ServiceSkir.support_chat_method(),
    RpcServer.using_stream_writer(fn req_stream, writer, _ctx ->
      Enum.each(req_stream, fn %ChatMessage{text: text} ->
        StreamWriter.write(writer, ChatMessage.new(sender: "bot", text: "Echo: #{text}"))
      end)
    end)
  )

{:ok, _server, _address} = RpcServer.listen(server, host: "127.0.0.1", port: 8787)
```

Full examples: [Standalone HTTP/2 (`RpcServer`)](https://github.com/gepheum/skir-elixir-example/blob/main/scripts/standalone_server.exs), [Embedded Plug + Bandit (`rpc.ex`](https://github.com/gepheum/skir-elixir-example/blob/main/lib/skir_example/rpc.ex) & [`router.ex`)](https://github.com/gepheum/skir-elixir-example/blob/main/lib/skir_example/router.ex).

#### Calling a service

```elixir
alias SkirExample.Protocol.ServiceSkir
alias ServiceSkir.{GetUserRequest, WatchUsersRequest}
alias SkirRpc.StreamingRpcClient

client = StreamingRpcClient.new!("http://127.0.0.1:8787/myapi")

# Unary call
{:ok, res} =
  StreamingRpcClient.invoke_remote(
    client,
    ServiceSkir.get_user_method(),
    GetUserRequest.new(user_id: 42)
  )
IO.puts(res.user && res.user.name)

# Response streaming
{:ok, watch_call} =
  StreamingRpcClient.invoke_remote(
    client,
    ServiceSkir.watch_users_method(),
    WatchUsersRequest.new(include_existing: true)
  )
for event <- Enum.take(watch_call, 1), do: IO.puts(event.user.name)
```

Use `Skir.SimpleRpcClient` (from `skir_elixir`) for zero-dependency HTTP/1.1 unary calls.

Full examples: [StreamingRpcClient](https://github.com/gepheum/skir-elixir-example/blob/main/scripts/streaming_client.exs), [SimpleRpcClient](https://github.com/gepheum/skir-elixir-example/blob/main/scripts/simple_client.exs).

### Reflection

Reflection allows you to inspect, serialize, and parse a Skir `TypeDescriptor` at runtime. The generated `type/0` function returns the record's public type handle.

```elixir
descriptor_json = Skir.RPC.TypeDescriptor.to_json(User.type())
IO.puts(descriptor_json)

# Parse a TypeDescriptor back from JSON.
{:ok, parsed} = Skir.RPC.TypeDescriptor.from_json(descriptor_json)
^descriptor_json = Skir.RPC.TypeDescriptor.to_json(parsed)
```

For the full runtime API, see [HexDocs](https://hexdocs.pm/skir_elixir).
