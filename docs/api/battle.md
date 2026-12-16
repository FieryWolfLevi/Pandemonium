# Battle Controls (`Mod.battle`)

`Mod.battle` provides battle phase/cadence hooks, live glass inspection and modification, forced glass picks, explicit turn/selection/consumption skip controls, temporary hand tokens, and `SelectTrickCard` phase-ending guards. Every subscription, guard, and temporary card is automatically cleaned up when the mod is disabled or reloaded.

## Phase & Cadence Hooks

- `Mod.battle.onPhase(phaseOrOpts, fn)` — subscribes to battle phase transitions. Pass a callback `fn(phase, state)` for all phases, a phase name string such as `"SelectGlassPlayer"`, or `{ phase = ..., once = true }`. Returns an unsubscribe function.
- `Mod.battle.everyNTurns(n, [opts,] fn)` — fires `fn(turn, state)` every `n` turns in a battle (resets on `gameStart`). Optional `opts.offset` shifts the modulo phase.
- `Mod.battle.everyNGlasses(n, [opts,] fn)` — fires `fn(count, who, drink)` every `n` glasses consumed. Optional `opts.who` filters `"both"` (default), `"player"`, or `"fam"`.

```lua
Mod.battle.onPhase("SelectGlassPlayer", function(phase, state)
    Mod.log("Player picking glass on turn %s", tostring(state.turn))
end)

Mod.battle.everyNTurns(2, function(turn, state)
    Mod.log("Even turn %s (inGame=%s)", tostring(turn), tostring(state.inGame))
end)

Mod.battle.everyNGlasses(3, { who = "player" }, function(count, who, drink)
    Mod.log("Player drank glass #%d (%s)", count, tostring(drink.name))
end)
```

## Glass Inspection & Manipulation

- `Mod.battle.getGlasses()` — returns an array of `GlassInfo` tables for `GlassesOnBoard` (`index`, `glass`, `drinkId`, `drinkName`, `alcohol`, `defaultAlcohol`, `tp`, `isSpecial`, `multiplier`, `opened`, `knownToPlayer`, `knownToBartender`, `selectedBy`, `placedBy`, `label`).
- `Mod.battle.modifyGlass(target, patch)` — modifies a glass addressed by 1-based index, `"left"`/`"center"`/`"right"`, a `GlassInfo` table, or a `BCS_Glass` userdata. `patch` supports `drink`/`drinkId`, `alcohol` (duplicates the `DrinkData` asset first when possible), `multiplier`, `opened`, `knownToPlayer`, `knownToBartender`, and `label`.
- `Mod.battle.forceGlassPick([who,] target)` — selects a glass for `"player"` (default) or `"fam"` via `BCS_Glass:Select`.

```lua
local glasses = Mod.battle.getGlasses()
if #glasses > 0 then
    Mod.battle.modifyGlass("left", { alcohol = 12, opened = true, label = "Spicy" })
    Mod.battle.forceGlassPick("player", "left")
end
```

## Skip Modes: Selection vs Consumption vs Turn

`Mod.battle.skipTurn` explicitly distinguishes three skip scopes:

| Mode | Helper | Effect |
| --- | --- | --- |
| `"selection"` | `Mod.battle.skipSelection(optsOrWho)` | Ends `SelectGlassPlayer` / `SelectGlassBartender` early without skipping drinking or the rest of the turn. |
| `"consumption"` | `Mod.battle.skipConsumption(optsOrWho)` | Clears the drink list in `BCS_DrinkerStatusComponent:Drink` so the drinker consumes nothing, while selection still occurs. |
| `"turn"` | `Mod.battle.skipTurn("turn")` (or `skipTurn(opts)`) | Skips both selection and consumption for the matching turn(s). |

```lua
-- Skip only the player's next glass selection:
Mod.battle.skipSelection("player")

-- Skip only the bartender's next drink consumption:
Mod.battle.skipConsumption("fam")

-- Skip the entire next turn (selection + consumption):
Mod.battle.skipTurn({ mode = "turn", who = "both", count = 1 })
```

## Temporary Hand Tokens

- `Mod.battle.addTempCard(cardIdOrAsset, [opts])` — instantiates a skill item (`MakeSkillItemInstance`), preserves the source card's `SkillItemData`/Rank1 description, marks `bAutoRemove = true` with `AutoRemoveRemainTurn = opts.turns` (default `1`), adds it to the player's hand (`AddCurrentSkillItemAllowOverLimit` by default), and returns a `TempCardToken` with `:remove()`, `:isActive()`, `:turnsRemaining()`, `:id()`, and `:asset()`.
- `TempCardToken:asset()` returns the actual card object stored in the hand (the engine may clone the object passed to `MakeSkillItemInstance`).
- `TempCardToken:remove()` snapshots the hand immediately before removal, removes only that token's stored instance, and restores any collateral cards removed by the engine without resurrecting cards consumed earlier or dropping cards acquired meanwhile. It returns `true` only after verifying the added instance is gone and the surviving hand is restored; otherwise it returns `false, err` and keeps the token active (removing an already-consumed temp card is a successful no-op). During an active hand it refreshes `BCS_HandCardsWidget` with `SyncHandCards`; outside a hand it falls back to `OnHandRearranged`/`NotifyCurrentSkillItemsRearranged`.
- `Mod.battle.removeTempCard(token)` — removes a temporary hand token early.

```lua
local token = Mod.battle.addTempCard(2, { turns = 2 }) -- temporary Drunken Deception for 2 turns
if token and token:isActive() then
    Mod.log("Added temp card %s", tostring(token:id()))
end
```

## Card-Phase Guards (`endsCardPhase`)

- `Mod.battle.endsCardPhase(guard)` — controls `Forve Move To Select Glass` on `GA_MainGameState_SelectTrickCard_C` when a trick card is used. Pass a function `fn(ctx) -> boolean|nil`, `(cardId, boolean)`, `{ cardId = ..., ends = boolean }`, or a global `boolean`.
  - Returning `false` for Double-Fist (`id = 2`) keeps the player in `SelectTrickCard` instead of forcing `SelectGlassPlayer`.
  - Returning `true` for cards that normally stay in `SelectTrickCard` (such as Bell of Confusion `id = 6`, Pukey Kiss `id = 7`, or Breakthrough `id = 8`) forces an immediate move to `SelectGlassPlayer`.

```lua
-- Keep Double-Fist (id 2) in SelectTrickCard, but force Pukey Kiss (id 7) to end it:
local unsubDouble = Mod.battle.endsCardPhase(2, false)
local unsubKiss = Mod.battle.endsCardPhase(7, true)
```

## Chaos Trick Exclusion (`excludeFromChaosTrick`)

- `Mod.battle.excludeFromChaosTrick(spec)` — hooks `BCS_PlayerProgressSubsystem:ChangeAllCurrentSkillItemsByRandom` so matching cards in the player's hand are preserved when Chaos Trick runs. Pass `true` (all custom tricks), a single trick id, a list of ids, or `{ ids = { ... }, allCustom = true }`. Returns a token with `:clear()` and `:active()`.

```lua
local tok = Mod.battle.excludeFromChaosTrick(true) -- protect all custom tricks
```

## Max Intoxication (`setMaxIntox`)

- `Mod.battle.setMaxIntox(value, [opts])` — sets max intoxication for `"player"` (default), `"fam"`, or `"both"`. `opts.mode` may be `"dynamic"` (default, persists across turns/rounds until cleared), `"round"` (expires on `roundChange`), or `"battle"` (expires on `gameEnd`). Optional `opts.round` restricts activation to a specific round index. Returns a token with `:set(value)`, `:clear()`, and `:value()`.

```lua
local intoxTok = Mod.battle.setMaxIntox(80, { who = "player", mode = "dynamic" })
```
