# New Drinks

Adds two custom drinks defined in `drinks.json`:

| id | name | alcohol | icon |
|---|---|---:|---|
| 2001 | Sinoff Ice | random 1-5 | `art/sinoff_ice.png` |
| 2002 | Sinoff Classic | 4 | `art/sinoff_classic.png` |

Sinoff Ice plays the game's `Soul_Gain` sound, shows `art/freeze.png` around the screen for three seconds,
and queues a `Mod.nextDrinkModifier` (`addAbv = -1, preventPuke = true`) when the player drinks it. Sinoff Classic is a JSON-only example: add or change ordinary drink definitions
in `drinks.json` without adding drink-specific Lua.

Both drinks are cloned from template 20 to inherit the game's bottle sound and animation data.
