# Battle phases and status events

`Mod.game` can follow the battle state machine and the numbers that change during a duel. All events use
`Mod.game.on(name, fn)` and return an unsubscribe function. Handler errors are isolated and attributed to the mod.

> These events are experimental. The phase hooks rely on the game's Blueprint state abilities; if a
> future game build renames them the events stay silent instead of crashing (a warning is written to the log).

## `phase`

```lua
Mod.game.on("phase", function(name, state)
    Mod.log("phase %s (turn %s)", name, tostring(state.turn))
end)
```

`name` is the active battle state ability with the `GA_MainGameState_` prefix removed:

`Start`, `1stCheers`, `PlayDrinkToBoard`, `ShuffleDrinksOnBoard`, `SuggestChangeRules`, `SelectTrickCard`,
`ChoiseSkillItem`, `CoinFlip`, `SelectGlassPlayer`, `SelectGlassBartender`, `SelectedGlassBoth`, `Cheer`,
`ReduceAlcohol`, `DrawCard`, `BustPlayer`, `BustBartender`, `BustBoth`, `GameOver`, `CustomDeck`, `Ending`.
Ending variants can report their own suffix (for example `Ending_True`).

The second argument is the same table as `Mod.game.state()`, with an extra `phase` field set to `name`.

`Mod.game.phase()` returns the current phase name (or `nil` before the first phase / when the hooks are unavailable):

```lua
if Mod.game.phase() == "CoinFlip" then
    -- the coin is being flipped
end
```

Phases are useful for small per-phase rules without subscribing to several low-level engine hooks:

```lua
local freeChange = false
Mod.game.on("phase", function(name)
    if name == "SuggestChangeRules" and freeChange then
        Mod.game.rules.set("hardFamRuleChangeCost", 0)
        freeChange = false
    end
end)
```

## `alcoholChanged`

```lua
Mod.game.on("alcoholChanged", function(who, old, new, max)
    Mod.log("%s intoxication %d -> %d (max %d)", who, old, new, max)
end)
```

`who` is `"player"` or `"fam"`. The values are read from the live drinker status, so changes caused by drinks, cards,
rules and direct property writes are all observed. The API polls after each battle phase, turn setup, drink and round
change (cheap: it reads two numbers and the current hand).

## `cardTierChanged`

```lua
Mod.game.on("cardTierChanged", function(cardId, oldTier, newTier)
    Mod.log("card %d tier %d -> %d", cardId, oldTier, newTier)
end)
```

A card's tier is the number of its `RankRequiredAlcohol` thresholds that the player's current intoxication reaches:
`0` means below the first requirement, `4` means the highest rank is available. Only cards present in the player's
hand before and after a poll are compared, so drawing a card does not produce a tier event.

## `coinsChanged`

The existing event now carries a best-effort source as its third argument:

```lua
Mod.game.on("coinsChanged", function(delta, total, source)
    -- source: "battle bonus" | "win" | "overkill" | "discard" | "bunny"
    --       | "soul purchase" | "rule change" | "unknown"
end)
```

Sources are inferred from the current phase and the sign of `delta`, with two real interaction hooks:

* **`bunny`** - the rabbit search object (`BP_InteractObject_Rabbit`) was clicked/interacted with. The next
  `AddCoin` within a short window (3 s) is attributed to it.
* **`soul purchase`** - a soul was acquired/swallowed (`CS_Search_AcquireSoul` / `CS_Search_InteractSoul`).
  The next `AddCoin` within the same window is attributed to it.

The two hooks also emit their own events, which run before the matching `coinsChanged`:

```lua
Mod.game.on("bunny", function(info)
    -- info = { source = "bunny", functionName? = ..., script? = ... }
end)

Mod.game.on("soulAcquired", function(soulName, info)
    -- soulName is read from the soul data asset when possible, otherwise nil
end)
```

`unknown` is used when there is no reliable signal (or when a mod calls `Mod.game.addCoins`). Treat the source
as a hint and keep the delta/total as the truth. Both interaction hooks are experimental engine paths and fail
soft: when they cannot be installed the events stay silent and the source remains `unknown`.

## `ruleChanged`

```lua
Mod.game.on("ruleChanged", function(ruleIds)
    Mod.log("active rules: %s", table.concat(ruleIds, ", "))
end)
```

The payload is the sorted list of currently active Femme rule ids whenever the list changes. The game may expose the
list under a different property in a future build; the event then stays silent.

## `battleEnd`

```lua
Mod.game.on("battleEnd", function(result)
    -- result: "win" | "overkill" | "draw" | "lose" | "overkillLose"
end)
```

Emitted once per battle when the game reaches `GameOver` (or an ending phase if `GameOver` was missed). The result is
derived from both drinkers' intoxication and the last `BustPlayer` / `BustBartender` / `BustBoth` phase:

* `win` – the Fam busted; `overkill` – the Fam busted by at least the overkill margin.
* `lose` – the player busted; `overkillLose` – the player busted by at least the overkill margin.
* `draw` – both busted.

The overkill margin is read from `OverkillAlcoholMargin` on the active game-rule asset (fallback 10).

## Complete example

```lua
local results = { win = 0, overkill = 0, draw = 0, lose = 0, overkillLose = 0 }

Mod.game.on("phase", function(name, state)
    if name == "BustPlayer" or name == "BustBartender" then
        Mod.log("bust at turn %s", tostring(state.turn))
    end
end)

Mod.game.on("alcoholChanged", function(who, old, new, max)
    if new >= max then Mod.log("%s is about to bust", who) end
end)

Mod.game.on("battleEnd", function(result)
    results[result] = results[result] + 1
    Mod.log("battle result: %s", result)
end)
```

## Notes

* `Mod.game.events` lists the event names.
* The phase and rule hooks are soft-failing: unknown engine paths only log one warning and never throw into the game.
  See `docs/GAME_SYSTEMS.md` for the hooks tested in the game.
