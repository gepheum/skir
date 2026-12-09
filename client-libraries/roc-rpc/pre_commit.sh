#!/bin/bash

set -euo pipefail

cd "$(dirname "$0")"

roc fmt --check .
roc test SkirRpc.roc
