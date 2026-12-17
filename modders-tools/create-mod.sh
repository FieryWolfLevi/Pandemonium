#!/usr/bin/env sh
# Create a Pandemonium mod. Works from the repository and from a generated workspace.
set -eu
ROOT=${PANDEMONIUM_MODDERS_TOOLS:-}
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if command -v python3 >/dev/null 2>&1; then
    PYTHON=python3
elif command -v python >/dev/null 2>&1; then
    PYTHON=python
else
    echo "Python 3 was not found on PATH." >&2
    echo "Install Python 3.10 or newer from https://www.python.org/downloads/ and run this script again." >&2
    exit 1
fi
if [ -f "$HERE/.pandemonium-workspace.json" ]; then
    if [ -z "$ROOT" ] && [ -f "$HERE/.pandemonium/create_mod.py" ]; then
        exec "$PYTHON" "$HERE/.pandemonium/create_mod.py" --root "$HERE" "$@"
    fi
    if [ -z "$ROOT" ]; then
        ROOT=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["moddersTools"])' "$HERE/.pandemonium-workspace.json")
    fi
    exec "$PYTHON" "$ROOT/cli.py" create-mod --root "$HERE" "$@"
fi
if [ -z "$ROOT" ]; then
    ROOT=$HERE
fi
exec "$PYTHON" "$ROOT/cli.py" create-mod "$@"
