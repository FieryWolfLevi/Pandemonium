#!/usr/bin/env bash
# PandemoniumLoader: remove everything the loader installed. Keeps Mods/ unless --purge.
# --purge also deletes the Mods folder (your mods, settings, saved data) and requires --yes.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EXE=PUKEY_GODDESS_SHOT_TRICK
[ -f "$ROOT/$EXE.exe" ] || { echo "Run this from the game's root folder." >&2; exit 1; }
if pgrep -f "${EXE}-Win64-Shipping" >/dev/null 2>&1; then echo "Close the game first." >&2; exit 1; fi
W="${ROOT:?}/${EXE:?}/Binaries/Win64"
PURGE=0; YES=0
for a in "$@"; do
  case "$a" in
    --purge) PURGE=1 ;;
    --yes|-y) YES=1 ;;
    *) echo "unknown option: $a" >&2; exit 2 ;;
  esac
done
if [ "$PURGE" = 1 ]; then
  echo "--purge will permanently delete: $ROOT/Mods"
  if [ -d "$ROOT/Mods" ]; then ls -1 "$ROOT/Mods" | sed 's/^/  /'; fi
  if [ "$YES" != 1 ]; then
    echo "Re-run with --purge --yes to confirm. Nothing was deleted." >&2
    exit 1
  fi
fi
rm -f "${W:?}/version.dll" "${W:?}/PandemoniumLoader.dll"
rm -rf "${W:?}/PandemoniumLoader"
rm -f "${ROOT:?}/${EXE:?}/Content/Paks/~mods"/PNDM_* "${ROOT:?}/${EXE:?}/Content/Paks/~mods"/PGST_* 2>/dev/null || true
if [ "$PURGE" = 1 ]; then rm -rf "${ROOT:?}/Mods"; fi
rm -f "${ROOT:?}/INSTALL.txt" "${ROOT:?}/UNINSTALL.txt" "${ROOT:?}/THIRD-PARTY.md" "${ROOT:?}/install.bat" "${ROOT:?}/uninstall.bat" "${ROOT:?}/install.sh"
echo "PandemoniumLoader removed."
[ "$PURGE" = 1 ] || echo "The Mods folder was kept (use --purge to delete it)."
echo "If you added the Steam launch option or the version override, it is harmless to leave; remove the launch option if you like."
rm -f "${0:?}"
