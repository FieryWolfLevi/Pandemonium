<p align="center">
  <img src="../brand/wordmark-api.svg" alt="Pandemonium API" width="480">
</p>

# PandemoniumAPI SDK

Editor support for writing PandemoniumLoader mods: LuaLS type annotations for the whole `Mod` table and JSON schemas for mod manifests, drinks and cards.
Unofficial; not affiliated with the game's developers or publisher.

## One-click setup (recommended)

The SDK ZIP contains annotations and schemas. For the wizard, install Python 3.10+ and download
[Modders Tools](https://github.com/FieryWolfLevi/Pandemonium/releases/latest/download/PandemoniumModdersTools.zip).
Extract both `api/` and `modders-tools/` together. The setup creates a separate workspace
folder with:

- VS Code settings, `.luarc.json` and the `sumneko.lua` recommendation;
- the bundled `api/types` annotations and `api/*.schema.json` files;
- `.sdk/` for LuaLS stubs generated from your own reflection snapshot;
- the `create-mod` wizard and workspace wrappers;
- a copy of the modder `AGENTS.md` so coding agents pick it up;
- optional private `reference/locales`, `reference/assets` and `reference/voices` exports.

From the folder containing both directories:

```bash
# Linux / macOS
bash modders-tools/setup-workspace.sh

# Windows
.\modders-tools\setup-workspace.bat
```

Or run `python3 modders-tools/cli.py setup` from a checkout. The
[modding guide](https://fierywolflevi.github.io/Pandemonium/modding.html#one-click-workspace) walks through every tool
and the `create-mod` prompts.

## What is in this folder

- `types/pandemonium.lua`: `---@meta` annotations (`Mod`, `Mod.game`, `Mod.timer`, events, ...), including every field of `Mod`.
- `types/*.lua`: one file per area (`text`, `dialogue`, `media`, `world`, `enum`, `softobject`, `debug`, `hooks`,
  `delegates`, `game_*`, `trophies`, `route`, `endings`, `modes`, `ui_widgets`, `loader`) with the classes of that area.
- `mod.schema.json`, `drinks.schema.json` and `cards.schema.json` validate the corresponding JSON files.
- Guide and reference: [docs/MODDING.md](../docs/MODDING.md).
- Cooked game asset export tools: [docs/ASSET_EXPORT.md](../docs/ASSET_EXPORT.md).

## Manual fallback

Use this only if you do not want the workspace installer.

1. Install the [Lua](https://marketplace.visualstudio.com/items?itemName=sumneko.lua) extension (lua-language-server).
2. Unpack the standalone SDK from a [release](https://github.com/FieryWolfLevi/Pandemonium/releases) (or use this
   `api/` folder from a checkout) and point `.luarc.json` at its `types` folder:

```json
{
  "runtime.version": "Lua 5.4",
  "workspace.library": ["path/to/api/types"],
  "diagnostics.globals": ["Mod"]
}
```

3. `Mod.` now completes, with signatures and `@deprecated` strikethroughs.

For `mod.json` validation add `"$schema": "path/to/api/mod.schema.json"` (relative path or URL) as the first key.
Inside this repository the root `.luarc.json` already points at `api/types`.
