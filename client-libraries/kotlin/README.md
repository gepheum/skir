[![Maven Central](https://img.shields.io/maven-central/v/build.skir/skir-client)](https://central.sonatype.com/artifact/build.skir/skir-client)
[![build](https://github.com/gepheum/skir/actions/workflows/ci-kotlin.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# Skir for Kotlin, Java & Scala (`build.skir:skir-client`)

JVM runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Kotlin, Java, Scala, TypeScript, Python, Go, Rust, C#, F#, Swift, Dart, C++, and 8 more).

One shared artifact (`build.skir:skir-client`) powers generated code from `skir-kotlin-gen`, `skir-java-gen`, and `skir-scala-gen`. Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable classes, serializers, and type-safe RPC bindings for your Kotlin, Java, or Scala project.

## Why Skir for Kotlin, Java & Scala?

- **Deeply immutable models with strict constructors**: Generated structs require every field at construction time so adding a field catches every call site at compile time—with `.partial()` / `.copy()` and `.toMutable()` builders in Kotlin & Scala, and type-safe builders / `.toBuilder()` in Java.
- **Tagged unions with exhaustive pattern matching**: Skir `enum`s compile to sealed hierarchies so you can mix stateless variants and data-carrying variants in a single `when` / `switch` / `match` expression—with an implicit `Unknown` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across the JVM and your whole stack**: Keep your Kotlin, Java, and Scala services in lockstep with TypeScript, Python, Go, Rust, Swift, Dart, or C# clients and servers, and import shared schemas directly from GitHub repositories without a paid schema registry.
- **Built-in HTTP RPCs**: Includes `SimpleRpcClient` (JDK `HttpClient`) and embeddable `Service` (works with Spring Boot, Ktor, Jetty, Undertow, or any HTTP server) with zero extra transport dependencies. Need HTTP/2 and full streaming? Pair with [`build.skir:skir-rpc`](https://central.sonatype.com/artifact/build.skir/skir-rpc).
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

Configure `skir.yml` (use `skir-kotlin-gen`, `skir-java-gen`, or `skir-scala-gen`) and run `npx skir gen` (or `npx skir gen -w` for watch mode):

```yaml
generators:
  - mod: skir-kotlin-gen
    outDir: ./src/main/kotlin/skirout
    config: {}
```

Use the generated Kotlin code (see the [Java guide](https://skir.build/docs/java) and [Scala guide](https://skir.build/docs/scala) for idiomatic Java and Scala examples):

```kotlin
import java.time.Instant
import skirout.user.SubscriptionStatus
import skirout.user.User

fun main() {
    val user = User(
        userId = 42,
        name = "Alice",
        status = SubscriptionStatus.TrialWrapper(Instant.parse("2026-01-01T00:00:00Z")),
    )

    // Exhaustive pattern matching on tagged unions
    val label = when (val status = user.status) {
        is SubscriptionStatus.Unknown -> "Unknown"
        SubscriptionStatus.FREE -> "Free"
        SubscriptionStatus.PREMIUM -> "Premium"
        is SubscriptionStatus.TrialWrapper -> "Trial since ${status.value}"
    }

    // Serialize to rename-safe dense JSON or compact binary
    val json = User.serializer.toJsonCode(user)
    val bytes = User.serializer.toBytes(user)
    val restored = User.serializer.fromBytes(bytes)

    check(restored == user)
    println("$label: $json")
}
```

## Installation

Requires **JVM 17+**.

### Gradle (Kotlin DSL)

```kotlin
dependencies {
    implementation("build.skir:skir-client:1.1.9")
}
```

### Gradle (Groovy DSL)

```groovy
dependencies {
    implementation 'build.skir:skir-client:1.1.9'
}
```

### Maven

```xml
<dependency>
    <groupId>build.skir</groupId>
    <artifactId>skir-client</artifactId>
    <version>1.1.9</version>
</dependency>
```

### sbt (Scala)

```scala
libraryDependencies += "build.skir" % "skir-client" % "1.1.9"
```

## HTTP/2 & streaming RPCs

`build.skir:skir-client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone HTTP/2 server and multiplexed streaming client (unary, response, request, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`build.skir:skir-rpc`](https://central.sonatype.com/artifact/build.skir/skir-rpc).

## Learn more

- [Skir for Kotlin guide](https://skir.build/docs/kotlin)
- [Skir for Java guide](https://skir.build/docs/java)
- [Skir for Scala guide](https://skir.build/docs/scala)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- Example repositories: [Kotlin](https://github.com/gepheum/skir-kotlin-example) · [Java](https://github.com/gepheum/skir-java-example) · [Scala](https://github.com/gepheum/skir-scala-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
