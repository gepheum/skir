#!/bin/bash

set -e

./gradlew ktlintFormat
./gradlew ktlintCheck test
