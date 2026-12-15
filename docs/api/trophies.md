# Mod.trophies

Mod-local achievements. They are completely independent of Steam: the game does not see them, and they
do not affect the real achievements. Everything is stored in your mod's `data.json`, so unlocks survive
restarts.

## Quick start

```lua
Mod.trophies.add{
    id = "first_win",
    name = "First Blood",
    description = "Win your first showdown.",
}

-- later, when the player earns it
Mod.trophies.unlock("first_win")     -- shows a toast and stores the unlock time
```

A trophy definition is not persisted: call `add` again on every launch (for example at the top of
`main.lua`). Only unlock state and progress are saved.

## API

| Call | |
|---|---|
| `Mod.trophies.add(def)` | Registers `{id, name, description?, icon?, hidden?, counter?, goal?}`. `id` is a non-empty string (or an integer) and is local to your mod. When `counter` and `goal` are provided, progress tracks that `Mod.counters` counter and unlocks automatically when it reaches `goal`. Returns `true` or `nil, err`. |
| `Mod.trophies.unlock(id)` | Unlocks the trophy, stores the time, shows `Trophy unlocked: <name>` and returns `true`. A second call returns `false, "already unlocked"`. |
| `Mod.trophies.isUnlocked(id)` | `true`/`false`; unknown ids return `false`. |
| `Mod.trophies.progress(id, cur, max)` | Stores progress and returns `true, justUnlocked`. When `cur >= max` the trophy unlocks automatically (with a toast). Values are clamped to `0..max`. `Mod.trophies.progress(id)` without `cur`/`max` returns the stored `{cur, max}` or `nil`. |
| `Mod.trophies.list()` | All registered trophies in registration order, with `unlocked`, `unlockedAt` (UNIX seconds) and `progress` when present. Returns copies. |
| `Mod.trophies.get(id)` | Returns a single trophy entry by id, or `nil`. |
| `Mod.trophies.onUnlock(fn)` | Subscribes `fn(trophy)` to newly unlocked trophies. Returns an unsubscribe function. |
| `Mod.trophies.reset(id)` | Clears unlock state and progress for a trophy. Returns `true` or `nil, err`. |
| `Mod.trophies.stats()` | Returns `{ total, unlocked, percent }` over registered trophies. |

`icon` is stored for your own trophy viewer; the core toast is text-only. `hidden` is also for your
viewer (`list` includes hidden trophies).

## Progress example

```lua
local seen = Mod.data.get("drinks_seen", 0) + 1
Mod.data.set("drinks_seen", seen)
Mod.trophies.add{ id = "twelve_drinks", name = "Connoisseur", description = "Try every drink." }
local ok, justUnlocked = Mod.trophies.progress("twelve_drinks", seen, 12)
if justUnlocked then
    Mod.log("Connoisseur unlocked!")
end
```

## Notes

- Trophy ids are namespaced by mod id, so two mods can both use `"first_win"`.
- Unlock times use `os.time()` (UNIX seconds). Times are integers.
- The toast uses `Mod.ui.toast`; if the overlay is unavailable the unlock still succeeds.
- `Mod.data` writes are debounced by the loader (about one second); call `Mod.data.flush()` if you need
  the file on disk immediately.
