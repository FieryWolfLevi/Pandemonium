#!/usr/bin/env sh
# One-click Pandemonium modding workspace setup.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if command -v python3 >/dev/null 2>&1; then
    PYTHON=python3
elif command -v python >/dev/null 2>&1; then
    PYTHON=python
else
    echo "Python 3 was not found on PATH." >&2
    echo "Install Python 3.10 or newer from https://www.python.org/downloads/ and run this script again." >&2
    exit 1
fi
exec "$PYTHON" "$ROOT/cli.py" setup "$@"
