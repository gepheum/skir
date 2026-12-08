#!/bin/bash

set -e

zig fmt --check src build.zig build.zig.zon
zig build test -Doptimize=Debug
zig build test -Doptimize=ReleaseSafe
