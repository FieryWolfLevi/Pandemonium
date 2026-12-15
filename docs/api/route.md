# Mod.route

A small pure-Lua state machine for multi-step content: three paintings, three room visits, a scavenger
hunt, a dialogue chain. It keeps track of one current step and fires a callback when the route is done.

## Quick start

```lua
local paintings = Mod.route.new("paintings", { "bar", "bedroom", "cellar" }, { persist = "save" })

paintings:onComplete(function()
    Mod.trophies.unlock("triptych")
end)

-- when the player looks at the first painting
if paintings:is("bar") then
    paintings:advance("bedroom")
end
```

## API

`Mod.route.new(id, steps, opts?)` creates (or returns) a route and returns a handle. `steps` is a
non-empty array of unique step names. `id` is local to your mod. `opts.persist` is `"run"` (default) or
`"save"`; the options table may also be passed as the string `"save"`.

| Handle | |
|---|---|
| `handle.id`, `handle.steps`, `handle.persist` | route metadata (`steps` is a copy) |
| `handle.current()` | the current step, or `nil` when complete |
| `handle.next()` | the next step, or `nil` on the last step / when complete |
| `handle.is(step)` | `true` when `step` is current |
| `handle.isComplete()` | `true` after advancing past the last step |
| `handle.progress()` | `{index, total, current, complete}` |
| `handle.advance(step?)` | advances; returns `true, newCurrent` (newCurrent is `nil` on completion) or `false, err` |
| `handle.reset()` | back to the first step; completion callbacks stay installed |
| `handle.onComplete(fn)` | `fn` runs each time the route completes; returns an `off()` function. If the route is already complete, `fn` runs immediately |
| `Mod.route.get(id)` | the handle for an id, or `nil` |
| `Mod.route.clearRun()` | clears every `"run"` route of your mod; returns how many in-memory entries were cleared. `"save"` routes are untouched. Called automatically on every new game, zero-lives game over and ending |

Both `handle:advance()` (colon) and `handle.advance()` (dot) work.

### `advance` forms

- `advance()` moves to the next step.
- `advance("currentStep")` moves to the next step only when `"currentStep"` is current (guard form).
- `advance("nextStep")` moves when `"nextStep"` is the next step (target form).

Anything else returns `false, err` and does not change the route, which makes callbacks safe against
double fires and out-of-order interactions.

## Persistence

- `persist = "run"` keeps state in memory for this game process (scene changes and menus do not reset
  it). It does not survive a game restart; it is cleared automatically when a new playthrough begins
  (new game, zero-lives game over, any ending). `Mod.route.clearRun()` is available for a manual reset
  (for example from an ending handler).
- `persist = "save"` stores `{current, complete, at}` in `Mod.data`, so it survives restarts. If the
  mod changes its step list and the saved step no longer exists, the route logs a warning and starts
  over at the first step.

## Notes

- Routes are per mod and per route id; calling `new` twice with the same id returns the same handle.
- `onComplete` callbacks are pcall-isolated and attributed to your mod.
- `reset()` does not remove callbacks and does not unlock anything by itself.
- If `Mod.data` is unavailable, a `"save"` route logs a warning and falls back to `"run"`.

## Multi-Room Routes

Steps passed to `Mod.route.new(id, steps, opts)` may be either step name strings or descriptor tables `{ name, room, interactable, onEnter }`:

- `route.room()`: Returns the current step's target room, if defined.
- `route.stepInfo(step?)`: Returns `{ name, room, interactable }` for the given step (or the current step).
- `route.bindWorld(worldApi?)`: Subscribes to `Mod.world.onEnterRoom` and invokes the current step's `onEnter(room, info, route)` when entering its target room.
