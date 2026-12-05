# skir-roc-client

`skir-roc-client` is the official runtime client library used by Skir-generated Roc 0.1.0 code.

[skir.build/](https://skir.build/)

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
