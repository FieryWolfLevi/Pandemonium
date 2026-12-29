#!/usr/bin/env sh
# Check a Pandemonium mod and build a shareable ZIP (no game launch). Works from the repository and a generated workspace.
set -eu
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
    if [ -f "$HERE/.pandemonium/check_mod.py" ]; then
        exec "$PYTHON" "$HERE/.pandemonium/check_mod.py" pack --workspace "$HERE" "$@"
    fi
    ROOT=${PANDEMONIUM_MODDERS_TOOLS:-}
    if [ -z "$ROOT" ]; then
        ROOT=$("$PYTHON" -c 'import json,sys; print(json.load(open(sys.argv[1]))["moddersTools"])' "$HERE/.pandemonium-workspace.json")
    fi
    exec "$PYTHON" "$ROOT/cli.py" build-zip --workspace "$HERE" "$@"
fi
exec "$PYTHON" "$HERE/cli.py" build-zip --workspace "$PWD" "$@"
