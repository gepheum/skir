# Roc

This guide explains how to use Skir in a Roc project (targeting Roc 0.1.0).

## Set up

In your `skir.yml` file, add the following snippet under `generators`:

```yaml
- mod: skir-roc-gen
  outDir: ./skirout
  config: {}
```

The generated Roc code has a runtime dependency on the `skir` package from `gepheum/skir-roc-client`. Add it to your Roc `app` or `package` header:

```roc
app [main!] {
	pf: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/v0.1.0/8Msy4vFNFs37xzgyWhJPTe7eQsx6jcTYAnmA1FQXHmTb.tar.zst",
}
```

For more information, see this Roc project [example](https://github.com/gepheum/skir-roc-example).

## Generated code guide

The examples below are for the code generated from [this](https://github.com/gepheum/skir-roc-example/blob/main/skir-src/user.skir) `.skir` file.

### Referring to generated symbols

Each `.skir` file `path/to/my_module.skir` generates `skirout/path/to/MyModuleSkir.roc` exposing module `MyModuleSkir`:

```roc
import ./skirout/UserSkir
import skir.Skir

# Now you can use:
#   UserSkir.User
#   UserSkir.User_Pet
#   UserSkir.SubscriptionStatus
#   UserSkir.SubscriptionStatus_Kind
#   UserSkir.SubscriptionStatus_Trial
#   UserSkir.UserRegistry
#   UserSkir.tarzan
```

Nested records use `_` in their Roc type name (for example, `User.Pet` becomes `UserSkir.User_Pet`, and `SubscriptionStatus.Trial` becomes `UserSkir.SubscriptionStatus_Trial`).

### Structs

For every struct `S` in the `.skir` file, Skir generates a deeply immutable nominal record `S` inside `<Module>Skir`.

```roc
# By default, calling `User.new({ ... })` requires ALL fields of the struct to
# be specified at compile time.

john = UserSkir.User.new({
	user_id: 42,
	name: "John Doe",
	quote: "Coffee is just a socially acceptable form of rage.",
	pets: [
		UserSkir.User_Pet.new({
			name: "Dumbo",
			height_in_meters: 1.0,
			picture: "🐘",
		}),
	],
	subscription_status: Free,
	# foo: "bar",
	# ^ Does not compile: 'foo' is not a field of User
})

expect john.name == "John Doe"

# With `User.partial({ ... })`, you don't need to specify all the fields of the
# struct. Omitted fields are initialized to their default values.
jane = UserSkir.User.partial({
	user_id: 43,
	name: "Jane Doe",
})

expect jane.quote == ""
expect List.is_empty(jane.pets)

# `User.default` holds the default instance of User.
expect UserSkir.User.default == UserSkir.User.partial({})
```

#### Creating modified copies

Because Roc records are immutable, use Roc's native record update syntax `{ ..jane, ... }` to create a modified copy while keeping unspecified fields unchanged:

```roc
evil_jane : UserSkir.User
evil_jane = {
	..jane,
	name: "Evil Jane",
	quote: "I am Evil Jane.",
}

expect evil_jane.user_id == 43
expect evil_jane.name == "Evil Jane"
expect evil_jane.quote == "I am Evil Jane."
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

Skir generates a transparent nominal tag union `SubscriptionStatus` (`[Unknown(SkirInternal.Unrecognized), Free, Trial(SubscriptionStatus_Trial), Premium]`) along with `SubscriptionStatus_Kind`.

#### Constructing enum values

```roc
john_status : UserSkir.SubscriptionStatus
john_status = Free

jane_status : UserSkir.SubscriptionStatus
jane_status = Premium

joly_status = UserSkir.SubscriptionStatus.unknown

# Pass the wrapped payload directly to the variant tag `Trial(...)`.
trial_start = Skir.Timestamp.from_unix_seconds(1744974198.0)
roni_status = UserSkir.SubscriptionStatus.Trial(
	UserSkir.SubscriptionStatus_Trial.new({
		start_time: trial_start,
	}),
)

# Because `SubscriptionStatus_Trial` is a nominal record, you can also pass a
# record literal directly to `Trial({ ... })`.
expect
	roni_status
	== UserSkir.SubscriptionStatus.Trial({
		start_time: trial_start,
	})
```

#### Conditions on enums

Pattern matching on a generated enum with Roc's `match` expression is **exhaustiveness-checked at compile time** by the Roc compiler—if a new variant is added to the `.skir` schema, unhandled `match` expressions fail to compile:

```roc
expect john_status.kind() == Free
expect roni_status.kind() == Trial

get_subscription_info_text : UserSkir.SubscriptionStatus -> Str
get_subscription_info_text = |status|
	match status {
		Unknown(_) => "Unknown subscription status"
		Free => "Free user"
		Premium => "Premium user"
		Trial(t) => "On trial since ${t.start_time.to_iso8601()}"
	}
```

### Serialization

Every generated struct and enum provides a `serializer : () -> Skir.Serializer(T)` function:

```roc
serializer = UserSkir.User.serializer()

# Serialize `john` to dense JSON (compact, rename-safe array format).
john_dense_json = serializer.to_dense_json(john)

# Serialize `john` to readable JSON (indented, for debugging).
john_readable_json = serializer.to_readable_json(john)
Stdout.line!(john_readable_json)?

# Deserialize from dense or readable JSON.
expect serializer.from_json(john_dense_json) == Ok(john)
expect serializer.from_json(john_readable_json) == Ok(john)

# Serialize to and deserialize from compact binary format (`List(U8)`).
john_bytes = serializer.to_bytes(john)
expect serializer.from_bytes(john_bytes) == Ok(john)
```

To preserve unrecognized fields and enum variants across schema versions when re-serializing values, use `serializer.from_json_keep_unrecognized(code)` and `serializer.from_bytes_keep_unrecognized(bytes)`.

#### Primitive and composite serializers

```roc
expect Skir.bool_serializer().to_dense_json(True) == "1"
expect Skir.int32_serializer().to_dense_json(3) == "3"
expect Skir.int64_serializer().to_dense_json(9223372036854775807) == "\"9223372036854775807\""
expect Skir.hash64_serializer().to_dense_json(18446744073709551615) == "\"18446744073709551615\""
expect
	Skir.timestamp_serializer().to_dense_json(
		Skir.Timestamp.from_unix_seconds(1743682787.0),
	)
	== "1743682787000"
expect Skir.string_serializer().to_dense_json("Foo") == "\"Foo\""
expect Skir.bytes_serializer().to_dense_json([1, 2, 3]) == "\"AQID\""

opt_str = Skir.optional_serializer(Skir.string_serializer())
expect opt_str.to_dense_json(Some("foo")) == "\"foo\""
expect opt_str.to_dense_json(None) == "null"

expect Skir.array_serializer(Skir.bool_serializer()).to_dense_json([True, False]) == "[1,0]"
```

### Constants

Constants declared with `const` in a `.skir` file are generated as module-level values in `<Module>Skir`:

```roc
tarzan = UserSkir.tarzan
expect tarzan.name == "Tarzan"
Stdout.line!(Str.inspect(tarzan))?
```

### SkirRPC services

#### Starting a server

Use `SkirRpc.RpcServer` (from `skir-roc-rpc`) to serve unary and streaming RPCs:

```roc
import ./skirout/ServiceSkir
import skir.Skir
import skir_rpc.SkirRpc

rpc_server =
	SkirRpc.RpcServer.with_options({ base_path: "/myapi", enable_cors: True })
		.add_unary_method(
			ServiceSkir.get_user,
			|req, _ctx|
				Ok((
					ServiceSkir.GetUserResponse.new({ user: find_user(req.user_id) }),
					Skir.Headers.empty,
				)),
		)
		.add_bidi_streaming_method(
			ServiceSkir.support_chat,
			|msgs, _ctx| {
				replies = List.map(msgs, |m|
					ServiceSkir.ChatMessage.new({ sender: "bot", text: "Echo: ${m.text}" }),
				)
				Ok((replies, Skir.Headers.empty))
			},
		)

# Inside `respond!` of `roc-lang/basic-webserver`:
http_resp = rpc_server.handle_http_request(http_req, {})
```

Full examples: [Standalone HTTP/2 (`RpcServer`)](https://github.com/gepheum/skir-roc-example/blob/main/standalone_server.roc), [Embedded basic-webserver (`Service`)](https://github.com/gepheum/skir-roc-example/blob/main/start_service.roc).

#### Calling a service

```roc
import ./skirout/ServiceSkir
import pf.Http
import pf.Stdout
import skir_rpc.SkirRpc

client = SkirRpc.StreamingRpcClient.with_options("http://127.0.0.1:8787/myapi", {}) ? InvalidServiceUrl
send! = |req| match Http.send!(req, {}) {
	Ok(resp) => Ok(resp)
	Err(err) => Err(Str.inspect(err))
}

# Unary call
got = client.invoke_unary!(
	send!,
	ServiceSkir.get_user,
	ServiceSkir.GetUserRequest.new({ user_id: 42 }),
	{},
)?

# Response streaming
watch = client.invoke_response_streaming!(
	send!,
	ServiceSkir.watch_users,
	ServiceSkir.WatchUsersRequest.new({ include_existing: True }),
	{},
)?
Stdout.line!("Received ${U64.to_str(List.len(watch.value))} events")?
```

Use `Skir.SimpleRpcClient` (from `skir-roc-client`) for lightweight HTTP/1.1 unary calls.

Full examples: [StreamingRpcClient](https://github.com/gepheum/skir-roc-example/blob/main/streaming_client.roc), [SimpleRpcClient](https://github.com/gepheum/skir-roc-example/blob/main/call_service.roc).

### Reflection

Reflection allows you to inspect a Skir type at runtime and serialize or parse its `TypeDescriptor` JSON:

```roc
user_td = UserSkir.User.serializer().type_descriptor()
td_json = user_td.as_json_code()
Stdout.line!(td_json)?

expect Skir.TypeDescriptor.parse_from_json_code(td_json) == Ok(user_td)
```
