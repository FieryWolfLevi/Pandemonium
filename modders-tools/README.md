# Modders Tools Suite

Public, standalone utilities for extracting game assets, building localization/dub mods, and indexing local `DumpReflection` outputs.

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

For example, write generated files to a private sibling folder and add that folder to `workspace.library` in the existing `repo/.luarc.json` alongside `api/types`:

```sh
python3 modders-tools/cli.py sdk --input ../local-reflection/snapshot.json.gz --out ../local-sdk --filter /Script/Bacchus
```

The checked-in configuration includes the optional `../local-sdk` location. Generated annotations describe reflected schemas and are local game data; keep the output outside `repo/` and out of version control. Existing editor stubs remain in `api/types`.

## Safety & Gitignore
Never commit extracted game data, `.usmap` binaries, `snapshot.json.gz`, or `discovery.sqlite`. Local outputs under `modders-tools/out/` and generated `.usmap`/`.sqlite`/`snapshot.json.gz` files are ignored by `.gitignore`.
