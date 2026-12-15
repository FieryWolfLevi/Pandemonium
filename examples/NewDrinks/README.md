# New Drinks

Adds two custom drinks defined in `drinks.json`:

| id | name | alcohol | icon |
|---|---|---:|---|
| 2001 | Sinoff Ice | random 1-5 | `art/sinoff_ice.png` |
| 2002 | Sinoff Classic | 4 | `art/sinoff_classic.png` |

When the player drinks Sinoff Ice it:

- plays the game's `Soul_Gain` sound and shows `art/freeze.png` around the screen for three seconds;
- runs icy camera effects (`Mod.fx.vignette`, `Mod.fx.chromaticAberration`, a light `Mod.fx.cameraShake`) for the same
  three seconds. A `Mod.delay` then stops exactly those three effects, so nothing is left stuck (disabling the mod
  also restores them);
- queues a `Mod.nextDrinkModifier` (`addAbv = -1, preventPuke = true`), applies a one-turn `Mod.status`
  (`sinoff_chill`, "Chilled (-1 ABV next)") and shows a `Mod.ui.banner`;
- adds 1 to the saved `Mod.counters` counter `sinoff_ice_shots`, with a `Mod.ui.toast` at 5, 10 and 25 shots.

## Settings

| key | type | default | effect |
|---|---|---|---|
| `cameraEffects` | bool | `true` | Turn off in the Mods menu to skip the `Mod.fx` camera/screen effects; the overlay, sound, status and counter still work. |

Sinoff Classic is a JSON-only example: add or change ordinary drink definitions
in `drinks.json` without adding drink-specific Lua.

Both drinks are cloned from template 20 to inherit the game's bottle sound and animation data.
