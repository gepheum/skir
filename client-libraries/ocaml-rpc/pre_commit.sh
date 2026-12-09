#!/usr/bin/env bash
set -euo pipefail
dune build
dune runtest
