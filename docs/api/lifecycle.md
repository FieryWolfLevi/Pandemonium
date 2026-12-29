# Run lifecycle

Runnable example: [RunTracker](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/RunTracker).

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
both fire, but the run is reset only once. That relationship is identified by the consumed
GameOver/ending boundary and the readable run position, not by elapsed time: a late `END_000` still
coalesces with its GameOver, while an ending observed before an accepted New Game is stale and cannot
reset the newer run. A different accepted ending in between (for example `END_040`) or an `END_000`
at a changed readable position ends that pairing, so a later `END_000` is its own boundary and resets.

Distinct boundaries are never suppressed by a fixed timer. Repeating the same title signal or a
duplicate GameOver/ending delivery for the same readable position and run epoch is ignored (later
run writes stay intact); a changed level/round/lives position, a new accepted New Game, a distinct
ending id or an already-consumed New Game start produces a new reset even at the same clock. Missing
or unreadable progress state cannot prove a changed identity, so it fails safe without inventing a
reset or losing a later write: an unconsumed title acceptance stays coalesced until an actual start
consumes it, a GameOver or ending consumed at a readable position keeps deduping a later
missing/unreadable state for the same run epoch, and missing state from the start keeps the
consumed-signal dedup (the first boundary is accepted, a duplicate is not). Unreadable
lives still never invent a GameOver reset. An unavailable clock only omits timing metadata; it does
not suppress or delay boundaries. An accepted ending or GameOver supersedes an unconsumed title
acceptance, so a later New Game still resets. Stopping/reloading the detector discards
pending/consumed identities so the first boundary after reload is accepted again, and persistent
(non-run) data is untouched.
Endings delivered after a newer run epoch carry `info.stale = true` on the shared lifecycle `"ending"`
event payload; their specific ending event still fires, but they do not reset the current run. Public
`Mod.endings.on("ending", fn)` handlers receive the filtered `{ id, className, object }` payload (plus
`custom = true` for custom endings) and do not include `stale`.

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

## Lifecycle events

The shared detector emits `"newGame"`, `"gameOver"`, `"ending"` and `"runReset"` to `Mod.onReset` subscribers and to the lifecycle bus. `Mod.endings.on` observes `"ending"`; the standalone `"gameOver"` payload is available when the zero-lives boundary is reached.
