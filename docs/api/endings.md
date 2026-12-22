# Mod.endings

Read the 11 vanilla endings and observe when one happens. The list is pure data and works offline.

## The 11 vanilla endings

| Id | Title | Heading |
|---|---|---|
| `END_000` | Perdition | BAD |
| `END_010` | Lussuria | BAD |
| `END_020` | Riveder le Stelle | TRUE END? |
| `END_030` | Cocytus | BAD |
| `END_040` | Darling Died | BAD |
| `END_050` | Self-Pollution | BAD |
| `END_060` | Pandora's Box | BAD |
| `END_070` | Behold, Hell Is Within You | BAD |
| `END_080` | Goddess Regained | TRUE |
| `END_090` | Paradise Lost | HAPPY |
| `END_100` | A Toast to Hell | HAPPY |

## API

| Call | |
|---|---|
| `Mod.endings.list()` | Copies of the 11 vanilla entries and your registered custom endings |
| `Mod.endings.get(id)` | One entry; accepts `"END_040"`, `"end_040"`, `40` or the English title |
| `Mod.endings.on("ending", fn)` | Calls `fn(id, info)` when an ending starts. Returns an `off()` function |
| `Mod.endings.add(def)` | Registers a custom ending definition as local data; does not launch it |
| `Mod.endings.trigger(id, opts?)` | Triggers a registered custom ending; cannot launch a vanilla ending |

`info` is `{ id, className, object }`. `id` is normally `"END_NNN"`, but the observer is best-effort:
if the live ending state does not expose a readable id, `fn` is called with `nil` and `info.className`
tells you what fired. `object` is the live UObject (check `:IsValid()`, touch it only on the game
thread). For a custom ending, `info.custom` is true and there is no live `object`.

```lua
local off = Mod.endings.on("ending", function(id, info)
    if id == nil then
        Mod.log.warn("ending state %s has no readable id", info.className)
        return
    end
    local entry = Mod.endings.get(id)
    if not entry then return end
    Mod.log("ending %s: %s (%s)", id, entry.title, tostring(entry.heading))
    Mod.trophies.unlock("saw_" .. id)
end)
```

## Custom endings

`Mod.endings.add{ id, title, heading, video, voice, reset, when, save = "sandbox" }` registers a
copyable Lua definition for menus or tooling. `list()` and `get()` include these custom entries.
`trigger(id)` checks the definition's condition, attempts optional media, records a gallery unlock
and emits the mod's ending event. This does not start the game's Blueprint ending flow or modify
vanilla progress. An unknown custom ID or unmet condition returns `nil, err`.

The facade also exposes its constants: `Mod.endings.event` is `"ending"`,
`Mod.endings.headings` is the supported heading list (`BAD`, `TRUE END?`, `TRUE`, `HAPPY`) and
`Mod.endings.vanilla` is a copy of the 11 vanilla ending entries.

## Notes

- The observer watches newly created `GA_MainGameState_Ending*` abilities (through the gameplay-ability
  base class) and `WB_Ending*` widgets. Those engine paths are **experimental**; if they are wrong the
  observer stays silent and logs a warning - it never throws.
- Detection is shared with `Mod.run` and `Mod.route` through one process-wide lifecycle detector, so the
  engine sees one observer per class no matter how many mods subscribe.
- The same ending state object is only reported once.
- Ending ids, titles and headings come from the game's ending text entries (`END_000` … `END_100`).

## Custom Endings, Isolated Reset & Gallery

- `Mod.endings.trigger(id, opts?)`: Evaluates `when` (unless `opts.skipWhen == true`), plays optional `video`/`voice` fail-soft, unlocks the custom ending in isolated mod storage (`pndm.endings.unlocked`), resets mod-owned run/route state when `reset == true` (without touching vanilla saves), and emits the `"ending"` event.
- `Mod.endings.gallery()`: Returns vanilla and custom endings with `{ id, title, heading, custom, unlocked, unlockedAt, description }`.
- `Mod.endings.isUnlocked(id)` / `Mod.endings.unlock(id)` / `Mod.endings.clearUnlocked(id?)`: Queries or updates custom ending unlock state in isolated storage.
