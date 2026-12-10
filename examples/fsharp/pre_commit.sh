#!/bin/bash

set -e

npx skir format
npx skir gen
dotnet run --project FsharpExample.fsproj
dotnet run --project FsharpExample.fsproj -- test-rpc
