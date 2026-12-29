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
2. Choose **Create a template mod** and **basic**, **language** or **drink**. Use an ID such as
   `FirstGreeting`. The **language** template adds `lang/en.json` for your own strings. The **drink**
   template asks for a drink name and alcohol value, offers an unused local drink ID and optional
   original PNG artwork, and writes `drinks.json`, `main.lua` and a `README.md` without making you
   write Lua or see loader template IDs.
3. Open the **new workspace** in VS Code. Install the recommended Lua extension.
   The workspace includes `api/types`, schemas, `.luarc.json`, `.vscode/`, `AGENTS.md` and the generator.
   Reflection stubs in `.sdk/` need a local `--snapshot`; `reference/` is optional.
4. Copy `mods/FirstGreeting/` into the game's `Mods/` folder. Check for `Mods/FirstGreeting/mod.json`.
   Restart, make sure the mod is enabled and press **F6** (for a drink, start a battle: it is placed on all three
   board glasses). Edit `main.lua`, recopy and retest.

To create **another** mod, run this from the workspace:

```bash
./create-mod.sh          # Windows: .\create-mod.bat
```

Or create both workspace and starter in a single command from the **extracted tools root**:

```sh
python3 modders-tools/cli.py setup ../MyWorkspace --yes --skip-game --skip-reference --create-mod --mod-id FirstGreeting --mod-name "First Greeting" --author "You"
```

### Custom drink without writing Lua

Choose **drink** as the template (or pass `--template drink`). It reuses the same `drinks.json` schema
and drink API as [examples/NewDrinks](../examples/NewDrinks/README.md) and the loader's `Mod.addDrink`:

```sh
python3 modders-tools/cli.py create-mod --root ../MyWorkspace --yes --template drink \
  --name "My Drink" --drink-name "My Drink" --drink-alcohol 5
# optional: --drink-id 2001 --drink-art my_bottle.png --drink-effect
```

- **Drink name** (1-64 characters) appears in the bar and on the bottle.
- **Alcohol value** is an integer -99..99 (default 5); 0 is non-alcoholic, negative lowers intoxication.
- **Optional artwork** is your own PNG, copied to `art/` as the bottle icon; leave it out for the default icon.
- **Optional consume effect** adds the next lesson: a toast on the supported `drink` game event, cleaned
  up automatically when the mod is disabled. Recipe:
  <https://fierywolflevi.github.io/Pandemonium/modding.html#drink-consume-lesson>.
- **Drink ID** must be 1000-99999. The generator offers an unused ID from local `mods/*/drinks.json`
  (and `examples/*/drinks.json`); IDs are not globally unique, so two enabled mods with the same ID
  conflict (the first loaded wins). Pass `--drink-id` to override; local collisions are explained.
  If the ID is rejected or missing at load, the generated `main.lua` logs the reason and skips board
  placement, delayed retries and the consume effect so the other owner and board stay untouched.
- **Minimum version:** the generated `mod.json` declares Mod API `^1.4` (PandemoniumLoader 1.3.0+; API 1.4.0).
- **Destination and enable:** copy the whole `mods/<id>/` folder to `<game>/Mods/<id>/` so
  `<game>/Mods/<id>/mod.json` exists; restart/start the game, tick the mod in **Mods** if needed, close
  the menu and start a battle. `main.lua` puts the drink on all three board glasses, so no lucky draw is needed.
- **Edits:** copy changed `drinks.json`/`main.lua` into the installed folder and press **Ctrl+R** only if
  debug hot reload is enabled (`"debug": true` in `PandemoniumLoader/config/state.json`), otherwise restart;
  start a new battle for a new board or value. `mod.json`, folder or artwork changes need a restart.

On Windows use `py -3` in place of `python3`. Run `python3 modders-tools/cli.py setup --help` for all options.

### Check mod and build a shareable ZIP

Check a finished or edited mod without launching the game or executing mod Lua, then build a ZIP to share:

```bash
# static checks only (folder ID, schema, files, art paths, content IDs, known compatibility)
python3 modders-tools/cli.py check-mod mods/MyMod

# preview the archive, block errors, then write <id>-<version>.zip + SHA256SUMS
python3 modders-tools/cli.py build-zip mods/MyMod --out dist

# preview without writing anything
python3 modders-tools/cli.py build-zip mods/MyMod --preview
```

In a generated workspace use `./check-mod.sh mods/<id>` and `./build-zip.sh mods/<id>` (or the `.bat`
wrappers on Windows). `MOD` defaults to the current mod folder, or the only mod under `mods/`.

- **Check mod** returns `0` for no errors, `1` for check errors and `2` for usage problems. Each finding
  names the mod, file, field or line, observed value and a specific fix. It validates `mod.json` with the
  shipped `api/mod.schema.json` and the loader rules, and `drinks.json`/`cards.json` with their shipped
  schemas (including localized names, ids 1000-99999 and art fields). It checks the folder ID, required
  script/assets, complete matching regular-file `paks/X.pak` + `X.utoc` + `X.ucas` triples, case-sensitive
  art paths (missing `art/Ice.png` suggests the real `art/ice.png`), duplicate content IDs (integral
  numeric IDs written as decimals/exponents normalize; booleans are not IDs; both drinks and cards are
  scanned, including case-insensitive `Mods` siblings), malformed JSON with line/column, malformed `game`
  versions, empty `choice` lists, `update.asset` parent references, hostless/user-info
  `homepage`/`issues`/`update.url`, missing/malformed required shipped schemas and known compatibility
  requirements such as an `api` range that does not include the known mod API 1.5.0. It rejects non-strict JSON
  (`NaN`, `Infinity`, `-Infinity`, overflowing numbers), mirrors the real loader's setting defaults
  (implicit 256-byte / explicit `maxLength` UTF-8 limits, `choice`/`key` defaults, `number` limits) and
  rejects unsafe/nonportable archive entry paths or oversized files before packaging. Static checks
  **cannot prove live behaviour**.
- **Optional checks** are reported separately and never block packaging: for example `dependencies` that
  cannot be confirmed in an installed game, or the declared tested `game` version. Test the mod in the game
  for live behaviour.
- **Installer CLI:** project, workspace and current-folder binaries are never run automatically. Use a
  trusted `pndm` / `PandemoniumInstaller` in an absolute trusted `PATH` entry outside current-folder,
  workspace and project folders (relative/empty `PATH` entries and aliases into those folders are ignored),
  a trusted `PANDEMONIUM_PNDM`/`PNDM_BIN` environment variable, or opt in with `--pndm PATH`.
  Explicit `--pndm`/environment opt-ins are preserved even inside the workspace. When available, `pndm validate` is run too and `pndm pack` builds
  the flat ZIP; when unavailable the bundled checker/packer uses the same schemas and conventions. Clear
  setup text names the `PATH`/env/`--pndm` options when not found.
- **Build ZIP** previews the archive before writing and **blocks packaging on errors** (no ZIP or
  `SHA256SUMS` is written). Output is `<id>-<version>.zip` plus `SHA256SUMS` in `--out` (default: current
  directory). Both `pndm pack` and the bundled packer produce flat relative entries, which Build ZIP adapts
  at the share boundary into one `<ModId>/` archive root and recomputes `SHA256SUMS` over it. Extract the
  ZIP **directly into `<game>/Mods/`** (no precreated subfolder); it yields exactly
  `<game>/Mods/<ModId>/mod.json`. Build ZIP verifies actual member bytes against the staged preview and
  verifies temporary artifacts before publication; failures preserve prior good ZIP/SHA256SUMS outputs.
  Unsafe/nonportable entry paths (backslash, colon, control characters, reserved Windows device names,
  trailing spaces/dots, over 240 UTF-8 bytes), final rooted `<ModId>/...` entries (reserved device ModIds
  and the 240-byte limit), nonportable output basenames and file-count/4 GiB size limits are rejected
  before either backend.
- **Filtering ownership:** Build ZIP owns local state (`config.json`, `data.json`), saves, logs, workspace
  references, SDK/reference exports (`.sdk/`, `*.usmap`, `snapshot.json`, `discovery.sqlite`) and linked
  files outside the mod folder, plus archive coverage after exclusions. Shared `pndm pack`/schema rules own
  dotfiles/dot-directories, existing `*.zip`/`SHA256SUMS` and `.pndmignore`; `.pndmignore` is honoured and
  author defaults in `mod.json` are kept.
- After building, the output shows the finished ZIP path, direct-extraction installation steps
  (`unzip <id>-<version>.zip -d <game>/Mods/` then check `<game>/Mods/<id>/mod.json`) and a short release
  description with dependencies, tested versions and credits (unverified values stay blank). `--json` is
  available on both commands.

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
