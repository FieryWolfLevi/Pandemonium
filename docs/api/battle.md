# Battle Controls (`Mod.battle`)

Runnable examples: [BattleSpeed](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/BattleSpeed), [GlassTools](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/GlassTools), [TrickAIHand](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/TrickAIHand), [SoulsAndRules](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SoulsAndRules).

`Mod.battle` provides battle phase/cadence hooks, live glass inspection and modification, forced glass picks, explicit turn/selection/consumption skip controls, opponent Trick AI decisions, hand-limit/overflow controls, temporary hand tokens, `SelectTrickCard` phase-ending guards, and reversible battle animation pacing. Every subscription, guard, temporary card, hand-limit token and speed token is automatically cleaned up when the mod is disabled or reloaded.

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

- `Mod.battle.getGlasses()` — returns an array of `GlassInfo` tables for `GlassesOnBoard` (`index`, `glass`, `drinkId`, `drinkName`, `alcohol`, `defaultAlcohol`, `tp`, `isSpecial`, `multiplier`, `opened`, `knownToPlayer`, `knownToBartender`, `selectedBy`, `placedBy`, `label`). `worldPos` and `screenPos` are included when the actor location and a live controller/viewport can resolve them.
- `Mod.battle.getGlassPositions()` — returns one entry per board index with `index`, the live `glass` actor, `address`, `worldPos` (`{x,y,z}`), and `screenPos` (`{x,y,onScreen,inViewport}`) when resolvable. `onScreen` is the native projection flag and `inViewport` additionally requires the point inside the viewport rectangle; neither implies visibility through occlusion. This is the index-to-physical-actor map; compare `address`/`worldPos` rather than assuming display order after a shuffle.
- `Mod.battle.modifyGlass(target, patch)` — modifies a glass addressed by 1-based index, `"left"`/`"center"`/`"right"`, a `GlassInfo` table, or a `BCS_Glass` userdata. `patch` supports `drink`/`drinkId`, `alcohol` (duplicates the `DrinkData` asset first when possible), `multiplier`, `opened`, `knownToPlayer`, `knownToBartender`, and `label`. This is an immediate edit; use the command wrappers below when the change must be restored on disable.
- `Mod.battle.forceGlassPick([who,] target)` — selects a glass for `"player"` (default) or `"fam"` via `BCS_Glass:Select`.

```lua
local glasses = Mod.battle.getGlasses()
if #glasses > 0 then
    Mod.battle.modifyGlass("left", { alcohol = 12, opened = true, label = "Spicy" })
    Mod.battle.forceGlassPick("player", "left")
end

for _, entry in ipairs(Mod.battle.getGlassPositions()) do
    Mod.log("glass %d at %.1f %.1f %.1f", entry.index,
        entry.worldPos.x, entry.worldPos.y, entry.worldPos.z)
end
```

## Reversible Native Glass Commands

These wrappers call the game's own glass APIs and return a `GlassCommandToken`. The token is
automatically restored when the owning mod is disabled or reloaded; `token:clear()` (alias
`token:restore()`) restores it immediately. `token:active()` remains true until a successful
restore. Every wrapper validates the native result and only removes the state it owns, so an
independent board/turn change is not rolled back. Layers from several tokens are restored in
reverse order; an older token cannot overwrite a newer token's value.

| Call | Native operation | Restore |
| --- | --- | --- |
| `Mod.battle.setGlassLabel(target, label)` | `BCS_Glass:SetGlassLabel` | original label on the same actor |
| `Mod.battle.addGlass(drinkIdOrAsset, { placer = actor })` | `AddGlassToBoard` | removes only the actor this token added |
| `Mod.battle.removeRandomGlass({ index = n })` | removes the selected board entry and its identity from the live `BCS_ActorSelectionSubsystem.RegisteredActors` map and from any active `WaitSelectGlass.CandidateGlasses` array, so the subsystem's selection handler no longer selects that actor | re-inserts the exact actor and any removed selection-candidate entries at their former positions, then re-registers the actor with its original neighbour objects/default flag and restores visibility and selection |
| `Mod.battle.breakAllGlasses()` | reversibly removes every current board glass using the same safe board-removal path; it does not merely hide actors | restores the same actor identities, order, selection registrations and visibility |
| `Mod.battle.arrangeGlassesSymmetric(spacingScale)` | `ArrangeGlassesSymmetric` | exact per-glass location/rotation |
| `Mod.battle.setFamAlcoholMax(value)` | Femme `DrinkerStatus:SetAlcoholMax` | original Femme cap; player cap is untouched |
| `Mod.battle.countUpFamAlcoholMax(delta)` | adds `delta` (default 1) to the Femme cap | original Femme cap; player cap is untouched |

`removeRandomGlass` intentionally removes the board entry non-destructively: the native
`RemoveGlassFromBoard` destroys the actor, while this wrapper keeps the exact actor alive so a mod
disable can restore the pre-mod board. The live per-actor selection authority is
`BCS_ActorSelectionSubsystem`, whose `RegisteredActors` map (`BCS_SelectableEntry`: neighbour
objects plus a default flag) drives the subsystem's cursor/selection handler
(`HandleActorBeginCursorOver` sets `SelectedActor` only for a registered actor). Removing a glass
unregisters it, so the subsystem no longer selects it; simply hiding an actor or flipping
`bSelectableByScript` does not. The glass's Blueprint `CanSelect()` is a phase predicate (it reads
the `Bacchus.MainGame.State.PlayerSelectGlass` gameplay tag on the game-state ability system plus
world subsystems), not a per-actor registration check, so it stays true while the
`SelectGlassPlayer` phase is active even after the actor is unregistered. `RegisteredActors` is an
object-keyed map: look actors up with the object key, not a numeric address. Removal is
transactional: if the subsystem or its map cannot be inspected, no actor or board state is
changed. The native Chobi `BreakAllGlasses` script-command class is reflected as command data, not
a callable `UFunction`; this reversible wrapper therefore removes board/registration entries
without claiming to reproduce destruction or shatter VFX. Cleanup re-registers only when no other
owner has already re-registered the actor, and reports failures rather than silently losing a
restore.

```lua
local label = Mod.battle.setGlassLabel("left", "House special")
local added = Mod.battle.addGlass(10) -- Hellmouth
local arranged = Mod.battle.arrangeGlassesSymmetric(1.5)
local cap = Mod.battle.countUpFamAlcoholMax(3)

-- explicit cleanup
label:clear(); added:clear(); arranged:clear(); cap:clear()
-- owner disable performs the same cleanup automatically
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

## Opponent Trick AI (`onOpponentTrickSelect`)

`Mod.battle.onOpponentTrickSelect(fn)` runs when the game's own
`GA_MainGameState_SuggestChangeRules_C` ability activates (after it has rolled its proposed
Femme Trick but before `Accept` applies it). The API rewrites the ability's `Fam Skill Data`
and `BCS_MainGameSubsystem.LastSuggestedFamSkill`, so the normal game flow plays the override
with its usual effects. The callback returns an unsubscribe function and is removed
automatically when the mod is disabled or reloaded. A handler returning `skip` suppresses the
normal apply for that decision.

The callback receives `ctx`:

| Field | |
|---|---|
| `hand` | `FamTrickInfo[]` from Femme's `CurrentFamSkills` plus the rule's `FamSkillItemDataAssets` pool |
| `glasses` | the live board glasses (`GlassInfo[]`, same shape as `getGlasses()`) |
| `candidate` | the Trick the vanilla AI proposed (`index`, `card`, `id`, `name`, `requiredAlcohol`, `usable`, ...) |
| `partner` | the second card for a combo, otherwise `nil` |
| `combo` | `true` for a combo decision |
| `turn`, `phase` | the current turn and phase when known |

The return value selects the action. Handlers run in registration order; the **last valid**
non-`nil` result wins. Errors and invalid results are logged and ignored.

| Return | Effect |
|---|---|
| `nil` | keep the vanilla card |
| `id` | replace with the matching card from `ctx.hand` (falling back to a loaded `DA_FamSkillItem_*`) |
| card userdata | replace with that exact `BCS_FamSkillItemDataAsset` |
| `{ index = n }` | replace with `ctx.hand[n]` (stable for duplicate ids) |
| `{ card = id|asset, partner = id|asset }` | override a combo primary and/or partner |
| `false`, `"skip"`, `{ skip = true }` | suppress the game's normal apply for this decision |

```lua
local off = Mod.battle.onOpponentTrickSelect(function(ctx)
    Mod.log("Femme proposed %s with %d glasses left", tostring(ctx.candidate and ctx.candidate.name), #ctx.glasses)
    for _, card in ipairs(ctx.hand) do
        if card.id == 3 then return card.id end -- prefer Triple
    end
    if ctx.turn == 1 then return false end       -- no Trick on the first turn
end)

-- Later: off()
```

The game keeps its normal Accept/apply flow; only the card data it applies changes (or the
decision is skipped). The handler does not run when no mod is subscribed. A decision is captured
once at activation and the matching `ApplyFamSkill` reuses it, so the callback runs exactly once
per decision. Returned assets are validated against the live `Fam Skill Data` pool before they are
written.

Each listener's evaluated result is tracked as its own contribution to the pending decision. When
an owner unsubscribes or its mod is disabled before Accept, only that owner's contribution is
removed: the decision falls back to the last valid action from the surviving previously-evaluated
owners (including skip/card transitions) without calling any callback again, and restores the
ability's proposed `Fam Skill Data` when no valid action remains. `Fam Skill Data` and
`LastSuggestedFamSkill` are guarded independently against external changes (including nil), so
cleanup/fallback never overwrites a value another owner changed after this decision wrote it. A
reused ability starts a fresh decision instead of serving the previous override, and clearing all
owners before Accept clears pending skip/override state so the vanilla decision proceeds.

## Hand Limit & Overflow (`setHandLimit`)

`Mod.battle.setHandLimit(maxCards, opts?)` overrides the native hand cap. `maxCards` must be a
finite non-negative integer within the native int32 range; `nil` means unlimited (the native
getters report `9999`). Finite requests keep their exact cap even at `9999`, `10000` or
`2147483647`; unlimited is only the explicit `nil` state and is never inferred from the numeric
value. Non-finite values such as `math.huge`, NaN, fractions, strings and
out-of-range integers are rejected by both `setHandLimit` and `token:set`. The override applies to
`GetHandLimit`, `GetBaseHandLimit`, `GetRemainingHandCapacity` and `GetHandOverflowCount`, so
normal `AddCurrentSkillItem` checks, HUD text and add/removal decisions all see the same cap.
Existing cards are never removed when the limit drops below the current hand size.

```lua
local limit = Mod.battle.setHandLimit(8) -- or setHandLimit(nil) for unlimited
if limit then
    limit:set(10)          -- change without stacking a second override
    limit:clear()          -- restore the vanilla cap now
end
```

The returned `HandLimitToken` supports `:set(n)`, `:clear()`, `:active()`, `:value()` (nil while
unlimited) and `:unlimited()`. Tokens from several mods layer like the animation-speed API: the
latest active token wins, clearing an older token leaves the latest in place, and clearing the
last token restores the getters exactly. An external change to `BaseHandLimit` made while a token
is active is rebased and survives clearing in any owner order. If the progress subsystem object
changes (new scene/save), the baseline is recaptured from the new object instead of writing the
old scene's value. The API writes and reads back `BaseHandLimit`; write/restore failures are
returned from `setHandLimit`/`token:set`/`token:clear` rather than silently reported as success.
Explicit clear and automatic mod disable both remove the override. Calls on a disabled mod return
`nil, "mod is disabled"`.

### Overflow UI fallback

The native hand widget only wires a fixed number of card widgets (`ActivatableSkillDatas`). When
the live hand is larger than the vanilla cap, the API compares hand card addresses with the cards
the visible hand widget can actually reach. If any are unreachable, it opens a small
`Mod.ui.panel` titled `Hand overflow (N)` with up to five `Use ID <id> <name> [address]` buttons
per page plus `Overflow prev`/`Overflow next` paging controls. Clicking a card button runs the
same `CanUseTrick` and live-hand identity checks as the native hand, then calls
`GA_MainGameState_SelectTrickCard_C:OnSelected_Card(card)` for that exact object, so duplicate
IDs consume only the clicked instance. The panel is rebuilt only when the missing-card set or
page changes and is destroyed when the hand fits again, the token is cleared, or the owning mod
is disabled. Pass `{ overflow = false }` to keep the limit behavior without the fallback panel.

```lua
local unlimited = Mod.battle.setHandLimit(nil, { overflow = true })
-- draw or add any number of cards; the panel lists cards beyond the native slots
unlimited:clear()
```

The temporary-card rules from `addTempCard` still apply during overflow: removing a token removes
only its own instance, keeps duplicate-id cards acquired independently, and follows engine-
recreated hand instances. Clearing a hand-limit token does not touch the hand contents.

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

-- Femme's cap has a dedicated independent entry point (the player cap stays 80):
local famCap = Mod.battle.setFamAlcoholMax(40)          -- absolute
local famStep = Mod.battle.countUpFamAlcoholMax(3)      -- +3, default +1
famStep:clear()
famCap:clear()
```

## Battle Pacing & Animation Speed (`setSpeed`)

- `Mod.battle.setSpeed(multiplier, [opts])` — returns a `BattleSpeedToken` that scales the live play rates of battle playback components: glass/drink `PaperFlipbookComponent` flipbooks, actor `TimelineComponent` animations, the `LS_GlassShuffle` `MovieSceneSequencePlayer`, playing battle `MediaPlayer` animations and tracked skeletal montage instances. `multiplier` must be a finite positive number and is clamped to `0.25..4.0`.
- It scales each target's own play rate from its exact original baseline (`rate = baseline * multiplier`). `clear()` and owning-mod disable/reload restore the exact baseline, including non-default game-authored rates such as `BP_Drink` timeline rates. Removing the latest token falls back to the previous active speed token from another owner, or to the baseline when none remain.
- It never changes `WorldSettings.TimeDilation` / `GlobalTimeDilation`; audio components, UMG widget animations and UI timers are left untouched. There is no global-dilation fallback.
- `opts` is optional: `opts.includeAll = true` includes every live playback component instead of only battle actors/components; `opts.targets` adds explicit objects (playback components or an actor whose `CustomTimeDilation` should be scaled); `opts.refreshMs` changes the new-object refresh interval (default `100`; finite values are clamped to `10..5000` ms, and non-finite or non-number values are rejected before any target changes); `opts.refresh = false` disables periodic refresh.
- `BattleSpeedToken` supports `:clear()`, `:set(multiplier)` (alias `:setSpeed(multiplier)`), `:active()` and `:value()`.
- Restores are verified by reading the target back. If a target throws, rejects the write, or silently ignores it, the token is deactivated but `:clear()` returns `false` with the target kept in a bounded pending-restore queue instead of claiming success. Pending restores are retried by the speed refresh timer (3 attempts per pass, at most 8 total per target) and exhausted targets remain reported for diagnostics. When the owning mod is disabled its timer is cancelled, so a small engine-owned retry loop continues the same bounded queue after teardown. External rate changes made after an apply are preserved as the new baseline, and pending restores that observe such a change resolve without overwriting it. Set `opts.refresh = false` only when you will call a new speed token / reload rather than relying on the automatic retry timer.
- After a mod is disabled, `Mod.battle.setSpeed` and `Mod.anim.setPlayRate` return `nil, "mod is disabled"` without touching a target. A retained `BattleSpeedToken` likewise returns `false, "mod is disabled"` from `:set`, `:setSpeed` and `:clear`. Automatic cleanup still restores the token through its registered teardown.

```lua
local speed = Mod.battle.setSpeed(2.0)
if not speed then
    Mod.log.warn("Battle speed unavailable")
else
    -- later: change speed without compounding the original baseline
    speed:set(1.5)
    -- explicitly restore exact original rates; owner disable auto-restores too
    speed:clear()
end

-- Scale an explicit actor's CustomTimeDilation alongside battle components:
local actorSpeed = Mod.battle.setSpeed(0.75, { targets = { someActor }, refreshMs = 200 })
if actorSpeed then actorSpeed:clear() end
```

`Mod.anim.setPlayRate(multiplier, [opts])` is an alias that shares the same speed controller and token semantics; montages played through `Mod.anim.play` are tracked and restored when stopped or when the owning mod is disabled.
