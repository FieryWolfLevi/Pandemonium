#!/usr/bin/env bash
# Build the native M0 DLLs (version.dll proxy + PandemoniumLoader.dll).
#
# Requires: rustup target add x86_64-pc-windows-gnu and a MinGW-w64 linker
# (gcc-mingw-w64-x86-64 on Debian/Ubuntu) for the final link step.
set -euo pipefail

# The Windows target is installed by rustup, which lives in ~/.cargo/bin on
# systems whose /usr/bin/cargo comes from a distro package.
if [[ -d "$HOME/.cargo/bin" ]]; then
    export PATH="$HOME/.cargo/bin:$PATH"
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET="x86_64-pc-windows-gnu"
OUT="$ROOT/dist/native"

cd "$ROOT/native"
cargo build --release --target "$TARGET"

mkdir -p "$OUT"
cp "target/$TARGET/release/version.dll" "$OUT/version.dll"
cp "target/$TARGET/release/PandemoniumLoader.dll" "$OUT/PandemoniumLoader.dll"

# Build-time address map for the crash handler.  It is an optional sidecar: the
# handler still reports module+RVA when it is absent.
nm -n -C "target/$TARGET/release/PandemoniumLoader.dll" \
    | python3 -c '
import sys
base = 0x180000000
for line in sys.stdin:
    parts = line.split(None, 2)
    if len(parts) != 3 or parts[1] not in ("t", "T"):
        continue
    try:
        address = int(parts[0], 16)
    except ValueError:
        continue
    if address < base:
        continue
    print(f"{address - base:x}\t{parts[2].strip()}")
' > "$OUT/PandemoniumLoader.sym"

echo "built: $OUT/version.dll"
echo "built: $OUT/PandemoniumLoader.dll"
echo "built: $OUT/PandemoniumLoader.sym"
