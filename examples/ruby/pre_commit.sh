#!/bin/bash

set -e

npx skir format
npx skir gen
bundle exec srb tc "$(bundle info --path skir-client)/lib" "$(bundle info --path skir-rpc)/lib"
bundle exec ruby snippets.rb
bundle exec ruby test_rpc.rb
