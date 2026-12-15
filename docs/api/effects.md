# Shared effects (`Mod.effects`)

`Mod.effects` lets one mod define an effect once under `"<modId>:<name>"` and lets any other mod
apply, inspect, stack, or remove it on any target (a `UObject`, table, or string key). When the
owning mod is disabled, all live instances of its effects run their `remove` callback and are
unregistered automatically.

## Quick start

```lua
-- Mod "FirePack" defines a reusable effect:
Mod.effects.define("burn", {
    stacking = "stack",
    maxStacks = 5,
    duration = 5000,
    apply = function(ctx)
        Mod.log("burn stacks=%d on %s", ctx.stacks, Mod.effects.describe(ctx.target))
    end,
    remove = function(ctx)
        Mod.log("burn ended (%s)", ctx.reason)
    end,
})

-- Another mod applies it by full id:
local handle = Mod.effects.apply("FirePack:burn", "player", { stacks = 2 })
```

## API

| Call | Description |
|---|---|
| `Mod.effects.define(name, def)` | Registers `"<modId>:<name>"` with `{ apply, remove?, stacking?, maxStacks?, duration?, name? }`. `stacking` is `"refresh"` (default), `"stack"`, `"replace"`, or `"ignore"`. |
| `Mod.effects.apply(effectId, target, opts?)` | Applies an effect (`"Owner:name"` or bare `"name"` for own effects). Returns `{ id, stacks, expiresIn, remove, isActive }` or `nil, err`. |
| `Mod.effects.remove(effectId, target)` | Removes one effect instance from `target`. |
| `Mod.effects.clear(target)` | Removes all effects from `target` and returns the count removed. |
| `Mod.effects.has(effectId, target)` | Returns `true` if the effect is active on `target`. |
| `Mod.effects.stacks(effectId, target)` | Returns the current stack count (or `0`). |
| `Mod.effects.active(target)` | Returns all active effect snapshots on `target` in apply order. |
| `Mod.effects.list()` | Lists all registered effects across all mods. |
| `Mod.effects.exists(effectId)` | Returns `true` if the effect id is registered. |
| `Mod.effects.count()` | Returns the total number of active instances across all mods. |
| `Mod.effects.on(event, fn)` | Subscribes to `"applied"`, `"removed"`, `"expired"`, or `"*"`. Returns an unsubscribe function. |
| `Mod.effects.describe(target)` | Formats a readable label for a target (`UObject` full name or string). |
