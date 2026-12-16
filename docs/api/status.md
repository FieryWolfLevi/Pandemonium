# Status effects (`Mod.status`)

`Mod.status` lets a mod apply, stack, query, and expire status effects on targets such as `"player"` or `"fam"` (or any custom target string). All active statuses and their lifecycle hooks are owned by the mod   and removed cleanly when the mod is disabled or unloaded.

| Call | Purpose |
|---|---|
| `Mod.status.apply(opts)` | apply or stack a status effect; returns a `StatusHandle` |
| `Mod.status.get(id, target?)` | look up an active status on `target` (default `"player"`) |
| `Mod.status.has(id, target?)` | test whether `id` is active on `target` |
| `Mod.status.stacks(id, target?)` | current stack count (0 if inactive) |
| `Mod.status.list(target?)` | list active status handles (all targets if omitted) |
| `Mod.status.remove(id, target?, reason?)` | remove matching status(es); calls `onExpire(status, reason)` with the supplied reason (default `"removed"`) |
| `Mod.status.clear(target?, reason?)` | remove all statuses on `target` (or all targets) |
| `Mod.status.tickTurn(n?)` | manually advance turn counters by `n` (default 1) |

## Stacking policies

Pass `stacking` in `Mod.status.apply(opts)`:

- `"stack"` (default): adds `stacks` to the existing instance (clamped to `maxStacks`), refreshes duration unless `refreshDuration = false`, and calls `onStack(status, delta, prevStacks)`.
- `"refresh"`: keeps `math.max(current, stacks)` and refreshes duration.
- `"replace"`: replaces `stacks` and `data`, and refreshes duration.
- `"ignore"`: leaves an already-active status untouched and returns the existing handle.
- `"independent"`: creates a separate instance even if `id` is already active on `target`.

## Expiry semantics

Pass `expires` and/or `turns` / `seconds`:

- `"battle"` (default): expires when `battleEnd` or `runReset` fires (and when `turns` reaches 0).
- `"turn"`: expires at the end of the turn (defaults to `turns = 1`). `Mod.status` automatically subscribes to `turnStart` when `Mod.game` is available.
- `"run"`: persists across battles and expires on `runReset`.
- `"manual"`: stays active until `:remove()`, `:cancel()`, `Mod.status.remove()`, or mod teardown.
- `"time"`: default when only `seconds` is supplied; expires after `seconds` via `Mod.delay` (or clock check).

```lua
local h = Mod.status.apply{
    id = "tipsy_shield",
    target = "player",
    stacks = 2,
    maxStacks = 5,
    turns = 3,
    expires = "battle",
    onApply = function(s) Mod.log("Applied %s x%d", s.id, s.stacks) end,
    onExpire = function(s, reason) Mod.log("Expired %s (%s)", s.id, reason) end,
}
```
