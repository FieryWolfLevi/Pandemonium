# Mod.modes

Describe mod-local main-menu modes in the style of **99 Showdowns in Hell**: a number of rounds, a
"Mood" rule level, optional rules and starting coins.

Definitions are pure data and work offline. Starting a mode is **unavailable**: the only known path
is the game's challenge flag (`IsInChallengeMode`), and no public setter is known yet.

## Quick start

```lua
Mod.modes.add{
    id = "marathon",
    name = "Marathon",
    rounds = 30,
    level = 4,                 -- "Wild"
    rules = { "Double", "SuddenDeath" },
    startCoins = 100,
}

for _, mode in ipairs(Mod.modes.list()) do
    Mod.log("%s: %d rounds, mood %d", mode.name, mode.rounds, mode.level)
end
```

## API

| Call | |
|---|---|
| `Mod.modes.add(def)` | Registers `{id, name, rounds?, level?, rules?, startCoins?, save?}`. Returns `true` or `nil, err` |
| `Mod.modes.list()` | Registered modes in registration order (copies) |
| `Mod.modes.get(id)` | One registered mode or `nil` |
| `Mod.modes.launch(id)` / `Mod.modes.start(id)` | **Unavailable**; always fails closed until challenge flow and isolated save path are confirmed |

### Definition fields

| Field | |
|---|---|
| `id` | non-empty string (or integer), unique inside your mod |
| `name` | non-empty display name |
| `rounds` | integer `1..9999`, default `99` |
| `level` | integer `1..5`, the "Change the Mood" rule pool, default `1` |
| `rules` | either an array of rule names/ids (`{"Double", "SuddenDeath"}`) or a name → value map (`{Double = 2, WaterChaser = true}`) |
| `startCoins` | non-negative integer, optional |
| `save` | optional; currently accepts only `"sandbox"`. It records the requested policy but does not redirect saves |

`rules` is stored for your launcher/menu; the core API does not apply it yet (a real launch would
apply the level pool and the rules at battle start).

## Mood names

`Mod.modes.moods` maps level 1..5 to `Breezy`, `Hellish`, `Solemn`, `Wild`, `Challenging`.

## 99 Showdowns skip tips

`Mod.modes.skipTips` is `{ {rounds = 5, coins = 400}, {rounds = 10, coins = 800} }`, the two
skip-ahead prices of the built-in challenge. `Mod.modes.vanilla` describes the built-in
`99 Showdowns in Hell` entry.

## Launching (unavailable)

The 99 Showdowns mode works through `BCS_PlayerProgressSubsystem:IsInChallengeMode()` plus its own
initial-coins rule; the "Mood" selects one of the level 1–5 rule pools. No known setter for the
challenge flag is known. `Mod.modes.launch(id)` therefore fails soft, logs one warning and returns
`nil, err`; `add`/`list`/`get` are fully functional and can drive your own menu or a future launcher.
The game's save directory and filename are not confirmed (the current `.sav` discovery helper uses
guessed Unreal paths), and no engine save-path redirect has been found. `save = "sandbox"` is metadata
only; modes never launch or write game progression until a real isolated save target is proven.
