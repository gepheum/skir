[![PyPI](https://img.shields.io/pypi/v/skir-sqlalchemy)](https://pypi.org/project/skir-sqlalchemy/)
[![build](https://github.com/gepheum/skir/actions/workflows/ci.yml/badge.svg)](https://github.com/gepheum/skir/actions)

# Skir for SQLAlchemy (`skir-sqlalchemy`)

Lightweight SQLAlchemy 2.0 `TypeDecorator` for storing [**Skir**](https://skir.build)-typed values in SQLAlchemy `JSON` columns using Skir's compact, rename-safe dense JSON format.

[**Skir**](https://skir.build) is a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (Python, TypeScript, Go, Rust, Java, Kotlin, Dart, Swift, C++, and 11 more). Write your data models once in `.skir` files, run `npx skir gen` to generate deeply immutable Python classes and serializers, and persist them directly in SQLAlchemy JSON columns without writing custom serialization boilerplate.

## Why Skir + SQLAlchemy?

- **Rename-safe schema evolution in JSON columns**: Skir's dense JSON encodes struct fields by position rather than key name, so renaming a field in `.skir` never breaks existing database rows—and `npx skir snapshot` catches breaking schema changes before you deploy.
- **Compact JSON storage**: No repeated field name keys stored in every row, while remaining valid JSON supported by PostgreSQL, MySQL, and SQLite.
- **Deeply immutable models & tagged unions**: Store strictly typed Python structs and tagged unions (with an implicit `"UNKNOWN"` variant for forward compatibility) directly in `Mapped[T | None]` columns with full mypy and pyright type checking.
- **Forward-compatible round-tripping**: Pass `keep_unrecognized_values=True` to preserve fields or enum variants written by newer service versions when reading and writing back rows.
- **Share schemas across your entire stack**: Use the exact same `.skir` types in your Python database layer, HTTP/2 RPCs ([`skir-rpc`](https://pypi.org/project/skir-rpc/)), and TypeScript, Go, Rust, or Dart clients—importing shared schemas directly from GitHub without a paid registry.
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for O(1) indexed lookups (serialized identically to `[User]` on the wire) and share typed `const` values across languages.

## Quick example

Define a schema in `skir-src/user.skir`:

```skir
struct UserPreferences {
  theme: string;
  status: SubscriptionStatus;
}

enum SubscriptionStatus {
  free;
  trial: timestamp;
  premium;
}
```

Configure `skir.yml` and run `npx skir gen`:

```yaml
generators:
  - mod: skir-python-gen
    outDir: ./src/skirout
    config: {}
```

Map a SQLAlchemy column with `DenseJson`:

```python
from sqlalchemy.orm import DeclarativeBase, Mapped, mapped_column
from skir_alchemy import DenseJson
from skirout.user_skir import UserPreferences


class Base(DeclarativeBase):
    pass


class UserRow(Base):
    __tablename__ = "users"

    id: Mapped[int] = mapped_column(primary_key=True)
    preferences: Mapped[UserPreferences | None] = mapped_column(
        DenseJson(UserPreferences.serializer, keep_unrecognized_values=True)
    )
```

### `DenseJson` parameters

- `serializer`: A `skir.Serializer[T]` (such as `MyStruct.serializer` or a composite `skir.array_serializer(...)`).
- `keep_unrecognized_values` *(default `False`)*: Forwarded to `serializer.from_json(...)` so fields or variants from newer schema versions are preserved on round-trip.

## Installation

```bash
pip install skir-sqlalchemy
```

Requires **Python >= 3.10** and **SQLAlchemy >= 2.0** (installs `skir-client` automatically).

## Learn more

- [Skir for Python guide](https://skir.build/docs/python)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full Python example repository](https://github.com/gepheum/skir-python-example)
- [`skir-client` on PyPI](https://pypi.org/project/skir-client/)
- [`skir-rpc` on PyPI](https://pypi.org/project/skir-rpc/)
- [Skir on GitHub](https://github.com/gepheum/skir)
