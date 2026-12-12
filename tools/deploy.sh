#!/usr/bin/env bash
# Deploys PandemoniumLoader into the game install.
#   tools/deploy.sh
# GAME_ROOT is the folder that contains PUKEY_GODDESS_SHOT_TRICK/ (the Steam install folder).
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -z "${GAME_ROOT:-}" ]; then
  echo "error: set GAME_ROOT to the game's install folder (the one that contains PUKEY_GODDESS_SHOT_TRICK/), e.g." >&2
  echo "  GAME_ROOT=<SteamLibrary>/steamapps/common/<game folder> tools/deploy.sh" >&2
  exit 2
fi
[ -d "$GAME_ROOT" ] || { echo "error: GAME_ROOT does not exist: $GAME_ROOT" >&2; exit 2; }
WIN64="$GAME_ROOT/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64"
DEST="$WIN64/PandemoniumLoader"
NATIVE="$REPO/dist/native"
USER_MODS="$GAME_ROOT/Mods"

case "${1:-}" in
  -h|--help) sed -n '2,4p' "$0"; exit 0 ;;
  "") ;;
  *) echo "unknown option: $1" >&2; exit 2 ;;
esac

for f in version.dll PandemoniumLoader.dll; do
  [ -f "$NATIVE/$f" ] || {
    echo "missing $NATIVE/$f; run tools/build_native.sh first" >&2
    exit 1
  }
done

# 1. runtime DLLs next to the game executable
cp "$NATIVE/version.dll" "$NATIVE/PandemoniumLoader.dll" "$WIN64/"
echo "deployed DLLs -> $WIN64"

# 2. loader scripts and owned state folders in their own folder
rm -rf "$DEST"
mkdir -p "$DEST" "$DEST/config" "$DEST/cache" "$DEST/update" "$DEST/crash"
cp -r "$REPO/loader/PandemoniumLoader/." "$DEST/"
echo "deployed loader -> $DEST"

# 3. user mods folder
mkdir -p "$USER_MODS"
echo "done"
