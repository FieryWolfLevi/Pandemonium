# Modders Tools Suite

Create a mod with editor autocomplete, or export local reference data for advanced projects.
For a first mod without Python, try the [two-file starter](https://fierywolflevi.github.io/Pandemonium/modding.html).

## Quick start: one-click workspace

Install **Python 3.10+**. Extract the entire [Modders Tools ZIP](https://github.com/FieryWolfLevi/Pandemonium/releases/latest/download/PandemoniumModdersTools.zip)
so `api/` and `modders-tools/` sit together. Run the following from the folder containing both, or from the repository root.
On Windows you can also double-click `modders-tools\setup-workspace.bat`.

```bash
# Linux / macOS
bash modders-tools/setup-workspace.sh

# Windows
.\modders-tools\setup-workspace.bat
```

1. Pick a **new folder outside the tools**. Skip game detection and reference exports for a first mod.
2. Choose **Create a template mod** and **basic**. Use an ID such as `FirstGreeting`. The **language**
   template instead adds `lang/en.json` for your own mod's strings.
3. Open the **new workspace** in VS Code. Install the recommended Lua extension.
   The workspace includes `api/types`, schemas, `.luarc.json`, `.vscode/`, `AGENTS.md` and the generator.
   Reflection stubs in `.sdk/` need a local `--snapshot`; `reference/` is optional.
4. Copy `mods/FirstGreeting/` into the game's `Mods/` folder. Check for `Mods/FirstGreeting/mod.json`.
   Restart, make sure the mod is enabled and press **F6**. Edit `main.lua`, recopy and retest.

To create **another** mod, run this from the workspace:

```bash
./create-mod.sh          # Windows: .\create-mod.bat
```

Or create both workspace and starter in a single command from the **extracted tools root**:

```sh
python3 modders-tools/cli.py setup ../MyWorkspace --yes --skip-game --skip-reference --create-mod --mod-id FirstGreeting --mod-name "First Greeting" --author "You"
```

On Windows use `py -3` in place of `python3`. Run `python3 modders-tools/cli.py setup --help` for all options.

## Entry Point

Run these commands from the **extracted tools root** or a source checkout, not the generated workspace:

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

The checked-in configuration includes the optional `../local-sdk` location. Generated annotations describe reflected schemas and are local game data; keep them outside the checkout and out of version control. Existing editor stubs remain in `api/types`.

## Safety & Gitignore
Never commit extracted game data, `.usmap` binaries, `snapshot.json.gz`, or `discovery.sqlite`. Local outputs under `modders-tools/out/` and generated `.usmap`/`.sqlite`/`snapshot.json.gz` files are ignored by `.gitignore`.
