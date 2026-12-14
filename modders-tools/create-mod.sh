#!/usr/bin/env sh
# Create a Pandemonium mod. Works from the repository and from a generated workspace.
set -eu
ROOT=${PANDEMONIUM_MODDERS_TOOLS:-}
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -z "$ROOT" ] && [ -f "$HERE/.pandemonium-workspace.json" ]; then
    ROOT=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["moddersTools"])' "$HERE/.pandemonium-workspace.json")
fi
if [ -z "$ROOT" ]; then
    ROOT=$HERE
fi
exec python3 "$ROOT/cli.py" create-mod "$@"
