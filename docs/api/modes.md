# Mod.modes

Describe and launch mod-local main-menu modes in the style of **99 Showdowns in Hell**: a number of
rounds, a "Mood" rule level, optional rules, starting coins, and isolated progression that never
writes to or corrupts vanilla saves.

## Quick start

```lua
Mod.modes.add{
    id = "marathon",
    name = "Marathon",
    rounds = 30,
    level = 4,                 -- "Wild"
    rules = { "Double", "SuddenDeath" },
    startCoins = 100,
    save = "sandbox",
}

local session, err = Mod.modes.launch("marathon")
if session then
    session:setState({ round = 2, coins = 250 })
    session:save()
end
```

## API

| Call | |
|---|---|
| `Mod.modes.add(def)` | Registers `{id, name, rounds?, level?, rules?, startCoins?, save?}`. Returns `true` or `nil, err` |
| `Mod.modes.list()` | Registered modes in registration order (copies) |
| `Mod.modes.get(id)` | One registered mode or `nil` |
| `Mod.modes.launch(id, opts?)` | Launches an isolated mode session with save-write protection and `Mod.storage` persistence. Returns `session` or `nil, err` |
| `Mod.modes.start(id, opts?)` | Alias of `Mod.modes.launch` |
| `Mod.modes.active()` | Returns the currently active `Pndm.ModeSession` or `nil` |
| `Mod.modes.stop()` | Stops the currently active mode session, restoring vanilla in-memory state and unhooking save guards |

### Definition fields

| Field | |
|---|---|
| `id` | non-empty string (or integer), unique inside your mod |
| `name` | non-empty display name |
| `rounds` | integer `1..9999`, default `99` |
| `level` | integer `1..5`, the "Change the Mood" rule pool, default `1` |
| `rules` | either an array of rule names/ids (`{"Double", "SuddenDeath"}`) or a name → value map (`{Double = 2, WaterChaser = true}`) |
| `startCoins` | non-negative integer, optional |
| `save` | optional; currently accepts only `"sandbox"` |

### Launch options (`opts`)

| Field | |
|---|---|
| `persist` | boolean (default `true`): persist mode progression in `Mod.storage` (`mode_<id>`) |
| `reset` | boolean (default `false`): reset saved mode progression before launching |
| `replace` | boolean (default `false`): stop any currently active mode session before launching |
| `requireGame` | boolean (default `false`): fail if `BCS_PlayerProgressSubsystem` is unavailable |
| `transition` | boolean (default `false`): also invoke `PrepareChallengeNewGameFromTitle` / `StartChallengeFromTitle` |

### Session handle methods

| Method | |
|---|---|
| `session:isActive()` | Returns `true` while the mode session is active |
| `session:state()` | Returns `{ modeId, rounds, level, round, coins, completed }` |
| `session:setState(patch)` | Updates `level`, `round`, `coins`, or `completed` in live memory and `Mod.storage` |
| `session:save()` | Persists current mode state to `Mod.storage` |
| `session:stop()` | Saves mode state, restores snapshotted vanilla progression, and removes save-write guards |

## Mood names

`Mod.modes.moods` maps level 1..5 to `Breezy`, `Hellish`, `Solemn`, `Wild`, `Challenging`.

## 99 Showdowns skip tips

`Mod.modes.skipTips` is `{ {rounds = 5, coins = 400}, {rounds = 10, coins = 800} }`, the two
skip-ahead prices of the built-in challenge. `Mod.modes.vanilla` describes the built-in
`99 Showdowns in Hell` entry.

## Save isolation & A5 cleanup

When `Mod.modes.launch` runs in the live game:
1. It installs pre-hooks on `BCS_PlayerProgressSubsystem:AsyncSaveData`,
   `BCS_PlayerProgressSubsystem:DeleteSaveData`, and `GameplayStatics:SaveGameToSlot` to skip
   vanilla save writes while the custom mode is active. (If `RegisterHook` is present and the
   primary `AsyncSaveData` guard fails to install, `launch` fails closed.)
2. It snapshots `BCS_PlayerProgressSubsystem` coins, level, and round before applying the mode's
   state, and restores them on `session:stop()` or A5 mod disable/reload.
3. Mode progression is persisted in `Mod.storage` (`mode_<id>`), respecting `saveNamespace` isolation.
