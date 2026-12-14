# Modders Tools Suite

Public, standalone utilities for extracting game assets, building localization/dub mods, and indexing local `DumpReflection` outputs.

## Quick start: one-click workspace

Install a complete VS Code modding workspace (outside this repository) with:

```bash
# Linux / macOS
bash modders-tools/setup-workspace.sh

# Windows
modders-tools\setup-workspace.bat
```

The setup asks for a workspace folder, detects the Steam install (or lets you skip it), and writes
`.luarc.json`, `.vscode/settings.json`, `.vscode/extensions.json`, bundled `api/types`, generated
`.sdk/` reflection stubs, a copy of `modders-tools/AGENTS.md`, `create-mod` wrappers and an optional
private `reference/` export. Run `python3 modders-tools/cli.py setup --help` for the non-interactive flags.

Create a mod with the interactive generator:

```bash
./create-mod.sh          # or create-mod.bat on Windows
python3 modders-tools/cli.py create-mod --yes --name "My Mod" --author "You"
```

It writes `mods/<id>/mod.json` (valid against `api/mod.schema.json`) and a working `main.lua`.
The starter can be a basic Lua mod or a language mod with `lang/en.json`. Coding agents opened in the
workspace pick up `AGENTS.md` automatically.

## Entry Point

Run any tool via the unified CLI:

```bash
python3 modders-tools/cli.py <command> [args...]
```

Or run any script directly from its subdirectory (existing `tools/*.py` paths are preserved as forwarding shims for backwards compatibility).

## Workflows

### 1. Asset Extraction & Conversion (`modders-tools/assets/`)
- `pak_extract.py` (`cli.py assets pak-extract ...`): Extract `.pak` / `.utoc` archives from a local game install.
- `ue_convert.py` (`cli.py assets ue-convert ...`): Convert extracted UE assets into standard formats.

Oodle-compressed entries need an Oodle library; uncompressed entries do not. Drop a user-supplied
`oo2core_*_win64.dll` / `liboo2core*.so*` in `modders-tools/oodle/` (see its README) or pass
`--oodle <path>`. Without it, extraction continues and reports how many entries were skipped. About
1,600 of the Pandemonium pak entries use Oodle.

The game's main content (including `Text`/localization and most assets) is stored in IoStore
`.utoc/.ucas` containers. A full export therefore also needs [retoc](https://github.com/trumank/retoc/releases):
put `retoc.exe` / `retoc` in `modders-tools/retoc/` or pass `--retoc <path>`. Without it, only the loose
`.pak` entries are extracted and locale/voice exports are skipped.

Texture conversion needs `numpy` and Pillow (`PIL`): `python -m pip install numpy Pillow`.
`setup-workspace` offers to install them; if they are missing, textures stay as raw
`.uasset`/`.uexp` files and the rest of the export still runs.

Bink audio (`.binka`) decoding to `.wav` uses [vgmstream-cli](https://github.com/vgmstream/vgmstream/releases):
put `vgmstream-cli.exe` (and its `.dll` files on Windows) or `vgmstream-cli` (Linux/macOS) in
`modders-tools/vgmstream/` (see its README), pass `--vgmstream <path>`, or install it on `PATH`.
Without it, Bink audio stays `.binka`, which `export-voices catalog` cannot read.

`setup-workspace` automatically checks and quickly tests `retoc`, Oodle, and `vgmstream-cli`
before exporting reference data and warns if any are missing or fail to start. You can also run
that check by itself with `setup-workspace.bat --check-tools` (or `bash modders-tools/setup-workspace.sh --check-tools`).

### 2. Localization & Voice Dubs (`modders-tools/localization/`)
- `export_locales.py` (`cli.py locale export-locales ...`): Export game text tables for translation.
- `locale_pack.py` (`cli.py locale pack ...`): Initialize and validate translation packs.
- `export_voices.py` (`cli.py locale export-voices ...`): Catalog and validate voice-over WAVs.
- `build_language_mod.py` (`cli.py locale build-mod ...`): Package a translation and/or dub mod.

### 3. Reflection Discovery, SDK & Patch Diffing (`modders-tools/discovery/`)
Use these tools on your own local `DumpReflection` outputs (see `docs/LOW_LEVEL_MODDING.md`):
- `build_snapshot.py` (`cli.py snapshot --input <raw_dir> --out <out_dir> --version <id> --compress-json`): Build local `manifest.json`, `snapshot.json.gz`, unified `snapshot.usmap`, and `omissions.md`.
- `usmap.py` (`cli.py usmap ...`): Read, write, and validate `.usmap` files for compatible offline asset tools.
- `index_snapshot.py` (`cli.py index ...`): Build and query a local SQLite FTS5 `discovery.sqlite` index (symbol search, inheritance/subclass lookup, property offsets).
- `diff_snapshots.py` (`cli.py diff ...`): Compare two local snapshots to report renamed properties, changed signatures, or shifted offsets.
- `generate_sdk.py` (`cli.py sdk ...`): Generate package-grouped EmmyLua annotations from `snapshot.json`, `snapshot.json.gz`, or `discovery.sqlite`; use `--filter /Script/Bacchus` to limit packages.

For example, write generated files to a private sibling folder and add that folder to `workspace.library` in the existing `.luarc.json` alongside `api/types`:

```sh
python3 modders-tools/cli.py sdk --input ../local-reflection/snapshot.json.gz --out ../local-sdk --filter /Script/Bacchus
```

The checked-in configuration includes the optional `../local-sdk` location. Generated annotations describe reflected schemas and are local game data; keep the output outside `repo/` and out of version control. Existing editor stubs remain in `api/types`.

## Safety & Gitignore
Never commit extracted game data, `.usmap` binaries, `snapshot.json.gz`, or `discovery.sqlite`. Local outputs under `modders-tools/out/` and generated `.usmap`/`.sqlite`/`snapshot.json.gz` files are ignored by `.gitignore`.
