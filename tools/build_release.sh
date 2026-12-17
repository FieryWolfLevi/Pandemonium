#!/usr/bin/env bash
# Builds dist/PandemoniumLoader-<version>.zip, PandemoniumAPI-SDK-<version>.zip and dist/SHA256SUMS.
#
# The loader zip is a standalone bundle: unpack it into the game root (the folder
# containing PUKEY_GODDESS_SHOT_TRICK.exe) and run install.bat / install.sh.
set -euo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="$(cat "$REPO/VERSION")"
[ -n "$VERSION" ] || { echo "cannot read version" >&2; exit 1; }

NATIVE="$REPO/dist/native"
for f in version.dll PandemoniumLoader.dll; do
  [ -f "$NATIVE/$f" ] || {
    echo "missing $NATIVE/$f; run tools/build_native.sh first" >&2
    exit 1
  }
done
command -v zip >/dev/null || { echo "zip not installed" >&2; exit 1; }

DIST="$REPO/dist"
STAGE="$(mktemp -d)"
trap 'rm -rf "${STAGE:?}"' EXIT
GAME="$STAGE/pkg/PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64"
mkdir -p "$GAME/PandemoniumLoader" "$STAGE/pkg/Mods"

# 1. runtime DLLs next to the game executable
cp "$NATIVE/version.dll" "$NATIVE/PandemoniumLoader.dll" "$GAME/"

# 2. loader scripts in their own folder
cp -r "$REPO/loader/PandemoniumLoader/." "$GAME/PandemoniumLoader/"

# 3. Mods folder
cp "$REPO/tools/release/Mods-README.txt" "$STAGE/pkg/Mods/README.txt"

# 4. docs and scripts
for f in INSTALL.txt UNINSTALL.txt; do sed "s/@VERSION@/$VERSION/g" "$REPO/tools/release/$f" > "$STAGE/pkg/$f"; done
cp "$REPO/tools/release/THIRD-PARTY.md" "$REPO/tools/release/THIRD-PARTY-LICENSES.md" "$REPO/tools/release/install.bat" "$REPO/tools/release/uninstall.bat" \
   "$REPO/tools/release/install.sh" "$REPO/tools/release/uninstall.sh" "$STAGE/pkg/"
chmod +x "$STAGE/pkg/install.sh" "$STAGE/pkg/uninstall.sh"
# Windows scripts get CRLF
sed -i 's/$/\r/' "$STAGE/pkg/install.bat" "$STAGE/pkg/uninstall.bat"

# 5. SDK zip: api/ (types, schema)
mkdir -p "$STAGE/sdk"
cp -r "$REPO/api" "$STAGE/sdk/api"
cp "$REPO/docs/MODDING.md" "$STAGE/sdk/api/MODDING.md"
cp "$REPO/docs/ASSET_EXPORT.md" "$STAGE/sdk/api/ASSET_EXPORT.md"
cp "$REPO/docs/GAME_SYSTEMS.md" "$REPO/docs/PAK_COOKING.md" "$REPO/docs/LOW_LEVEL_MODDING.md" "$STAGE/sdk/api/"
cp -r "$REPO/docs/api" "$STAGE/sdk/api/api"
sed -i 's#(../api/README.md)#(README.md)#g' "$STAGE/sdk/api/MODDING.md"
cp "$REPO/brand/wordmark.svg" "$REPO/brand/wordmark-api.svg" "$STAGE/sdk/api/"
# the SDK's README and MODDING.md link to docs/ and brand/ by path; point them at the copies next to them
sed -i 's#\.\./docs/MODDING\.md#MODDING.md#; s#\.\./docs/ASSET_EXPORT\.md#ASSET_EXPORT.md#; s#\.\./brand/wordmark\(-api\)\?\.svg#wordmark\1.svg#' "$STAGE/sdk/api/README.md" "$STAGE/sdk/api/MODDING.md" "$STAGE/sdk/api/GAME_SYSTEMS.md"
sed -i 's#\.\./\.\./brand/wordmark-api\.svg#../wordmark-api.svg#' "$STAGE/sdk/api/api/README.md"
cp "$REPO/.luarc.json" "$STAGE/sdk/.luarc.json"

mkdir -p "$DIST"
rm -f "$DIST/PandemoniumLoader-$VERSION.zip" "$DIST/PandemoniumAPI-SDK-$VERSION.zip" "$DIST/SHA256SUMS"
(cd "$STAGE/pkg" && zip -qrX "$DIST/PandemoniumLoader-$VERSION.zip" .)
(cd "$STAGE/sdk" && zip -qrX "$DIST/PandemoniumAPI-SDK-$VERSION.zip" .)
(cd "$DIST" && sha256sum "PandemoniumLoader-$VERSION.zip" "PandemoniumAPI-SDK-$VERSION.zip" > SHA256SUMS)
ls -l "$DIST"; cat "$DIST/SHA256SUMS"
