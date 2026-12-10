#!/bin/bash

set -e

npx skir format
npx skir gen
dotnet run --project CsharpExample.csproj
dotnet run --project CsharpExample.csproj -- test-rpc
