# Progression counters (`Mod.counters`)

`Mod.counters` stores named numeric counters in `Mod.data` so progression survives restarts. Counters
can be `"forever"` (default) or `"run"` (automatically reset whenever `Mod.run` starts a new run),
support `min`/`max` clamping, one-shot thresholds (`onReach`), and direct binding to `Mod.trophies`.

## Quick start

```lua
Mod.counters.define("drinks_served", { scope = "forever", min = 0 })
Mod.counters.define("run_wins", { scope = "run", initial = 0 })

Mod.counters.onReach("drinks_served", 10, function(value, name, threshold)
    Mod.ui.toast("Served 10 drinks!")
end)

Mod.counters.add("drinks_served", 1)
```

## API

| Call | Description |
|---|---|
| `Mod.counters.define(name, opts?)` | Defines a counter (`{ scope = "forever"\|"run", initial = 0, min?, max? }`). Re-defining with identical options is idempotent. |
| `Mod.counters.get(name)` | Returns the current numeric value. |
| `Mod.counters.set(name, value)` | Sets and clamps the value, persisting to `Mod.data` and firing watchers on change. |
| `Mod.counters.add(name, amount?)` | Adds `amount` (default `1`) to the counter. |
| `Mod.counters.max(name, value)` | Raises the counter to `value` only if `value` is greater than the current value. |
| `Mod.counters.reset(name)` | Resets the counter to its initial value and clears fired thresholds. |
| `Mod.counters.resetRun()` | Resets every counter with `scope = "run"`. Called automatically on `Mod.run.onReset`. |
| `Mod.counters.onReach(name, threshold, fn)` | Fires `fn(value, name, threshold)` once when the counter reaches `threshold`. Returns `{ cancel }`. |
| `Mod.counters.onChange(fn)` | Subscribes `fn(name, newValue, oldValue)` to counter updates. Returns an unsubscribe function. |
| `Mod.counters.has(name)` | Returns `true` if the counter is defined. |
| `Mod.counters.list()` | Returns `{ { name, value, scope, min, max }, ... }` in definition order. |
