#!/bin/bash

set -e

npx --yes skir format --ci
npx --yes skir gen
roc fmt --check snippets.roc start_service.roc call_service.roc standalone_server.roc streaming_client.roc rpc_example.roc
roc check snippets.roc
roc check start_service.roc
roc check call_service.roc
roc check standalone_server.roc
roc check streaming_client.roc
roc check rpc_example.roc
roc test rpc_example.roc
roc snippets.roc >/dev/null
roc rpc_example.roc >/dev/null
