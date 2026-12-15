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
| `Mod.endings.list()` | All 11 entries as `{id, title, heading, textKey}` copies, in id order |
| `Mod.endings.get(id)` | One entry; accepts `"END_040"`, `"end_040"`, `40` or the English title |
| `Mod.endings.on("ending", fn)` | Calls `fn(id, info)` when an ending starts. Returns an `off()` function |
| `Mod.endings.add(def)` | Registers a custom ending definition as local data; does not launch it |
| `Mod.endings.trigger(id)` | **Unavailable**; always fails closed until the ending flow and isolated save path are confirmed |

`info` is `{ id, className, object }`. `id` is normally `"END_NNN"`, but the observer is best-effort:
if the live ending state does not expose a readable id, `fn` is called with `nil` and `info.className`
tells you what fired. `object` is the live UObject (check `:IsValid()`, touch it only on the game
thread).

```lua
local off = Mod.endings.on("ending", function(id, info)
    if id == nil then
        Mod.log.warn("ending state %s has no readable id", info.className)
        return
    end
    Mod.log("ending %s: %s (%s)", id, Mod.endings.get(id).title, Mod.endings.get(id).heading)
    Mod.trophies.unlock("saw_" .. id)
end)
```

## Custom endings

`Mod.endings.add{ id, title, heading, video, voice, reset, when, save = "sandbox" }` registers a
copyable Lua definition for menus or tooling. `list()` and `get()` include these custom entries.
`trigger(id)` is deliberately disabled: the game's ending flow is driven inside Blueprint ending
states (`GA_MainGameState_Ending*`, `WB_Ending_Kari`, `EVENT_END*` scripts), and no known input
to that state exists. Save directory discovery is also based on guessed Unreal `.sav` paths, with no
known redirection mechanism. Consequently `save = "sandbox"` is metadata only; no reset,
progression write, video, voice, or `when` callback is performed.

When a probe proves a trigger path and isolated persistence, a future API version can enable the
trigger without changing this call shape.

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
