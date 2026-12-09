# skir-roc-client

`skir-roc-client` is the official runtime client library used by Skir-generated Roc 0.1.0 code.

[skir.build/](https://skir.build/)

## Features

- **Serializers & Reflection:** Full Skir dense JSON, readable JSON, binary (`"skir"`), `TypeDescriptor`, `Timestamp`, `Option`, and `Recursive` support.
- **All 4 SkirRPC Method Descriptors:** `Method`, `ResponseStreamingMethod`, `RequestStreamingMethod`, `BidiStreamingMethod`, and `AnyMethod`.
- **Core SkirRPC Types:** Immutable case-insensitive multi-value `Headers`, canonical 16-code `RpcErrorCode`, and structured `RpcError` with typed cross-language error details (`with_detail`, `get_detail`, `get_details`).
- **Embedded HTTP/1.1 Unary RPC:** `Service`, `EffectfulService`, and `SimpleRpcClient` (`POST`-only, compatible with both HTTP/1.1 `Service` and HTTP/2 `RpcServer`).
- For streaming RPCs, framed `application/skir` transport, interceptors, and built-in health checking, see the companion [`skir-roc-rpc`](../roc-rpc/README.md) package.

## Installation

Add `skir` as a package dependency in your Roc `app` header using a release bundle URL from [`gepheum/skir-roc-client`](https://github.com/gepheum/skir-roc-client/releases) (or a local path to `main.roc`):

```roc
app [main!] {
	cli: platform "https://github.com/roc-lang/basic-cli/releases/download/0.28.1/7brgwR8YUqfeGrkdfF1V4GPPN7DnP7ftqub9KcrTEZtr.tar.zst",
	skir: "https://github.com/gepheum/skir-roc-client/releases/download/<version>/<bundle>.tar.zst",
}
```

## Development

```sh
./pre_commit.sh
```

This checks formatting and runs all runtime unit tests with `roc test`.
