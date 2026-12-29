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

## Screen layers, credits and cut-ins

The storytelling wrappers extend `Mod.cutscene` and also appear as `Mod.ui.screenImage`, `Mod.ui.fade`,
`Mod.ui.flash`, `Mod.ui.flipbook` and `Mod.ui.staffRoll`. They wrap the native
`BCS_ChobiScreenImageSubsystem`, `BCS_ChobiScreenEffectSubsystem`, `BCS_ChobiScreenFadeSubsystem`,
`BCS_ChobiScreenFlashSubsystem`, `BCS_ChobiFullscreenFlipbookSubsystem`, `BCS_ChobiStaffRollSubsystem`,
`BCS_TrickMovieFadeSubsystem` and `BCS_ChobiCommand_PlayFamTrickCutIn`. Every call fails soft with
`nil, err` when its subsystem, widget class, texture or data asset is unavailable.

```lua
-- a screen-layer image over the game (fades in, then out after 4 seconds)
local image = Mod.cutscene.screenImage({
    image = "art/story_card.png",
    opacity = 0.9,
    fadeIn = 0.3,
    fadeOut = 0.5,
    seconds = 4,
})

-- fade to black and hold until you stop it; a fade to 0 removes itself
local black = Mod.cutscene.fade({ from = 0, to = 1, seconds = 0.5, color = "black" })
-- later: black:stop("done")  -- removes the overlay and restores the previous effect layer

-- a short white flash that auto-dismisses (the Mod.ui.fade and Mod.ui.flash aliases are identical)
Mod.cutscene.flash({ color = "#ffffff", opacity = 0.7, seconds = 0.2 })

-- a full-screen CG flipbook made of frame images, looping until stopped
local cg = Mod.cutscene.flipbook({
    frames = { "art/cg_01.png", "art/cg_02.png", "art/cg_03.png" },
    fps = 12,
    loop = true,
    fadeIn = 0.2,
})
-- later: cg:stop()

-- native roll credits using a BCS_StaffRollDataAsset (DA_StaffRoll by default)
local credits = Mod.cutscene.staffRoll({ data = "/Game/Bacchus/EventScript/StaffRoll/DA_StaffRoll" })
```

`Mod.cutscene.cutIn(opts)` (also `Mod.cutscene.playFamTrickCutIn(opts)`) triggers a trick cut-in. It calls
`BCS_TrickMovieFadeSubsystem:RequestTrickMovieFadeIn(context, reason)`, plays the supplied frame list
through an owned overlay and calls `CollapseWidgetWhenBlack` when it finishes or is stopped. Pass
`table = row` (or `command = existingCommand`) to run a `BCS_ChobiCommand_PlayFamTrickCutIn` through a
temporary ChobiScript; omitting it plays the frame overlay and native fade only.

```lua
local cut = Mod.cutscene.cutIn({
    frames = { "art/cutin_01.png", "art/cutin_02.png" },
    fps = 24,
    seconds = 1.2,
    reason = "my_cutin",
    collapse = true,
    onComplete = function(completed, reason)
        Mod.log("cut-in complete=%s reason=%s", tostring(completed), tostring(reason))
    end,
})
```

All handles expose `:stop(reason?)` (aliases `:skip()` and `:interrupt()`), `:isActive()`,
`:onComplete(fn)` and `:onInterrupt(fn)`. Completion/interruption callbacks fire at most once.
Starting another handle does not remove an independent overlay; stopping a handle only restores a
subsystem's `ActiveWidget` when it still points at that handle's widget, so a newer owner is preserved.
`Mod.cutscene.collapseWhenBlack([widget])` calls the native collapse for a widget or the active cut-in.
`Mod.cutscene.stopAll(reason?)` stops this mod's owned screen layers and cut-ins and returns the count;
lip-sync and voice-effect handles are stopped separately with `Mod.dialogue.stopLipSync()` and the
voice-effect handle's `:stop()`.

Every layer is also registered with the loader's per-mod cleanup list: disabling the mod during
playback removes its overlays, cancels its timers, calls the native collapse and restores the previous
`ActiveWidget` values (the A5 restore path). The handle stops reporting active and a second stop is a no-op.
