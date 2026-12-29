# Data, timers and utility functions

Runnable example: [RunTracker](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/RunTracker).

## Saving a mod’s data

`Mod.data` persists values in the mod’s own unversioned `data.json`. Store only JSON-compatible values.
For data that needs a schema version, migrations or isolation by `saveNamespace`, prefer
[`Mod.storage`](storage.md); it is a separate versioned store, not an alias for `Mod.data`.
Player settings live in `config.json` and use the separate `Mod.config` API. Call `Mod.data.get/set`
and the other table functions with dot syntax; handle methods such as `store:save()` use colon syntax.

| Call | Behaviour |
|---|---|
| `Mod.data.get(key, default)` | Read a value or the supplied default. |
| `Mod.data.set(key, value)` | Save a value. A nil value deletes it. |
| `Mod.data.all()` | Get a shallow copy. Nested tables can still refer to the original values. |
| `Mod.data.delete(key)` | Remove a single entry. |
| `Mod.data.clear()` | Remove every entry in this store, including any run and trophy records that use it. |
| `Mod.data.flush()` | Write pending changes immediately instead of waiting for the scheduled save. |

After a reload, disable or failed entry, a retained old `Mod.data` handle rejects `set`/`delete`/`clear`
and a dirty `flush()` with `false, err` (`mod '<id>' is not active` or `Mod.data is closed`) and never touches
the replacement's `data.json`; `get`/`all` keep returning that handle's cached values, and a clean `flush()`
remains a no-op `true`. Pending data from a failed cleanup flush is still retried by the loader's cleanup.

Use `Mod.log.error(format, ...)` to report a failed operation. Use `Mod.timer.cancelAll()`
when every timer belonging to this mod should stop. To cancel one timer, keep its handle.

## Ownership-aware scheduling

| Call | Behaviour |
|---|---|
| `Mod.gameThread(fn, opts?)` | Run `fn` on the game thread, cancelled on mod reload/disable (or on `battleEnd` if `opts.scope == "battle"`). |
| `Mod.delay(seconds, fn, opts?)` | Run `fn` on the game thread after `seconds`, cancelling on reload and applicable `battleEnd` (pass `{ scope = "mod" }` to survive battle end). |
| `Mod.nextTick(fn, opts?)` | Run `fn` on the next game-thread tick, cancelling on reload and applicable `battleEnd`. |

## Pure Lua helpers

These functions work without a running game.

| Call | Behaviour |
|---|---|
| `Mod.util.keys(t)`, `Mod.util.values(t)` | Collect keys or values into a list. Iteration order is unspecified. |
| `Mod.util.contains(t, value)` | Test whether a table contains the given value. |
| `Mod.util.deepCopy(t)` | Copy nested table data. |
| `Mod.util.merge(base, over)` | Return a new table with overrides merged recursively. |
| `Mod.util.round(x, decimals)` | Round a number to the requested precision. |
| `Mod.util.lerp(a, b, t)` | Calculate `a + (b - a) * t`. |
| `Mod.util.trim(s)` | Remove leading and trailing whitespace. |
| `Mod.util.startsWith(s, prefix)`, `Mod.util.endsWith(s, suffix)` | Test literal prefixes or suffixes. |
| `Mod.util.split(s, sep)` | Split at a literal separator, preserving empty fields. |
| `Mod.util.format(fmt, ...)` | Format a string. If formatting fails, join the arguments with spaces. |
| `Mod.util.json.array(t)` | Mark a Lua table as a JSON array, including an empty array. |
| `Mod.util.json.encode(value, pretty)`, `Mod.util.json.decode(text)` | Convert between Lua values and JSON text. |

```lua
-- run
local fields = Mod.util.split("ice,,lime", ",")
assert(#fields == 3 and fields[2] == "")
local encoded = assert(Mod.util.json.encode(Mod.util.json.array(fields)))
assert(Mod.util.json.decode(encoded)[3] == "lime")
```

## Loading definitions and looking up game data

| Call | Behaviour |
|---|---|
| `Mod.game.drinks.addFromFile(path)`, `Mod.game.tricks.addFromFile(path)` | Register definitions from a mod-relative file. The defaults are `drinks.json` and `cards.json`. The return value counts successful registrations. |
| `Mod.game.drinks.list()`, `Mod.game.tricks.list()` | List drink or trick information from loaded assets. Results depend on game readiness. |
| `Mod.game.drinks.unlock(id)` | Request an unlock through player progress. Returns false if the drink or progress subsystem is unavailable. This changes game progress. |
| `Mod.game.ruleNames()` | List sorted base rule names. |
| `Mod.game.rules.clear(name)` | Remove a stored override. This does not undo effects already applied. |
| `Mod.trophies.get(id)` | Look up one mod trophy, or return nil for an unknown ID. |

## Mod metadata fields

`Mod.name` is the display name from `mod.json`; `Mod.dir` is the mod folder relative to the
game's working directory (ending in `/`); `Mod.loadStage` is `"ready"` by default or `"early"`
when the manifest requests early startup.

## Run lifecycle internals

The loader normally manages these methods. For routine storage use `Mod.run.get`, `Mod.run.set`
and `Mod.run.onReset`. Calling lifecycle methods manually can clear data or detach observers.

- `Mod.run.load()` returns the backing record. Treat it as read-only.
- `Mod.run.track(state)` updates the recorded level and round for an existing run.
- `Mod.run.onGameStart(state)` handles a start observation and can reset the store when a new run begins.
- `Mod.run.close()` detaches lifecycle subscriptions and clears reset handlers.
- `Mod.run.handlers` is the internal reset-handler list managed by `Mod.run.onReset` and `Mod.run.close`.
