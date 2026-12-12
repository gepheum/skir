# Skir for PHP (`gepheum/skir-client`)

Runtime library for [**Skir**](https://skir.build) — a schema language and RPC protocol built as an alternative to Protocol Buffers and gRPC across **20 languages** (PHP, TypeScript, Python, Go, Rust, Java, Kotlin, Swift, Dart, C++, and 10 more).

Write your data models and RPC methods once in `.skir` files, then run `npx skir gen` to generate idiomatic, deeply immutable PHP 8.4+ classes (`declare(strict_types=1);`, PHPStan level 8 clean), serializers, and type-safe RPC bindings.

## Why Skir for PHP?

- **Deeply immutable models with strict constructors**: Generated structs are `final` classes with `public readonly` properties that require every field at construction time, so adding a field catches every call site statically in PHPStan and at runtime (with `::partial(...)` and `->replace(...)` when you only want to specify or update a subset of fields).
- **Tagged unions with exhaustive `match`**: Skir `enum`s generate a native PHP backed enum (`*_Kind`) so you can mix stateless variants and data-carrying variants in a single exhaustive `match ($status->kind)` expression — with an implicit `Unknown` variant for forward compatibility.
- **JSON & compact binary serialization**: Serialize to rename-safe dense JSON (works in databases and logs), readable JSON for debugging, or compact binary — with built-in breaking-change checks (`npx skir snapshot`).
- **Share schemas across languages without a paid registry**: Keep your PHP backend in lockstep with TypeScript, Python, Go, Rust, Java, Kotlin, Swift, or Dart services, and import shared `.skir` schemas directly from GitHub repositories.
- **Built-in HTTP RPCs**: Includes `SimpleRpcClient` and embeddable `Service` (works with any PHP HTTP framework or PSR-7/FPM handler) with zero extra transport dependencies. Need HTTP/2 and full streaming? Pair with [`gepheum/skir-rpc`](https://packagist.org/packages/gepheum/skir-rpc).
- **Keyed arrays & cross-language constants**: Declare `[User|user_id]` for lazy O(1) lookups via `searchUsers($id)` (serialized identically to `[User]` on the wire), and share typed `const` values across languages.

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
  - mod: skir-php-gen
    outDir: ./skirout
    config: {}
```

Use the generated PHP code:

```php
<?php

declare(strict_types=1);

require_once __DIR__ . '/vendor/autoload.php';

use SkirClient\Timestamp;
use Skirout\User\SubscriptionStatus;
use Skirout\User\SubscriptionStatus_Kind;
use Skirout\User\User;

$user = new User(
    userId: 42,
    name: 'Alice',
    status: SubscriptionStatus::caseTrial(Timestamp::fromUnixSeconds(1_767_225_600)),
);

// Exhaustive match on tagged unions (statically checked by PHPStan)
$label = match ($user->status->kind) {
    SubscriptionStatus_Kind::Unknown => 'Unknown',
    SubscriptionStatus_Kind::Free => 'Free',
    SubscriptionStatus_Kind::Premium => 'Premium',
    SubscriptionStatus_Kind::Trial => 'Trial since ' . $user->status->asTrial(),
};

// Serialize to rename-safe dense JSON or compact binary
$serializer = User::serializer();
$json = $serializer->toJsonCode($user);
$bytes = $serializer->toBytes($user);
$restored = $serializer->fromBytes($bytes);

assert($restored == $user);
```

## Installation

```bash
composer require gepheum/skir-client
```

Or add to `composer.json` (along with the generated autoloader):

```json
{
  "require": {
    "php": ">=8.4",
    "gepheum/skir-client": "^0.1.7"
  },
  "autoload": {
    "files": ["skirout/autoload.php"]
  }
}
```

Requires **PHP >= 8.4** and `ext-json`.

## HTTP/2 & streaming RPCs

`gepheum/skir-client` includes HTTP/1.1 unary RPC support (`SimpleRpcClient` and `Service`). For a standalone pure-PHP HTTP/2 server and streaming client (unary, server, client, and bidirectional streaming, deadlines, compression, retries, TLS/mTLS, health checks, and built-in RPC Studio — with zero C extensions), see [`gepheum/skir-rpc`](https://packagist.org/packages/gepheum/skir-rpc).

## Learn more

- [Skir for PHP guide](https://skir.build/docs/php)
- [Skir vs Protobuf/gRPC](https://skir.build/docs/protobuf)
- [SkirRPC documentation](https://skir.build/docs/skirrpc)
- [Full PHP example repository](https://github.com/gepheum/skir-php-example)
- [Skir on GitHub](https://github.com/gepheum/skir)
