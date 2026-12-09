#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
gleam format --check src test
gleam test
