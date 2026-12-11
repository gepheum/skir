# Gleam

This guide explains how to use Skir in a Gleam project.

## Set up

In your `skir.yml` file, add the following snippet under `generators`:

```yaml
- mod: skir-gleam-gen
  outDir: ./src/skirout
  config: {}
```

Or if you prefer not to place `skirout` directly under `src`:

```yaml
- mod: skir-gleam-gen
  outDir: ./src/generated/skirout
  config:
    importPathToSkirout: generated/skirout
```

The generated Gleam code has a runtime dependency on `skir_client`. Add it to your project with:

```bash
gleam add skir_client
```

For more information, see this Gleam project [example](https://github.com/gepheum/skir-gleam-example).

## Generated code guide

The examples below are for the code generated from [this](https://github.com/gepheum/skir-gleam-example/blob/main/skir-src/user.skir) .skir file.

### Referring to generated symbols

```gleam
// Import the module generated from "user.skir"
import skirout/user

// Now you can use: user.User, user.SubscriptionStatus, user.tarzan_const, etc.
```

### Structs

Skir generates a plain Gleam record for every struct in the .skir file.

```gleam
import skir_client
import skir_client/timestamp
import skirout/user

// Construct a User using the generated helper function.
// The helper sets the `unrecognized_` field automatically.
let john =
  user.user_new(
    name: "John Doe",
    pets: [
      user.user__pet_new(height_in_meters: 1.0, name: "Dumbo", picture: "🐘"),
    ],
    quote: "Coffee is just a socially acceptable form of rage.",
    subscription_status: user.SubscriptionStatusFree,
    user_id: 42,
  )

io.println(john.name)
// John Doe

// `user_default` holds the default value with every field at its zero value.
io.println(user.user_default.name)
// (empty string)
io.println(int.to_string(user.user_default.user_id))
// 0

// Combining the _default constant with Gleam's record update syntax allows
// you to instantiate a struct by only specifying a subset of its fields;
// the remaining fields are set to their default values.
let jane = user.User(..user.user_default, user_id: 43, name: "Jane Doe")

io.println(jane.quote)
// (empty string)
io.println(int.to_string(list.length(jane.pets)))
// 0
```

#### Creating modified copies

```gleam
// Gleam records are immutable.
// To make a modified copy, use record update syntax on the original.
let evil_john =
  user.User(
    ..john,
    name: "Evil John",
    quote: "I solemnly swear I am up to no good.",
  )

io.println(evil_john.name)
// Evil John
io.println(int.to_string(evil_john.user_id))
// 42 (copied from john)
```

### Enums

The definition of the `SubscriptionStatus` enum in the .skir file is:

```skir
enum SubscriptionStatus {
  free;
  trial: Trial;
  premium;
}
```

Skir generates a Gleam custom type for every enum in the .skir file.

#### Constructing enum values

```gleam
let _statuses = [
  // Unknown is the default and is present in all Skir enums.
  user.subscription_status_unknown,
  user.SubscriptionStatusFree,
  user.SubscriptionStatusPremium,
  // Wrapper variants carry an inner struct.
  user.SubscriptionStatusTrialX(
    user.subscription_status__trial_new(
      start_time: timestamp.Timestamp(unix_millis: 1_743_592_409_000),
    ),
  ),
]
```

#### Pattern matching on enums

```gleam
let get_info_text = fn(status: user.SubscriptionStatus) -> String {
  case status {
    user.SubscriptionStatusFree -> "Free user"
    user.SubscriptionStatusPremium -> "Premium user"
    user.SubscriptionStatusTrialX(t) ->
      "On trial since " <> int.to_string(t.start_time.unix_millis)
    user.SubscriptionStatusUnknown(_) -> "Unknown subscription status"
  }
}

io.println(get_info_text(john.subscription_status))
// Free user

let trial_status =
  user.SubscriptionStatusTrialX(
    user.subscription_status__trial_new(
      start_time: timestamp.Timestamp(unix_millis: 1_743_592_409_000),
    ),
  )
io.println(get_info_text(trial_status))
// On trial since 1743592409000
```

### Serialization

The serializer for a type is returned by calling the generated `*_serializer()` function. Use functions from `skir_client` to serialize and deserialize values.

```gleam
let serializer = user.user_serializer()

// Serialize to dense JSON (field-number-based; the default mode).
// Use this when you plan to deserialize the value later. Because field
// names are not included, renaming a field remains backward-compatible.
let john_dense_json = skir_client.to_dense_json_code(serializer, john)
io.println(john_dense_json)
// [42,"John Doe",...]

// Serialize to readable (name-based, indented) JSON.
// Use this mainly for debugging.
io.println(skir_client.to_readable_json_code(serializer, john))
// {
//   "user_id": 42,
//   "name": "John Doe",
//   "quote": "Coffee is just a socially acceptable form of rage.",
//   "pets": [ ... ],
//   "subscription_status": "free"
// }

// Deserialize from JSON (both dense and readable formats are accepted).
let assert Ok(reserialized_john) =
  skir_client.from_json_code(serializer, john_dense_json)
let assert True = reserialized_john == john

// Serialize to binary format (more compact than JSON; useful when
// performance matters, though the difference is rarely significant).
let john_bytes = skir_client.to_bytes(serializer, john)
let assert Ok(from_bytes) = skir_client.from_bytes(serializer, john_bytes)
let assert True = from_bytes == john
```

#### Primitive serializers

```gleam
io.println(skir_client.to_dense_json_code(skir_client.bool_serializer(), True))
// 1
io.println(skir_client.to_dense_json_code(skir_client.int32_serializer(), 3))
// 3
io.println(skir_client.to_dense_json_code(
  skir_client.int64_serializer(),
  9_223_372_036_854_775_807,
))
// "9223372036854775807"
io.println(skir_client.to_dense_json_code(
  skir_client.float32_serializer(),
  1.5,
))
// 1.5
io.println(skir_client.to_dense_json_code(
  skir_client.float64_serializer(),
  1.5,
))
// 1.5
io.println(skir_client.to_dense_json_code(
  skir_client.string_serializer(),
  "Foo",
))
// "Foo"
io.println(skir_client.to_dense_json_code(
  skir_client.timestamp_serializer(),
  timestamp.Timestamp(unix_millis: 1_743_682_787_000),
))
// 1743682787000
```

#### Composite serializers

```gleam
// Optional serializer:
io.println(skir_client.to_dense_json_code(
  skir_client.optional_serializer(skir_client.string_serializer()),
  option.Some("foo"),
))
// "foo"

io.println(skir_client.to_dense_json_code(
  skir_client.optional_serializer(skir_client.string_serializer()),
  option.None,
))
// null

// List serializer:
io.println(
  skir_client.to_dense_json_code(
    skir_client.list_serializer(skir_client.bool_serializer()),
    [True, False],
  ),
)
// [1,0]
```

### Constants

```gleam
// Constants declared with 'const' in the .skir file are available as
// top-level constants in the generated Gleam code.
io.println(skir_client.to_readable_json_code(
  user.user_serializer(),
  user.tarzan_const,
))
// {
//   "user_id": 123,
//   "name": "Tarzan",
//   "quote": "AAAAaAaAaAyAAAAaAaAaAyAAAAaAaAaA",
//   "pets": [
//     {
//       "name": "Cheeta",
//       "height_in_meters": 1.67,
//       "picture": "🐒"
//     }
//   ],
//   "subscription_status": {
//     "kind": "trial",
//     "value": {
//       "start_time": {
//         "unix_millis": 1743592409000,
//         "formatted": "2025-04-02T11:13:29Z"
//       }
//     }
//   }
// }
```

### SkirRPC services

#### Starting a server

Use `RpcServer` (from `skir_gleam_rpc`) to run a standalone HTTP/2 + HTTP/1.1 server with streaming support:

```gleam
import gleam/erlang/process
import gleam/list
import gleam/result
import skir_rpc/server
import skir_rpc/stream
import skirout/service

let opts =
  server.RpcServerOptions(..server.default_options(), base_path: "/myapi")

let srv =
  server.new_with_options(opts)
  |> server.add_method(service.get_user_method(), fn(req, _ctx) {
    Ok(service.get_user_response_new(user: find_user(req.user_id)))
  })
  |> server.add_request_streaming_method(
    service.batch_add_users_method(),
    fn(reader, _ctx) {
      use users <- result.try(stream.to_list(reader))
      let ids = list.map(users, fn(u) { u.user_id })
      Ok(service.batch_add_users_summary_new(
        added_count: list.length(ids),
        user_ids: ids,
      ))
    },
  )

let assert Ok(_running) = server.listen_on(srv, "127.0.0.1", 8787)
process.sleep_forever()
```

Full examples: [Standalone HTTP/2 (`RpcServer`)](https://github.com/gepheum/skir-gleam-example/blob/main/src/standalone_server.gleam), [Embedded Mist (`Service`)](https://github.com/gepheum/skir-gleam-example/blob/main/src/start_service.gleam).

#### Calling a service

```gleam
import gleam/io
import gleam/option.{Some}
import skir_rpc/client
import skir_rpc/stream
import skirout/service

let assert Ok(c) =
  client.new_with_options(
    "http://127.0.0.1:8787/myapi",
    client.default_options(),
  )

// Unary call
let assert Ok(res) =
  client.invoke_remote(
    c,
    service.get_user_method(),
    service.get_user_request_new(user_id: 42),
  )

// Response streaming
let assert Ok(watch) =
  client.invoke_response_stream(
    c,
    service.watch_users_method(),
    service.watch_users_request_new(include_existing: True),
  )
case stream.next_response(watch) {
  Ok(Some(event)) -> io.println(event.user.name)
  _ -> Nil
}
stream.cancel_server_stream(watch)
client.close(c)
```

Use `SimpleRpcClient` (from `skir_client/simple_rpc_client`) for zero-dependency HTTP/1.1 unary calls.

Full examples: [StreamingRpcClient](https://github.com/gepheum/skir-gleam-example/blob/main/src/streaming_client.gleam), [SimpleRpcClient](https://github.com/gepheum/skir-gleam-example/blob/main/src/simple_client.gleam).

### Reflection

Reflection allows you to inspect a Skir type at runtime.

```gleam
import gleam/dict
import gleam/list
import skir_client
import skir_client/type_descriptor

let td = skir_client.type_descriptor(user.user_serializer())

// Print the full type descriptor as JSON.
io.println(type_descriptor.type_descriptor_to_json(td))
// {
//   "type": { "kind": "record", "value": "user.skir:User" },
//   "records": [ ... ]
// }

// Pattern match on the records map to inspect the User struct's fields.
let assert Ok(type_descriptor.StructRecord(user_struct)) =
  dict.get(td.records, "user.skir:User")

let field_names = list.map(user_struct.fields, fn(f) { f.name })
io.println(string.join(field_names, ", "))
// user_id, name, quote, pets, subscription_status

io.println(int.to_string(list.length(user_struct.fields)))
// 5

// A TypeDescriptor can be serialized to JSON and parsed back.
let type_descriptor_json = type_descriptor.type_descriptor_to_json(td)
let assert Ok(reparsed_td) =
  type_descriptor.type_descriptor_from_json(type_descriptor_json)
let assert True = reparsed_td == td
```
