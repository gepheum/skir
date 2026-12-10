#!/bin/bash

set -e

find Sources Tests -name "*.swift" -not -path "*/skirout/*" | xargs xcrun swift-format format --in-place

npx skir format
npx skir gen
swift build
swift run Snippets
swift test
