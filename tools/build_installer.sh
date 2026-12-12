#!/usr/bin/env bash
# Build the PandemoniumInstaller for Linux and Windows (GNU target).
#
# Skips (exit 0) only when installer/ is absent. If installer/Cargo.toml exists
# the build must succeed and every expected binary must be found, else it fails.
#
# Environment:
#   CARGO_TARGET_DIR  optional; defaults to dist/.installer-cargo-target
set -euo pipefail

# The Windows target is installed by rustup, which lives in ~/.cargo/bin on
# systems whose /usr/bin/cargo comes from a distro package.
if [[ -d "$HOME/.cargo/bin" ]]; then
    export PATH="$HOME/.cargo/bin:$PATH"
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="$ROOT/installer"

if [[ ! -d "$INSTALLER" ]]; then
    echo "installer/ not found; skipping installer build" >&2
    exit 0
fi
if [[ ! -f "$INSTALLER/Cargo.toml" ]]; then
    echo "error: installer/ exists but installer/Cargo.toml is missing" >&2
    exit 1
fi

command -v cargo >/dev/null || { echo "error: cargo not installed" >&2; exit 1; }

OUT="$ROOT/dist/installer"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/dist/.installer-cargo-target}"
mkdir -p "$OUT"

# Discover binary target names (fall back to package names).
mapfile -t BINS < <(
    python3 - "$INSTALLER" <<'PY'
import json
import subprocess
import sys
from pathlib import Path

installer = Path(sys.argv[1]).resolve()
meta = json.loads(
    subprocess.check_output(
        ["cargo", "metadata", "--no-deps", "--format-version", "1"],
        cwd=installer,
    )
)
names = set()
for package in meta["packages"]:
    manifest = Path(package["manifest_path"]).resolve()
    if installer not in manifest.parents and manifest != installer / "Cargo.toml":
        continue
    for target in package["targets"]:
        if "bin" in target["kind"]:
            names.add(target["name"])
    if not any("bin" in t["kind"] for t in package["targets"]):
        names.add(package["name"])
for name in sorted(names):
    print(name)
PY
)

if [[ ${#BINS[@]} -eq 0 ]]; then
    echo "error: no installer binary targets found" >&2
    exit 1
fi

for target in x86_64-unknown-linux-gnu x86_64-pc-windows-gnu; do
    echo "building installer for $target"
    ( cd "$INSTALLER" && cargo build --release --target "$target" )

    for bin in "${BINS[@]}"; do
        src="$CARGO_TARGET_DIR/$target/release/$bin"
        case "$target" in
            *windows*)
                src="$src.exe"
                dst="$OUT/$bin-windows-x86_64.exe"
                ;;
            *)
                dst="$OUT/$bin-linux-x86_64"
                ;;
        esac
        if [[ -f "$src" ]]; then
            cp "$src" "$dst"
            chmod +x "$dst"
            echo "built: $dst"
        else
            echo "error: expected binary not found: $src" >&2
            exit 1
        fi
    done
done
