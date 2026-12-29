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
| `Mod.modes.launch(id, opts?)` | Launches the one process-wide isolated mode session with save-write protection and `Mod.storage` persistence. Returns `session` or `nil, err` |
| `Mod.modes.start(id, opts?)` | Alias of `Mod.modes.launch` |
| `Mod.modes.active()` | Returns the owner's active or pending `Pndm.ModeSession`, even while a failed stop is pending, or `nil` |
| `Mod.modes.stop()` | Stops the owner's active mode session. Returns `true` when there is nothing to stop or the session is already closed, `false, "stage: detail"` while cleanup is pending, or `true` after restoring vanilla in-memory state and unhooking save guards |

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
| `reset` | boolean (default `false`): clear saved mode progression and write defaults before launching; bypasses corrupt saved values |
| `replace` | boolean (default `false`): stop this mod's currently active session first; a failed old stop returns `nil, oldErr` and keeps the old session. A competing mod's session is never stopped |
| `requireGame` | boolean (default `false`): fail if `BCS_PlayerProgressSubsystem` is unavailable |
| `transition` | boolean (default `false`): also invoke `PrepareChallengeNewGameFromTitle` / `StartChallengeFromTitle` |

### Session handle methods

| Method | |
|---|---|
| `session:isActive()` | Returns `true` until the session is fully closed, including while a stop failure is pending and even if the mod is disabled |
| `session:state()` | Returns `{ modeId, rounds, level, round, coins, completed }`; once stop starts, returns the frozen mode progress |
| `session:setState(patch)` | Validates and updates `level` (1..5), `round` (0..`rounds`), `coins` (non-negative), or `completed` (boolean) in live memory and `Mod.storage`. Returns `true` or `false, err`; rollback avoids a live/memory/store split |
| `session:save()` | Captures current live progress and persists frozen mode state to `Mod.storage`; returns `false, err` on getter or store failure |
| `session:stop()` | Freezes mode progress once, persists the isolated store, restores level, BGM, round and coins independently with read-back verification, removes guards, then closes the store. Returns `true` when closed or `false, "stage: detail"` while retryable work remains |

## Mood names

`Mod.modes.moods` maps level 1..5 to `Breezy`, `Hellish`, `Solemn`, `Wild`, `Challenging`.

## 99 Showdowns skip tips

`Mod.modes.skipTips` is `{ {rounds = 5, coins = 400}, {rounds = 10, coins = 800} }`, the two
skip-ahead prices of the built-in challenge. `Mod.modes.vanilla` describes the built-in
`99 Showdowns in Hell` entry.

## Ownership

There is one process-wide active mode session across all mods. Ownership is tied to the live
`BCS_PlayerProgressSubsystem` object identity, with a separate slot for sessions launched
without a subsystem; names and mode ids are never used as identity.

- A second mod's `launch` or `replace` is rejected before storage, reset, baseline snapshot,
  guards, setters, transitions or rule changes. The owning session stays live and isolated.
- Only the owning mod's `Mod.modes.stop()` stops it; another mod's `stop()` is a no-op `true`.
- Same-mod `replace` requires the old `session:stop()` to succeed first. A failed old stop
  returns `nil, oldErr` and retains the old session, so the operation can be retried.
- The subsystem is discovered freshly on every launch and stop. A missing, invalid or replaced
  subsystem object rejects stop without applying the old snapshot, closing guards or dropping the
  session. The pending session stays active until the original object is rediscovered and stop
  succeeds; same-id relaunch/reload is rejected while it is pending.

## Launch validation, guards and rollback

When `BCS_PlayerProgressSubsystem` is present, `launch` requires the getters and setters it uses
(including `GetChallengeBGMGameLevel` and `SetChallengeBGMGameLevel`, plus the two transition
methods when `transition = true`), reads a complete baseline of coins, level, round and BGM, and
opens/validates saved state before any live mutation. Saved state is rejected before mutation
unless `level` is an integer `1..5`, `round` an integer in `0..rounds`, `coins` a non-negative
integer, `completed` a boolean, and a present `modeId` matches the mode. `reset = true` bypasses
saved values; corrupt `reset = false` rejects, while a valid retry or reset works. Reset writes
defaults only after all guards have installed.

`launch` then installs all three save guards transactionally:
`BCS_PlayerProgressSubsystem:AsyncSaveData`, `BCS_PlayerProgressSubsystem:DeleteSaveData`, and
`GameplayStatics:SaveGameToSlot`. Both shapes are supported: `Mod.hook` handles and raw
`RegisterHook`/`UnregisterHook` ids. Removal must be available; missing shapes or removal,
rejected/duplicate installs and partial cleanup fail closed before live state or storage is
modified. Foreign hooks are preserved, partial guard installs are cleaned in reverse, and guard
ownership stays with the mode session rather than `Mod.hook`'s disable cleanups where possible.

Applying the mode (level, BGM, round, coins and optional transitions) checks thrown errors,
`false`, `nil, detail` and BGM `false`, and verifies each setter with its getter. Any failure
rolls back applied fields, removes guards, closes the store cleanly and returns `nil, err`
without publishing an active session. Transitions and map rules are part of the same attempt.

## Stop, disable and retry semantics

`session:stop()` runs in order: freeze progress once, persist the isolated store, restore level,
BGM, round and coins independently with read-back verification, remove guards, then close the
store. Failures return `false, "stage: detail"` where stage is `subsystem`, `freeze`, `persist`,
`restore`, `guards` or `close`.

- A failed persist leaves live mode values, guards and the session active with store retry
  pending. A retry does not re-sync vanilla values over frozen mode progress.
- A failed field restore leaves that field and unfinished guards pending; other fields are still
  attempted and only failed fields are retried. Guards are unhooked only after all restores
  verify.
- A failed unhook retains that guard and the session; a retry removes only failed guards.
- A failed close keeps the session active; retry repeats only the close stage.
- `Mod.modes.active()` and `session:isActive()` remain true until close succeeds and the session
  is fully closed. Closed `session:stop()` returns `true` without callbacks.
- Deferred mod cleanup propagates stop failures, is retryable without duplicate setters,
  unhooks or callbacks, and leaves existing H50 one-shot sticky cleanup failures untouched.
- `setState` rolls back live and store changes on failure and leaves the session active for
  retry; `save` surfaces getter/store failures the same way.

Save guards are best-effort in-memory protection against vanilla save writes; they require a
working hook API with removal. Mode stores use `Mod.storage` (`mode_<id>`), respecting
`saveNamespace` isolation.
