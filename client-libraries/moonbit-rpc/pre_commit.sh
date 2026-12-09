#!/bin/bash

set -euo pipefail

echo "Running MoonBit skir-rpc pre-commit checks..."

moon info --target native
moon fmt
moon check --target native .
moon test --target native .
