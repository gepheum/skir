#!/bin/bash

set -e

./gradlew ktlintFormat spotlessApply
./gradlew test
