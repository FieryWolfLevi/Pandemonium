<p align="center">
  <img src="../brand/wordmark-api.svg" alt="Pandemonium API" width="480">
</p>

# PandemoniumAPI SDK

Editor support for writing PandemoniumLoader mods: LuaLS type annotations for the whole `Mod` table and JSON schemas for mod manifests, drinks and cards.
Unofficial; not affiliated with the game's developers or publisher.

- `types/pandemonium.lua`: `---@meta` annotations (`Mod`, `Mod.game`, `Mod.timer`, events, ...), including every field of `Mod`.
- `types/*.lua`: one file per area (`text`, `dialogue`, `media`, `world`, `enum`, `softobject`, `debug`, `hooks`,
  `delegates`, `game_*`, `trophies`, `route`, `endings`, `modes`, `ui_widgets`, `loader`) with the classes of that area.
- `mod.schema.json`, `drinks.schema.json` and `cards.schema.json` validate the corresponding JSON files.
- Guide and reference: [docs/MODDING.md](../docs/MODDING.md).
- Cooked game asset export tools: [docs/ASSET_EXPORT.md](../docs/ASSET_EXPORT.md).

## VS Code

1. Install the [Lua](https://marketplace.visualstudio.com/items?itemName=sumneko.lua) extension (lua-language-server).
2. Put a `.luarc.json` in your mods folder (adjust the path to wherever you unpacked the SDK):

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
