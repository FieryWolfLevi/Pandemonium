# On-Demand Cutscenes (`Mod.cutscene`)

`Mod.cutscene` plays on-demand cutscenes (video files, `LevelSequence` assets, `EventScript` assets, step lists, or custom runner functions) with single-shot completion callbacks and safe interruption handling.

## Playing a cutscene

```lua
local handle, err = Mod.cutscene.play({
    steps = {
        { subtitle = "The lights dim...", wait = 1.5 },
        { subtitle = "A toast to hell.", wait = 1.5 },
    },
    hideHud = true,
    skippable = true,
    onComplete = function(completed, reason)
        Mod.log("Cutscene finished: completed=%s reason=%s", tostring(completed), tostring(reason))
    end,
})
```

### Supported sources

- **Video file** (`.mp4`, `.wmv`, `.mov`, `.webm`, `.mkv` in the mod folder): opens via UE `MediaPlayer` and listens to `OnEndReached` / `OnMediaOpenFailed`.
- **`LevelSequence`** (`/Game/...` path or object): plays via `LevelSequencePlayer:CreateLevelSequencePlayer` and listens to `OnFinished` / `OnStop`.
- **`EventScript`** (`/Game/...` path or object): runs via `BCS_EventScriptSubsystem:ExecuteEventScript` and polls `IsAnyScriptRunning()`.
- **Steps array**: list of `{ say?, subtitle?, wait?, fn? }` entries executed sequentially.
- **Custom runner**: `function(ctx)` with `ctx.finish()`, `ctx.isCancelled()`, and `ctx.wait(sec, fn)`.

## Safe interruption and cleanup

- `handle:stop(reason?)` / `handle:skip()` / `handle:interrupt(reason?)` or `Mod.cutscene.stop(reason?)` safely stops playback, restores HUD visibility and pause state, unbinds skip keys, and fires `onInterrupt(reason)` + `onComplete(false, reason)` **at most once**.
- `Mod.cutscene.isPlaying()` returns `true` while a cutscene is active; `Mod.cutscene.current()` returns the active handle.
- Starting a new cutscene while one is active safely interrupts the previous one with `"superseded"`.
- Disabling or unloading the mod automatically interrupts any active cutscene with `"modDisabled"`, restoring all game state.
