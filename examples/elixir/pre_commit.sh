#!/bin/bash

set -e

mix format --check-formatted
npx skir format --ci
npx skir gen
mix deps.get
mix compile --warnings-as-errors
mix run --no-start scripts/snippets.exs
mix test --warnings-as-errors
