# Swift

This guide explains how to use Skir in a Swift project. Targets Swift 5.9 and higher.

## Set up

In your `skir.yml` file, add the following snippet under `generators`:

```yaml
- mod: skir-swift-gen
  outDir: ./Sources/skirout
  config:
    # Generated symbols will have internal visibility
    public: false
```

Or if you want multiple targets in your Swift project:

```yaml
- mod: skir-swift-gen
  outDir: ./Sources/MyLib/skirout
  config:
    # Generated symbols will have public visibility
    public: true
```

The generated Swift code has a runtime dependency on the `skir-swift-client` package. Add it to your `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/gepheum/skir-swift-client", branch: "main"),
],
```

Then make sure the existing target that contains `outDir` links against `SkirClient`:

```swift
.target(
    name: "MyLib",
    dependencies: [
        .product(name: "SkirClient", package: "skir-swift-client"),
    ],
    path: "Sources/MyLib"
),
```

For more information, see this Swift project [example](https://github.com/gepheum/skir-swift-example).

## Generated code guide

The examples below are for the code generated from [this](https://github.com/gepheum/skir-swift-example/blob/main/skir-src/service.skir) .skir file.

### Referring to generated symbols

The Skir code generator places every generated symbol inside a caseless enum named after its .skir file. For example, all types from `path/to/module.skir` live in `Path_To_Module_skir`. This keeps symbols from different modules unambiguous even when their names collide.

When a name is unique across all modules, a short alias is provided in the generated `Skir` caseless enum:

```swift
let a: Service_skir.User = ...         // fully qualified
let b: Skir.User = ...                 // via the Skir convenience alias
```

### Structs

Skir generates a Swift struct for every struct in the .skir file. Structs are immutable values and every field is a `let`.

```swift
// Construct a value using the generated initializer. Every field must be
// specified.
let john = Service_skir.User(
  userId: 42,
  name: "John Doe",
  quote: "Coffee is just a socially acceptable form of rage.",
  pets: [
    Service_skir.User.Pet(name: "Dumbo", heightInMeters: 1.0, picture: "🐘")
  ],
  subscriptionStatus: .free
)

print(john.name)  // John Doe

print(john)
// {
//    "user_id": 42,
//    ...
// }

// 'defaultValue' gives you a value with every field set to its zero value
// (0, "", empty array, ...):
print(Service_skir.User.defaultValue.name)    // (empty string)
print(Service_skir.User.defaultValue.userId)  // 0

// 'partial' is an alternative constructor where omitted fields default to their
// zero values. Use it when you only care about a few fields, for example in
// unit tests.
let jane = Service_skir.User.partial(userId: 43, name: "Jane Doe")
print(jane.quote)        // (empty string - defaulted)
print(jane.pets.count)   // 0 - defaulted

// Structs can be compared with ==
print(Service_skir.User.defaultValue == Service_skir.User.partial())
// true
```

#### Creating modified copies

```swift
// Create a modified copy without mutating the original using 'copy'.
    // Only the fields wrapped in '.set(...)' change; the rest are kept as-is.
let renamedJohn = john.copy(name: .set("John \"Coffee\" Doe"))
print(renamedJohn.name)    // John "Coffee" Doe
print(renamedJohn.userId)  // 42 (kept from john)
print(john.name)           // John Doe (john is unchanged)
```

### Enums

Skir generates a Swift enum for every enum in the .skir file. The `.unknown` case is added automatically and is the default.

The definition of the `SubscriptionStatus` enum in the .skir file is:

```skir
enum SubscriptionStatus {
  free;
  trial: Trial;
  premium;
}
```

#### Making enum values

```swift
let statuses: [Service_skir.SubscriptionStatus] = [
  .unknownValue,  // default "unknown" value
  .free,
  .premium,
  .trial(.partial(startTime: Date())),  // wrapper variant carrying a value
]
```

#### Conditions on enums

```swift
func describe(_ status: Skir.SubscriptionStatus) -> String {
  switch status {
  case .free:
    return "Free user"
  case .premium:
    return "Premium user"
  case .trial(let t):
    return "On trial since \(t.startTime)"
  case .unknown:
    return "Unknown subscription status"
  }
}

print(describe(john.subscriptionStatus))  // Free user
```

### Serialization

`User.serializer` returns a `Serializer<User>` which can serialize and deserialize instances of `User`.

```swift
let serializer = Skir.User.serializer

// Serialize to dense JSON (field-index-based; safe for storage and transport).
// Field names are NOT used, so renaming a field stays backward compatible.
let denseJson = serializer.toJson(john)
print(denseJson)
// [42,"John Doe",...]

// Serialize to readable (name-based, indented) JSON.
// Good for debugging; do NOT use for persistent storage.
let readableJson = serializer.toJson(john, readable: true)
// {
//   "user_id": 42,
//   "name": "John Doe",
//   ...
// }

// Deserialize from JSON (both dense and readable formats are accepted):
let johnFromJson = try! serializer.fromJson(denseJson)
assert(johnFromJson == john)

// Serialize to compact binary format.
let bytes = serializer.toBytes(john)
let johnFromBytes = try! serializer.fromBytes(bytes)
assert(johnFromBytes == john)
```

#### Primitive serializers

```swift
print(Serializers.bool.toJson(true))
// 1

print(Serializers.int32.toJson(3))
// 3

print(Serializers.int64.toJson(9_223_372_036_854_775_807))
// "9223372036854775807"
// int64 values are encoded as strings in JSON so that JavaScript parsers
// (which use 64-bit floats) cannot silently lose precision.

print(Serializers.float32.toJson(1.5))
// 1.5

print(Serializers.float64.toJson(1.5))
// 1.5

print(Serializers.string.toJson("Foo"))
// "Foo"

print(
  Serializers.timestamp.toJson(
    Date(timeIntervalSince1970: 1_703_984_028),
    readable: true))
// {
//   "unix_millis": 1703984028000,
//   "formatted": "2023-12-31T00:53:48.000Z"
// }

print(Serializers.bytes.toJson(Data([0xDE, 0xAD, 0xBE, 0xEF])))
// "3q2+7w=="
```

#### Composite serializers

```swift
// Optional serializer:
print(Serializers.optional(Serializers.string).toJson("foo"))
// "foo"

print(Serializers.optional(Serializers.string).toJson(nil as String?))
// null

// Array serializer:
print(Serializers.array(Serializers.bool).toJson([true, false]))
// [1,0]
```

### Constants

```swift
// Skir generates a typed constant for every 'const' in the .skir file.
    // Access it via the module namespace or the 'Skir' alias:
let tarzan = Service_skir.tarzan  // same as Skir.tarzan
print(tarzan.name)   // Tarzan
print(tarzan.quote)  // AAAAaAaAaAyAAAAaAaAaAyAAAAaAaAaA
```

### Keyed lists

```swift
// In the .skir file:
//   struct UserRegistry {
//     users: [User|user_id];
//   }
// The '|user_id' suffix tells Skir to index the array by user_id, enabling
// O(1) lookup.
let registry = Service_skir.UserRegistry(users: [john, jane])

// findByKey returns the first element whose user_id matches.
// The index is built lazily on the first call and cached for subsequent calls.
print(registry.users.findByKey(43) != nil)   // true
print(registry.users.findByKey(43)! == jane) // true

// If no element has the given key, nil is returned.
print(registry.users.findByKey(999) == nil)  // true

// findByKeyOrDefault returns the zero-value element instead of nil.
let notFoundOrDefault = registry.users.findByKeyOrDefault(999)
print(notFoundOrDefault.pets.count)  // 0
```

### SkirRPC services

#### Starting a server

Use `RpcServer` (from `skir-swift-rpc`) to run a standalone HTTP/2 + HTTP/1.1 server with streaming support:

```swift
import MyLib
import SkirRpc

let server = RpcServer<Void>(basePath: "/myapi")

server.addMethod(Skir.GetUser) { req, _ in
  Skir.GetUserResponse(user: await store.get(req.userId))
}

server.addMethod(
  Skir.SupportChat,
  handler: usingStreamWriter { requests, writer, _ in
    for try await msg in requests {
      writer.write(Skir.ChatMessage(sender: "bot", text: "Echo: \(msg.text)"))
    }
  }
)

_ = try await server.listen(port: 8787, host: "127.0.0.1")
```

Full examples: [Standalone HTTP/2 (`RpcServer`)](https://github.com/gepheum/skir-swift-example/blob/main/Sources/StandaloneServer/main.swift), [Embedded Vapor (`Service`)](https://github.com/gepheum/skir-swift-example/blob/main/Sources/StartService/main.swift).

#### Calling a service

```swift
import MyLib
import SkirRpc

let client = try StreamingRpcClient(target: "http://127.0.0.1:8787/myapi")

// Unary call
let res = try await client.invokeRemote(
  Skir.GetUser,
  request: Skir.GetUserRequest(userId: 42)
)
print(res.user?.name ?? "not found")

// Response streaming
let stream = client.invokeRemote(
  Skir.WatchUsers,
  request: Skir.WatchUsersRequest(includeExisting: true)
)
for try await event in stream {
  print(event.user.name)
  break
}
```

Use `SimpleRpcClient` (from `skir-swift-client`) for zero-dependency HTTP/1.1 unary calls.

Full examples: [StreamingRpcClient](https://github.com/gepheum/skir-swift-example/blob/main/Sources/StreamingClient/main.swift), [SimpleRpcClient](https://github.com/gepheum/skir-swift-example/blob/main/Sources/SimpleClient/main.swift).

### Reflection

```swift
// Reflection allows you to inspect a Skir type at runtime.
// Each generated type exposes its schema as a TypeDescriptor via its serializer.
let typeDescriptor = Skir.User.serializer.typeDescriptor

// A TypeDescriptor can be serialized to JSON and deserialized back:
let descriptorFromJson = try! Reflection.TypeDescriptor.parseFromJson(typeDescriptor.asJson())

// Pattern match to distinguish struct, enum, primitive descriptors:
if case .structRecord(let sd) = descriptorFromJson {
  print(sd)  // StructDescriptor(...:User)
}
```
