# Minigames (`Mod.game.minigames`)

`Mod.game.minigames` provides speed, forced-outcome, event, and AI glass-selection hooks for the Heaven or Hell coin-flip minigame and trick glass-selection abilities. All tokens and subscriptions are automatically cleaned up when the mod is disabled or reloaded.

## Heaven or Hell Controls

```lua
local hh = Mod.game.minigames.heavenOrHell()

-- Slow down or speed up the coin-flip animation (default ranks: 100 / 50 / 25 / 10):
local spd = hh.setSpeed(25)

-- Force the coin-flip outcome ("front"|"water"|true or "back"|"hell"|false, or a callback):
local out = hh.setOutcome("hell")

-- Listen for coin-flip resolutions:
local offFlip = hh.onCoinFlip(function(ev)
    Mod.log("Coin flip: side=%s drink=%s forced=%s", ev.side, ev.drink, tostring(ev.forced))
end)
```

You can also call `Mod.game.minigames.setSpeed`, `Mod.game.minigames.speed`, `Mod.game.minigames.setOutcome`, `Mod.game.minigames.outcome`, `Mod.game.minigames.onCoinFlip`, `Mod.game.minigames.onGlassPick`, and `Mod.game.minigames.state` directly on `Mod.game.minigames`, or pass `{ speed = ..., outcome = ..., onCoinFlip = ..., onGlassPick = ... }` to `Mod.game.minigames.heavenOrHell(opts)`.

`state()` returns `{ speed, outcome, outcomeForced, lastFlip }`. `outcome` is
`"water"`/`"hell"` for a forced boolean result, the callback itself for a
function rule, and `nil` when nothing is forced. The handle returned by
`heavenOrHell(opts)` also has `clear()`, which removes the speed/outcome rules
that helper created.

## Glass-Selection AI Hooks (`onGlassPick`)

- `Mod.game.minigames.onGlassPick(kindOrFn, [fn])` — intercepts `OnSelected` / `OnSelectedGlass` on trick glass-selection abilities (`"coinflip"`, `"checkAlcohol"`, `"removeGlass"`, `"multiplyAlcohol"`, or `"all"`). Return a replacement glass object to override the selection, or `nil` to keep the original.

```lua
local offPick = Mod.game.minigames.onGlassPick("coinflip", function(glass, ctx)
    Mod.log("Coinflip glass pick (%s)", ctx.kind)
    return glass
end)
```
