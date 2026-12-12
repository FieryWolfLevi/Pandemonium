#!/usr/bin/env bash
# Bump the single source of truth for the release version.
#
#   tools/bump_version.sh 1.2.0
#
# Updates:
#   native/Cargo.toml      ([workspace.package] version or [workspace] version, if present)
#   VERSION (the one release version)
#
# The script does not commit, tag or push anything.
set -euo pipefail

ROOT="${PNDM_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

if [[ $# -ne 1 ]]; then
    echo "usage: tools/bump_version.sh X.Y.Z" >&2
    exit 2
fi

VERSION="$1"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "error: version must be X.Y.Z (got '$VERSION')" >&2
    exit 2
fi

CARGO_TOML="$ROOT/native/Cargo.toml"
if [[ -f "$CARGO_TOML" ]]; then
    python3 - "$CARGO_TOML" "$VERSION" <<'PY'
import re
import sys
from pathlib import Path

path = Path(sys.argv[1])
version = sys.argv[2]
text = path.read_text(encoding="utf-8")
updated = text

# [workspace.package] version = "x.y.z"
m = re.search(r'(?ms)^\[workspace\.package\][^\[]*?^version\s*=\s*"([^"]*)"', updated)
if m:
    updated = updated[:m.start(1)] + version + updated[m.end(1):]
else:
    # [workspace] version = "x.y.z" (rare, but some workspaces put it there)
    m = re.search(r'(?ms)^\[workspace\][^\[]*?^version\s*=\s*"([^"]*)"', updated)
    if m:
        updated = updated[:m.start(1)] + version + updated[m.end(1):]

if updated != text:
    path.write_text(updated, encoding="utf-8")
    print(f"updated {path} -> {version}")
else:
    print(f"{path}: no workspace version field, left unchanged")
PY
fi

printf '%s\n' "$VERSION" > "$ROOT/VERSION"

echo "done. Review the diff, commit it, then start the Release workflow from main (or tag v$VERSION by hand)."
