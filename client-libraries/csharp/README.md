# Skir for C#, F# & .NET (`skir_client`)

.NET runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (C#, F#, TypeScript, Python, Go, Rust, Java, Kotlin, Scala, Swift, Dart, C++, and 8 more).

One shared NuGet package (`skir_client`) powers generated code from both `skir-csharp-gen` and `skir-fsharp-gen`. Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable C# `readonly record struct`s or F# records and discriminated unions, serializers, and type-safe RPC bindings for your .NET apps and services.

## Why Skir for C#, F# & .NET?

- **Deeply immutable models with strict construction**: In C#, generated structs are `readonly record struct`s with `required` `init`-only properties so adding a field catches every call site at compile time (with `with` expressions and `User.Default` for partial updates). In F#, generated structs are immutable records with structural equality, `Create(...)`, and native `{ record with ... }` updates.
- **Tagged unions with exhaustive pattern matching**: Skir `enum`s compile to sealed classes with `Kind` switch expressions in C# and native Discriminated Unions in F#—so you can mix stateless variants and data-carrying variants with an implicit `Unknown` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across .NET and your whole stack**: Keep your C# and F# services in lockstep with TypeScript, Python, Go, Rust, Java, Kotlin, Swift, or Dart clients and servers, and import shared schemas directly from GitHub repositories without a paid schema registry.
- **Built-in HTTP RPCs**: Includes `SimpleRpcClient` (`HttpClient`) and embeddable `Service` (works with ASP.NET Core or any HTTP server) with zero third-party dependencies. Need HTTP/2 and full streaming? Pair with [`skir_rpc`](https://www.nuget.org/packages/skir_rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) lookups (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

## Quick example

Define a schema in `skir-src/user.skir`:

```skir
struct User {
  user_id: int32;
  name: string;
  status: SubscriptionStatus;
}

enum SubscriptionStatus {
  free;
  trial: timestamp;
  premium;
}
```

Configure `skir.yml` (use `skir-csharp-gen` for C# or `skir-fsharp-gen` for F#) and run `npx skir gen` (or `npx skir gen -w` for watch mode):

```yaml
generators:
  - mod: skir-csharp-gen
    outDir: ./skirout
    config: {}
```

Use the generated C# code (see the [F# guide](https://skir.build/docs/fsharp) for idiomatic F# examples):

```csharp
using Skirout_User;

var user = new User
{
    UserId = 42,
    Name = "Alice",
    Status = SubscriptionStatus.WrapTrial(DateTimeOffset.Parse("2026-01-01T00:00:00Z")),
};

// Pattern matching on tagged unions
string label = user.Status.Kind switch
{
    SubscriptionStatus.KindType.Free => "Free",
    SubscriptionStatus.KindType.Premium => "Premium",
    SubscriptionStatus.KindType.TrialWrapper => $"Trial since {user.Status.AsTrial():O}",
    _ => "Unknown",
};

// Serialize to rename-safe dense JSON or compact binary
string json = User.Serializer.ToJson(user);
byte[] bytes = User.Serializer.ToBytes(user);
User restored = User.Serializer.FromBytes(bytes);

System.Diagnostics.Debug.Assert(restored == user);
Console.WriteLine($"{label}: {json}");
```

## Installation

```bash
dotnet add package skir_client
```

Or add to your `.csproj` / `.fsproj`:

```xml
<ItemGroup>
  <PackageReference Include="skir_client" Version="0.1.13" />
</ItemGroup>
```

Requires **.NET 10+**.

## HTTP/2 & streaming RPCs

`skir_client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone HTTP/2 server and streaming client (unary, response, request, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`skir_rpc`](https://www.nuget.org/packages/skir_rpc).

## Learn more

- [Skir for C# guide](https://skir.build/docs/csharp)
- [Skir for F# guide](https://skir.build/docs/fsharp)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- Example repositories: [C#](https://github.com/gepheum/skir-csharp-example) · [F#](https://github.com/gepheum/skir-fsharp-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
