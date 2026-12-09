#!/bin/bash

set -euo pipefail

cd "$(dirname "$0")"

roc fmt --check .
roc test InternalJson.roc
roc test InternalBinary.roc
roc test InternalRpc.roc
roc test SkirInternal.roc
roc test Skir.roc
