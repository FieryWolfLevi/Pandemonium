#!/usr/bin/env sh
# One-click Pandemonium modding workspace setup.
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec python3 "$ROOT/cli.py" setup "$@"
