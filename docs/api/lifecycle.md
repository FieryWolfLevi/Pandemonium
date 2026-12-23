# Run lifecycle

PandemoniumAPI detects run boundaries once per game process and shares the result with `Mod.run`,
`Mod.route` and `Mod.endings`. There is no `Mod.lifecycle` field to call: subscribe through those
modules instead, so twenty mods still cause only one set of engine hooks.

## Boundaries

| Boundary | Detection | Effect |
|---|---|---|
| New game | Title screen **New Game** handler, the `SYS_NEWGAME` dialogue flow, or a battle start at level 1 / round 0 | `Mod.run` starts a new run (`reason = "newGame"`), run-persisted routes reset |
| Game over with 0 lives | `GA_MainGameState_GameOver` activation, lives read from the player progress subsystem | `Mod.run` starts a new run (`reason = "perdition"`), run-persisted routes reset |
| Any ending | `GA_MainGameState_Ending*` ability or `WB_Ending*` widget (same observer as `Mod.endings`) | `Mod.endings` handlers fire; `Mod.run` starts a new run (`reason = "ending"` or `"perdition"` for `END_000`), run-persisted routes reset |

A `GameOver` and the `END_000` ending that follows it describe the same boundary. The specific events
both fire, but the run is reset only once.

## `Mod.run.onReset`

```lua
Mod.run.onReset(function(ctx)
    -- ctx.id, ctx.previousId, ctx.started
    -- ctx.reason: "newGame" | "perdition" | "ending"
    -- ctx.endingId: "END_NNN" for endings (nil otherwise)
    Mod.log("new run %s (%s)", ctx.id, ctx.reason)
end)
```

The first run of a session is adopted, not reset. See [souls and economy](souls_economy.md) for the
full `Mod.run` API.

The shared detector's event names are `newGame`, `gameOver`, `ending` and `runReset`.
Mods normally observe the matching high-level callbacks: `Mod.run.onReset`, `Mod.route.clearRun`
and `Mod.endings.on("ending", fn)`. A `gameOver` boundary with zero lives and the `END_000`
ending that follows it are coalesced into one run reset.

## Routes and endings

`Mod.route.clearRun()` is called automatically on every boundary above; `"save"` routes are untouched.
`Mod.endings.on("ending", fn)` receives the ending id and `{id, className, object}` once per ending
state. See [routes](route.md) and [endings](endings.md).

## Coin sources

The same module that knows about the rabbit and soul interactions tags the next `AddCoin`, so
`Mod.game.on("coinsChanged", fn(delta, total, source))` can report `"bunny"` and `"soul purchase"`.
The two events `"bunny"` and `"soulAcquired"` fire first; see
[battle phases and status events](game_phases.md).

## Limits

All engine paths involved are experimental and fail soft. If a game update renames a title button, the
`SYS_NEWGAME` line, a state ability or a search object, that source simply stops firing; the level
1 / round 0 battle start remains as the last-resort new-game detector. Use `Mod.run.reset()` in your
own ending code if you need a guaranteed reset for a custom flow.
