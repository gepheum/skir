# Skir Async HTTP RPC for MoonBit (`gepheum/skir-client-async`)

Async HTTP/1.1 RPC runtime (`Service` and `SimpleRpcClient`) for [**Skir**](https://skir.build) in MoonBit — an open-source schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (MoonBit, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, C++, Dart, and 10 more).

Built on `moonbitlang/async` and [`gepheum/skir-client`](https://mooncakes.io/docs/gepheum/skir-client), this package lets you serve embeddable HTTP/1.1 SkirRPC endpoints and make lightweight unary RPC calls from MoonBit without needing HTTP/2.

## Why Skir for MoonBit?

- **Immutable models & tagged unions**: Define structs, tagged unions, and RPC methods once in `.skir` files and generate idiomatic MoonBit code with `npx skir gen`—exhaustive `match` expressions, strict `::new(...)` constructors, and an implicit `Unknown` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Embeddable HTTP/1.1 `Service` & `SimpleRpcClient`**: Mount `Service` inside any `moonbitlang/async` HTTP server (with built-in `?list` schema reflection and interactive `?studio` RPC Studio UI), and call either HTTP/1.1 `Service` or HTTP/2 `RpcServer` backends with `SimpleRpcClient`.
- **Browser & `curl` friendly**: Call your MoonBit `Service` directly from web browsers over native `fetch()` (no Envoy or gRPC-Web proxy) or plain `curl`.
- **Share schemas across 20 languages**: Import shared `.skir` schemas directly from GitHub repositories without a paid schema registry, use keyed arrays (`[User|user_id]`, serialized identically to `[User]` on the wire), and share typed `const` values across languages.
- **Seamless upgrade to HTTP/2 streaming**: Need response, request, or bidirectional streaming, HTTP/2 multiplexing, TLS, compression, retries, or `dns:///` load balancing? Pair with [`gepheum/skir-rpc`](https://mooncakes.io/docs/gepheum/skir-rpc).

## Quick example

Define a schema and RPC method in `skir-src/service.skir`:

```skir
struct GetUserRequest {
  user_id: int32;
}

struct GetUserResponse {
  name: string;
}

method GetUser(GetUserRequest): GetUserResponse = 1001;
```

Configure `skir.yml` and run `npx skir gen`:

```yaml
generators:
  - mod: skir-moonbit-gen
    outDir: ./skirout
    config:
      moonModuleName: "my-org/my-project"
```

Call a remote unary RPC with `SimpleRpcClient`:

```moonbit
let client = @skir_async.SimpleRpcClient::new(
  "http://127.0.0.1:8787/myapi",
  default_headers=@client.Headers::of([("authorization", "Bearer my-token")]),
  default_timeout_ms=5000,
)

let res = client.invoke_remote(
  @skirout_service.get_user_method,
  @skirout_service.GetUserRequest::new(user_id=42),
)
println(res.name)
```

Or register handlers on an embeddable `Service`:

```moonbit
let service = @skir_async.Service::new([
  @skir_async.MethodEntry::rpc(@skirout_service.get_user_method, (req, _meta) => {
    @skirout_service.GetUserResponse::new(name="User #" + req.user_id.to_string())
  }),
])
```

## Installation

Add `gepheum/skir-client-async` and `gepheum/skir-client` to your MoonBit project:

```bash
moon add gepheum/skir-client-async
moon add gepheum/skir-client
```

Or add to `moon.mod`:

```moonbit
import {
  "moonbitlang/async@0.22.10",
  "gepheum/skir-client@0.1.11",
  "gepheum/skir-client-async@0.1.11",
}
```

Targets MoonBit's **native** backend (`moon check --target native`, `moon test --target native`).

## HTTP/2 & streaming RPCs

`gepheum/skir-client-async` provides HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone HTTP/2 server (`RpcServer`) and streaming client (`StreamingRpcClient`) with unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS, health checks, and built-in RPC Studio, see [`gepheum/skir-rpc`](https://mooncakes.io/docs/gepheum/skir-rpc).

## Learn more

- [Skir for MoonBit guide](https://skir.build/docs/moonbit)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full MoonBit example repository](https://github.com/gepheum/skir-moonbit-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
- [`gepheum/skir-client` on mooncakes.io](https://mooncakes.io/docs/gepheum/skir-client)
