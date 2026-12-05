#!/bin/bash

set -e

npx --yes skir format --ci
npx --yes skir gen
roc fmt --check snippets.roc start_service.roc call_service.roc
roc check snippets.roc
roc check start_service.roc
roc check call_service.roc
roc snippets.roc >/dev/null
