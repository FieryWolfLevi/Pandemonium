#!/usr/bin/env bash
# PandemoniumLoader: Linux / Steam Deck setup. Adds the Wine "version=native,builtin" override to the game's Proton prefix.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APPID=4150720
EXE=PUKEY_GODDESS_SHOT_TRICK
OPT='WINEDLLOVERRIDES="version=n,b" %command%'

[ -f "$ROOT/$EXE.exe" ] || { echo "Run this from the game's root folder (next to $EXE.exe)." >&2; exit 1; }
W="$ROOT/$EXE/Binaries/Win64"
[ -f "$W/version.dll" ] && [ -f "$W/PandemoniumLoader.dll" ] && [ -f "$W/PandemoniumLoader/Scripts/main.lua" ] \
  || { echo "The PandemoniumLoader files are missing: unpack the whole zip into this folder first." >&2; exit 1; }
mkdir -p "$ROOT/Mods"

alt() {
  echo
  echo "Alternative: set this Steam launch option (Properties > General > Launch Options):"
  echo "    $OPT"
}

# <library>/steamapps/common/<game> -> <library>/steamapps/compatdata/<appid>/pfx
PFX="$(cd "$ROOT/../.." 2>/dev/null && pwd)/compatdata/$APPID/pfx"
REG="$PFX/user.reg"
if [ ! -f "$REG" ]; then
  echo "Proton prefix not found: $PFX" >&2
  echo "Start the game once from Steam (so Proton creates it) and run this again, or use the launch option." >&2
  alt; exit 1
fi

# refuse while the game or the wineserver of this prefix runs
if pgrep -f "${EXE}-Win64-Shipping" >/dev/null 2>&1; then
  echo "The game is running. Close it and run this again." >&2; exit 1
fi
for p in $(pgrep -x wineserver 2>/dev/null || true); do
  if tr '\0' '\n' < "/proc/$p/environ" 2>/dev/null | grep -qxF "WINEPREFIX=$PFX"; then
    echo "A wineserver for the game's prefix is still running (pid $p). Wait a few seconds / close Steam's game window, then retry." >&2
    exit 1
  fi
done

if awk '/^\[Software\\\\Wine\\\\DllOverrides\]/{s=1;next} /^\[/{s=0} s && /^"version"=/{f=1} END{exit !f}' "$REG"; then
  echo "The version override is already present. Nothing to do."
  alt; exit 0
fi

BAK="$REG.pndm-backup-$(date +%Y%m%d-%H%M%S)"
cp -p "$REG" "$BAK"
TMP="$(mktemp)"
if grep -q '^\[Software\\\\Wine\\\\DllOverrides\]' "$REG"; then
  awk '
    /^\[Software\\\\Wine\\\\DllOverrides\]/ { print; hdr=1; next }
    hdr==1 && /^#time=/ { print; print "\"version\"=\"native,builtin\""; hdr=2; next }
    hdr==1 { print "\"version\"=\"native,builtin\""; hdr=2 }
    { print }
  ' "$REG" > "$TMP"
else
  cp "$REG" "$TMP"
  printf '\n[Software\\\\Wine\\\\DllOverrides] %s\n#time=0\n"version"="native,builtin"\n' "$(date +%s)" >> "$TMP"
fi
cat "$TMP" > "$REG"; rm -f "$TMP"
grep -q '^"version"="native,builtin"' "$REG" || { cp -p "$BAK" "$REG"; echo "Edit failed; restored backup." >&2; exit 1; }
echo "Added the version override to $REG"
echo "Backup: $BAK"
echo "Start the game from Steam; the title screen gets a Mods button."
alt
