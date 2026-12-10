#!/bin/bash

set -e

gleam format src/*.gleam test/*.gleam
npx skir format
npx skir gen
gleam build
gleam test
gleam run -m snippets
