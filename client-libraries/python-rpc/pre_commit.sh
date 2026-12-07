#!/bin/bash

set -e

echo "🚀 Starting skir-rpc pre-commit checks..."

PYTHON_BIN="python3"
ISORT_BIN="isort"
BLACK_BIN="black"
FLAKE8_BIN="flake8"

if [ -x ".venv/bin/python" ]; then
    PYTHON_BIN=".venv/bin/python"
    ISORT_BIN=".venv/bin/isort"
    BLACK_BIN=".venv/bin/black"
    FLAKE8_BIN=".venv/bin/flake8"
fi

"$ISORT_BIN" src tests
"$BLACK_BIN" src tests
"$FLAKE8_BIN" src tests --count --select=E9,F63,F7,F82 --show-source --statistics
"$FLAKE8_BIN" src tests --count --ignore=E203,E704,W503 --max-line-length=127 --statistics
PYTHONPATH=src "$PYTHON_BIN" -m unittest discover -s tests -p "test_*.py" -v

echo "🎉 All skir-rpc pre-commit checks passed!"
