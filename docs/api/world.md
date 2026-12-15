# World, FX and console API

`api/world.lua` adds three members to every mod:

| Member | Purpose |
|---|---|
| `Mod.world` | player movement, teleport, camera, HUD, zone and interaction events |
| `Mod.fx` | drunk post-processing and custom camera post-processing |
| `Mod.console` | run an Unreal console command |

Everything is best-effort and fail-soft: a missing engine class or a command the shipping build
refuses returns `false, err` (or `nil, err`) and writes a warning once instead of throwing into
the game. Changes are restored when the mod is disabled; `Mod.fx.reset()` restores the visuals.

## Mod.world

### Explicit light and fog components

`Mod.world.light(component, values)` and `Mod.world.fog(component, values)` operate only on the
valid component object passed by the mod. They do not search actors or infer a zone. The component
and required readable property/setter are checked before any field is changed. Each original value
is retained and restored when the mod is disabled; repeated updates by the same mod retain the
first original value.

If another mod already controls the same component field, the call returns `false, err` and makes
no change. Ownership is released after restoration. When `ExecuteInGameThread` is available, target
checks, writes, and cleanup restoration are dispatched through it; an asynchronously queued call
returns `true, "scheduled on game thread"` before the engine applies it.

```lua
Mod.world.light(myLightComponent, { intensity = 1200 })
Mod.world.fog(myFogComponent, { density = 0.02, startDistance = 250 })
```

Light uses Unreal's `ULightComponent:SetIntensity(float)`. Fog uses
`UExponentialHeightFogComponent:SetFogDensity(float)` and `SetStartDistance(float)`, with
`FogDensity` and `StartDistance` as the capability/readback properties. These engine APIs are
documented by Epic, but live behavior and the Lua binding's compatibility with the game's build
have not been tested in the game. No game-specific light/fog actor has been identified. See Epic's
[ULightComponent API](https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/Engine/ULightComponent?application_version=5.8)
and [UExponentialHeightFogComponent API](https://dev.epicgames.com/documentation/unreal-engine/API/Runtime/Engine/UExponentialHeightFogComponent?application_version=5.8).

| Call | Purpose |
|---|---|
| `Mod.world.player()` | the player pawn (`nil` outside a level) |
| `Mod.world.setTimeScale(scale)` | global game speed (`GameplayStatics:SetGlobalTimeDilation`); clamped to `0.01..20` |
| `Mod.world.setWalkSpeed(speed)` | `CharacterMovement.MaxWalkSpeed` of the player pawn |
| `Mod.world.teleport(x, y, z)` | moves the player pawn with `K2_SetActorLocation` |
| `Mod.world.location()` | `{x=, y=, z=}` of the player pawn, or `nil` |
| `Mod.world.freeCamera(on)` | best-effort free camera (spectator pawn, then debug camera) |
| `Mod.world.hud(visible)` | hides or restores the main gameplay widgets (`WB_MainGame*`, `WB_HUD*`, ...) |
| `Mod.world.zone()` | `"bar"`, `"restroom"`, `"femmeRoom"`, `"battle"` or `"unknown"` |
| `Mod.world.on("interact", fn)` | called with a point id such as `"DoorToBar"`; return `false` to ask for cancellation |

### Examples

```lua
-- slow motion while a key is held (pair it with a second bind that restores 1.0)
Mod.keys.bind("F6", function() Mod.world.setTimeScale(0.3) end)
Mod.keys.bind("F7", function() Mod.world.setTimeScale(1.0) end)

-- go behind the bar
Mod.world.teleport(1200, -340, 95)
local p = Mod.world.location()
Mod.log("at %.0f %.0f %.0f", p.x, p.y, p.z)

-- react to door and mirror interactions
local off = Mod.world.on("interact", function(pointId)
    Mod.log("used %s in zone %s", pointId, Mod.world.zone())
    if pointId == "DoorToBar" then
        return false -- the game should not run the normal door script
    end
end)
-- later: off()
```

## Mod.fx

### Drunk effect

`Mod.fx.drunk(level)` uses the game's drunk post-process (`BP_DrunkEffectPostProcess`,
`MI_PostProcess_Drunk_00..04`). `level` is `0..4`; `Mod.fx.drunk(false)` turns it off.

```lua
Mod.fx.drunk(3)     -- strong drunk look
Mod.fx.drunk(false) -- sober / off
```

The module looks for a readable level property on the drunk actor or ability, the live
`WeightedBlendables` materials, and matching material scalar parameters. If the running game
build uses different names, the call returns `false, err` and the log says which part was not
found.

### Custom post-processing

`Mod.fx.postProcess(values)` writes the active camera's `PostProcessSettings` and turns on the
matching `bOverride_*` flag.

| Key | Setting | Range |
|---|---|---|
| `vignette` | `VignetteIntensity` | 0..10 |
| `grain` | `FilmGrainIntensity` | 0..10 |
| `chromaticAberration` | `SceneFringeIntensity` | 0..10 |
| `motionBlur` | `MotionBlurAmount` | 0..1 |
| `bloom` | `BloomIntensity` | 0..50 |

Pass `false` for one field to put that field back the way it was before the mod changed it.
`Mod.fx.motionBlur(true)` is a named shortcut for amount `1`; pass a number from `0` to `1`
for a specific amount, or `false` to restore the previous motion-blur setting. It uses the same
per-field ownership and restore behavior as `postProcess`.

```lua
Mod.fx.postProcess({ vignette = 1.2, grain = 0.15, chromaticAberration = 0.5 })
-- later
Mod.fx.postProcess({ vignette = false }) -- clear only the vignette
Mod.fx.motionBlur(false)                 -- restore motion blur only
Mod.fx.reset()                           -- restore every change this mod made
```

There is no `Mod.fx.screenSmoke` control: the available exported data and current API audit do
not identify an independent bar-smoke actor, material parameter, or tested hook. Generic fog,
smoke, and post-process controls are not used as substitutes.

## Mod.console

`Mod.console(cmd)` runs a command through `KismetSystemLibrary:ExecuteConsoleCommand`.

```lua
Mod.console("stat fps")
Mod.console("r.ScreenPercentage 80")
```

Shipping builds may ignore some (or all) console commands. The call returns `true` when the
engine accepted it; a refused command is a game-side limitation, not a Lua error.

## Room entry events

`Mod.world.onEnterRoom(fn)` (or `Mod.world.on("enterRoom", fn)`) fires whenever the active room/zone changes:

```lua
local off = Mod.world.onEnterRoom(function(room, info)
    Mod.log("Entered room %s (zone=%s, source=%s)", room, info.zone, info.source)
end)
```

`room` is the resolved zone or level name (`"bar"`, `"restroom"`, `"femmeRoom"`, `"battle"`, or the UE level name).
`info` contains `{ room, zone, level, previous, source }`. The returned function unsubscribes (and is automatically
cleaned up when the mod is disabled).

## Restore and life cycle

- Disabling a mod restores its time scale, walk speed, HUD visibility, free camera and FX changes.
- `Mod.fx.reset()` restores only post-processing and the drunk effect.
- Interaction subscriptions and hooks stay registered while the mod is disabled but their
  callbacks are silenced, like every other `Mod.hook` in this API.

## Best-effort notes

Camera, HUD, zone and interaction lookups depend on names that can change between game builds.
They always return a result or `false, err`, never throw. If a helper is silent on your build,
set `"debug": true` in `<Win64>/PandemoniumLoader/config/state.json` and check the loader log for `[YourModId] [world]`
lines.

## Spawning Actors and Custom Interactables

- `Mod.world.spawnActor(classOrPath, location?, rotation?, opts?)`: Spawns an actor in the active `UWorld` and returns a handle (`actor`, `isValid()`, `destroy()`). Destroyed automatically on mod disable/reload unless `opts.destroyOnCleanup = false`.
- `Mod.world.addInteractable(def)`: Registers a custom interactable (`id`, `label`, `room`, `zone`, `location`, `radius`, `actorClass`, `when`, `onInteract`). Returns a handle (`id`, `actor`, `remove()`, `setEnabled(bool)`, `isEnabled()`, `trigger(ctx)`). Cleaned up automatically on mod disable/reload.
- `Mod.world.removeInteractable(id)`: Removes a custom interactable registered by this mod.
- `Mod.world.interactables(roomFilter?)`: Lists active custom interactables, optionally filtered by `room` or `zone`.
- `Mod.world.triggerInteractable(id, ctx?)`: Evaluates `when` (if provided) and invokes `onInteract`.
