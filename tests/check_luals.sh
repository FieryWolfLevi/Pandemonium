#!/usr/bin/env bash
set -euo pipefail

readonly EXPECTED_VERSION="3.19.2"
readonly ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
readonly LUALS_BIN="${LUALS_BIN:-lua-language-server}"

if ! command -v "$LUALS_BIN" >/dev/null 2>&1; then
    echo "LuaLS not found: set LUALS_BIN to the LuaLS ${EXPECTED_VERSION} executable" >&2
    exit 127
fi

actual_version="$("$LUALS_BIN" --version)"
if [[ "$actual_version" != "$EXPECTED_VERSION" ]]; then
    echo "Expected LuaLS ${EXPECTED_VERSION}, got ${actual_version}" >&2
    exit 2
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

for target in api/types examples; do
    echo "Checking ${target} with LuaLS ${EXPECTED_VERSION}"
    "$LUALS_BIN" --check "$ROOT/$target" --checklevel=Warning \
        --configpath="$ROOT/.luarc.json" --logpath="$tmpdir/$target"
done
