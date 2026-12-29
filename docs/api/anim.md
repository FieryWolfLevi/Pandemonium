# Animation montages

`Mod.anim` provides a small wrapper around Unreal's `UAnimInstance:Montage_Play` and
`UAnimInstance:Montage_Stop`. It applies to skeletal animation montages, not the game's
Femme/player `.mp4` animations (use `Mod.media` for those).

> **Note:** this game's Bar and Battle scenes use pre-rendered `.mp4` `MediaPlayer`
> movies rather than skeletal `AnimInstance` / `AnimMontage` instances. In those scenes
> `FindAllOf("AnimInstance")` returns `0` (and there are no live montages to play) unless
> a mod spawns a skeletal mesh first. Use `Mod.media` to replace or control the Bar/Battle
> videos.

```lua
local instance = Mod.find("AnimInstance") -- choose the intended live component explicitly
local montage = Mod.findByName("AM_Example") -- or pass a full cooked object path
local playback, err = Mod.anim.play(instance, montage, { rate = 1, blendOut = 0.2 })
if not playback then Mod.log.warn("Montage did not start: %s", err) end

-- Stop this playback early:
if playback then playback:stop() end

-- Or stop a particular montage / all montages on the instance:
Mod.anim.stop(instance, montage, 0.2)
Mod.anim.stop(instance) -- Montage_Stop's null montage default stops all montages
```

`instance` must be a valid live `UAnimInstance`. `montage` must be a valid
`UAnimMontage`, or a full cooked object path such as
`/Game/Characters/Example/AM_Example.AM_Example`. A path is resolved with
`StaticFindObject`, so its object must already be loaded; this call does not load pak
content. `rate` defaults to 1 and must be positive. The return value from `Montage_Play`
is exposed as `playback.duration`; a failed or zero-length start returns `nil, error`.

Playback handles support `:stop(blendOut?)`. `Mod.anim.stop(instance, montage?, blendOut?)`
calls `Montage_Stop`; omitting the montage uses Unreal's null-montage default. A blend
out defaults to 0.2 seconds. Every playback started through this API is stopped with its
configured blend out when the owning mod is disabled, if its AnimInstance is still valid.
If `Montage_Stop` throws or rejects the stop, the failure is propagated to the caller and
to mod cleanup instead of being treated as success; the montage remains tracked so a later
stop can retry it. A stopped montage whose play-rate restore cannot be verified is also
reported as a failure and kept in the speed controller's bounded pending queue.


`Mod.anim.apiVersion` returns the loader's mod API semver, the same string as `Mod.apiVersion`.
This slice does not provide completion callbacks, montage chaining, actor discovery,
game-specific turn control, or validation in a running game. Unreal function names and
parameter behavior should be confirmed in-game before a mod depends on them.

## Montage Chaining and Post-Match Transitions

- `Mod.anim.chain(instance, steps, opts?)`: Plays a sequence of montages (`steps` = array of montage objects/paths or `{ montage, rate, blendOut, delay, onStart, onComplete }`). Returns a chain handle with `stop(blendOut)`, `interrupt(nextMontage?, opts?)`, `isPlaying()`, `currentIndex()`, and `currentMontage()`. All timers and montages are cleaned up on mod disable/reload or `Mod.anim.stopAll()`.
- `Mod.anim.onPostMatch(fn)`: Subscribes to post-match transitions and returns an unsubscribe function.
- `Mod.anim.playAfterMatch(instance, montageOrSteps, opts?)`: Plays a single montage or montage chain when a post-match transition occurs (`opts.once` defaults to `true`).

## Playback Rate Scaling (`setPlayRate`)

- `Mod.anim.setPlayRate(multiplier, [opts])` — alias of `Mod.battle.setSpeed` that shares the same speed controller, token semantics and `0.25..4.0` clamp. It scales battle playback components and any montage tracked through `Mod.anim.play`; `clear()` and owning-mod disable restore the exact pre-existing play rate.
- Montages started with `Mod.anim.play` record their requested `rate`; while a speed token is active their `Montage_SetPlayRate` is scaled from that baseline, and stopping the playback or disabling the owning mod restores the requested baseline. UI widget animations and audio stay at their normal timing because global `WorldSettings.TimeDilation` is not touched.
- Disabled mods cannot start new playback or call `Mod.anim.stop`/`Mod.anim.setPlayRate`; those calls return `nil`/`false` with `"mod is disabled"` before touching a montage or speed target. Retained playback handles also reject `:stop` after disable.

```lua
local rate = Mod.anim.setPlayRate(2.0)
local playback = Mod.anim.play(instance, montage, { rate = 1.0 })
if playback then
    rate:set(1.5)       -- tracked montage follows the new multiplier
    playback:stop()     -- restores the montage's requested baseline
end
if rate then rate:clear() end
```
