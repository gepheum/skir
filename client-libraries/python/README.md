[![PyPI](https://img.shields.io/pypi/v/skir-client)](https://pypi.org/project/skir-client/)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# Skir for Python (`skir-client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Python, TypeScript, Go, Rust, Java, Kotlin, Dart, Swift, C++, and 11 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable, fully type-annotated Python classes, serializers, and type-safe RPC bindings—with zero third-party runtime dependencies.

## Why Skir for Python?

- **Deeply immutable models with strict constructors**: `User(user_id=..., name=..., status=...)` requires every field so adding a field catches every call site with mypy or pyright (with `User.partial(...)`, `.replace(...)`, and `User.Mutable` builders when you want partial or mutable construction).
- **Tagged unions with type narrowing**: Skir `enum`s compile to discriminated unions (`status.union.kind` / `status.union.value`) mixing stateless variants and data-carrying variants—with an implicit `"UNKNOWN"` variant for forward compatibility.
- **Dense JSON, readable JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs—see [`skir-sqlalchemy`](https://pypi.org/project/skir-sqlalchemy/)), readable JSON for debugging, or compact binary—with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across Python and other languages without a paid registry**: Keep your Python services in lockstep with TypeScript, Go, Rust, Java, Kotlin, Dart, or C++ services, and import shared schemas directly from GitHub repositories.
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) indexed lookups (`users.find(id)`) serialized identically to `[User]` on the wire, and share typed `const` values across languages.
- **Built-in HTTP RPCs**: Includes `SimpleRpcClient` (zero-dependency stdlib HTTP/1.1, sync & `asyncio`) and embeddable `Service` / `ServiceAsync` (works with Flask, FastAPI, Litestar, or any ASGI/WSGI framework). Need HTTP/2 and full streaming? Pair with [`skir-rpc`](https://pypi.org/project/skir-rpc/).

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

Configure `skir.yml` and run `npx skir gen` (or `npx skir gen -w` for watch mode):

```yaml
generators:
  - mod: skir-python-gen
    outDir: ./src/skirout
    config: {}
```

Use the generated Python code:

```python
import skir
from skirout.user_skir import SubscriptionStatus, User

user = User(
    user_id=42,
    name="Alice",
    status=SubscriptionStatus.wrap_trial(
        skir.Timestamp.from_unix_millis(1767225600000)
    ),
)


# Type-narrowed branching on tagged unions
def describe_status(status: SubscriptionStatus) -> str:
    if status.union.kind == "UNKNOWN":
        return "Unknown"
    elif status.union.kind == "FREE":
        return "Free"
    elif status.union.kind == "PREMIUM":
        return "Premium"
    elif status.union.kind == "trial":
        return f"Trial since {status.union.value}"
    raise AssertionError("Unreachable")


# Serialize to rename-safe dense JSON, readable JSON, or compact binary
dense_json = User.serializer.to_json_code(user)
readable_json = User.serializer.to_json_code(user, readable=True)
raw_bytes = User.serializer.to_bytes(user)
restored = User.serializer.from_bytes(raw_bytes)

assert restored == user
```

## Installation

```bash
pip install skir-client
```

Requires **Python >= 3.10**.

## HTTP/2 & streaming RPCs

`skir-client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient`, `Service`, and `ServiceAsync`). For a standalone `asyncio` HTTP/2 server and multiplexed streaming client (unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio), see [`skir-rpc`](https://pypi.org/project/skir-rpc/).

For storing Skir-typed values in SQLAlchemy `JSON` columns using rename-safe dense JSON, see [`skir-sqlalchemy`](https://pypi.org/project/skir-sqlalchemy/).

## Learn more

- [Skir for Python guide](https://skir.build/docs/python)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Python example repository](https://github.com/gepheum/skir-python-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
