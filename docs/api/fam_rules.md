# Femme's rules and AI (`Mod.game.famRules`, `Mod.game.fam`)

Runnable example: [SoulsAndRules](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SoulsAndRules).

`Mod.game.famRules` exposes the rules Femme can bring into a duel (the game's `DA_FamSkillItem_*`
assets and the per-level pools in `DA_GameLevel_*`), plus a way to register mod rules. `Mod.game.fam`
reads Femme's live state and can override which glass she picks.

All calls fail soft: they return `nil, err` or `false, err` and write a warning to the log instead of
throwing. Everything runs against the loaded game assets, so call these from `main.lua` or a later
hook (not at loader boot).

## The game's 18 rules

| id | name | id | name |
|---|---|---|---|
| 1 | Double | 11 | Armageddon |
| 2 | Triple | 12 | Limit |
| 3 | Water Chaser | 13 | Demon's Decree |
| 4 | Hellspirytus | 14 | Last Call |
| 5 | Inferno Seven | 15 | Hangover |
| 6 | Astaquila | 16 | Blind Shuffle |
| 7 | Chaos Trick | 17 | Femme's Blessing |
| 8 | Sudden Death | 18 | Prohibition |
| 9 | Brain Fog | 19 | Trick Tax |

`DA_FamSkillItem_0010` has no text and is unused. `Prohibition` (18) is in no story-level pool, so it
never appears unless a mod adds it.

`Mod.game.famRules.builtin` lists the 18 built-in rule ids (sorted, without the unused id 10),
and `Mod.game.famRules.events` lists the event names accepted by `Mod.game.famRules.on`
(currently `"ruleChanged"`).

## Reading and editing level pools

```lua
-- All rules known to this session (id, name, description, category, custom, loaded, levels, active).
for _, rule in ipairs(Mod.game.famRules.list()) do
    Mod.log("%d %s levels=%s active=%s", rule.id, rule.name,
        table.concat(rule.levels, ","), tostring(rule.active))
end

local rule = Mod.game.famRules.get(18)
Mod.log(rule.name)                         -- "Prohibition"

local level1 = Mod.game.famRules.pool(1)   -- { 1, 3, 4, 5, 7 }
```

`pool(level)` reads a pool; `pool(level, spec)` applies a patch and returns the new list; `setPool`
does the same but returns a boolean. Levels are 1..5; `spec` is either a complete id list or a patch:

```lua
-- Make Prohibition available on level 1 and remove Double from it.
Mod.game.famRules.pool(1, { add = { 18 }, remove = { 1 } })

-- Replace the whole level 2 pool.
Mod.game.famRules.setPool(2, { 1, 3, 5, 7, 18 })
```

## Registering a custom rule

`add` clones an existing rule asset, writes its name/description, adds it to the requested level
pools and stores the behaviour callbacks. Custom ids must be 1000..99999; `template` is the id of an
existing rule to clone (default `1`, Double).

```lua
Mod.game.famRules.add({
    id = 2001,
    name = "Femme's Favour",
    description = "Femme starts every turn with a little more courage.",
    category = "mod",
    levels = { 3, 4, 5 },     -- default {3,4,5}
    template = 1,             -- clone Double
    onApply = function(ctx)   -- rule became active
        Mod.ui.toast("Femme's Favour is in effect")
    end,
    onTurn = function(ctx)    -- every turn while active
        Mod.log("favour turn: rule %d, fam alcohol %s", ctx.id, tostring(ctx.fam and ctx.fam.alcohol))
    end,
    onRemove = function(ctx)  -- rule stopped being active
        Mod.log("favour ended")
    end,
})
```

`ctx` contains `id`, `name`, `rule` (the definition), `rules` (all active ids this turn), `fam`
(`Mod.game.fam.state()`) and `game` (`Mod.game.state()`). Callbacks are pcall-isolated and attributed
to the owning mod.

`Mod.addRule(def)` is an alias for `Mod.game.famRules.add(def)`.

### Extended rule options

* `rerolls` (`0..99`) — grants up to `rerolls` free drink rerolls per turn/battle while the rule is active.
* `hiddenAbvs` / `hiddenAbv` (`true` or list of drink ids) — hides ABV pips on the board drink widgets while the rule is active (powered by `Mod.game.drinks.hideAbv`).
* `excludeFromChaosTrick` (`true` or list of trick ids) — protects matching trick cards (`true` protects all custom tricks) from being randomized by Chaos Trick while the rule is active (powered by `Mod.battle.excludeFromChaosTrick`).
* `challengeMultiplier` / `challengeBonusMul` (`(0, 100]`) — applies to both `coinGainMultiplier` and `famCoinGainMultiplier` while the rule is active and the current run is in Challenge mode.
* `challengeMultipliers` (`{ coinGain?, famCoinGain?, coinCost? }`) — per-key Challenge mode multipliers in `[0, 100]`.

### Triggering callbacks on a cadence

```lua
Mod.game.famRules.add({
    id = 2002,
    name = "Last Round",
    everyGlasses = 3,
    everyTurns = 2,
    everyRounds = 2,
    onTrigger = function(ctx)
        Mod.log("%s: %d", ctx.trigger, ctx.count)
    end,
})
```

Set one or more positive integer intervals and provide `onTrigger`. Each interval fires
independently when its count reaches a multiple of that interval and the rule is active at
that moment. `ctx.trigger` is `"glasses"`, `"turns"`, or `"rounds"`, and `ctx.count` is the
count for that interval. Cadence starts on registration and uses the existing game events.

* `everyGlasses` counts one Femme `drink` event from `OnBartenderDrinkedForAchievement`,
  including events with an empty list or multiple entries. Player events are excluded.
  One event per glass and timing relative to drink effects have not been tested in the game.
* `everyTurns` counts `turnStart` events, ignoring consecutive repeats of the same turn number
  within a round when the state supplies one.
* `everyRounds` counts observed Story Level and round pairs, starting at one on the first
  `gameStart` or `turnStart` with that pair. Glass and turn counts restart with each new round.
  The run reset event clears all cadence counts.

Cadence depends on the existing live active-rule read. Disabling the mod detaches its cadence
subscriptions. Reload the mod or register the rule again to resume cadence.
The game's built-in rule gauge has a separate `Mod.game.rules.set("famRuleGaugeMax", n)`
setting. Its relationship to the number of glasses consumed is not confirmed.

To check glass parity during a natural multi-glass turn, subscribe to `drink` and compare
the number of logged Femme calls with the number of glasses Femme visibly consumes. The list
length is included for diagnosis.

```lua
local off = Mod.game.on("drink", function(info)
    if info.who == "fam" then
        Mod.log("Femme drink notification, drink entries=%d", #(info.drinks or {}))
    end
end)
-- Call off() when the observation is complete.
```

### Rule change events

```lua
local off = Mod.game.famRules.on("ruleChanged", function(ev)
    Mod.log("rules now %s (added %s, removed %s)", table.concat(ev.rules, ","),
        table.concat(ev.added, ","), table.concat(ev.removed, ","))
end)
```

The event is emitted with `initial = true` for the first observation of a battle. `on` also passes
other event names through to `Mod.game.on`.

### Triggering a rule

```lua
Mod.game.famRules.trigger(18) -- best effort: uses the first known fam-rule entry point
```

This is intentionally best effort: the game's rule-change entry point is not confirmed yet. If no
entry point is found the call returns `false, err` and changes nothing.

## Femme AI and state

```lua
local state = Mod.game.fam.state()
-- { alcohol, max, level, round, turn, gauge, rules = {...}, lastPick = {index=...} }

local off = Mod.game.fam.onPick(function(glasses)
    -- glasses is a 1-based array of { index, obj, DrinkID?, Alcohol?, selectable? }
    -- return the index Femme should pick, or nil to let the game decide
    for _, glass in ipairs(glasses) do
        if glass.selectable and (glass.Alcohol or 0) <= 6 then return glass.index end
    end
    return nil
end)
```

`onPick` handlers run in registration order; the first valid index wins and a handler that returns
`nil` lets the next one (or finally the game) decide. Returned values outside 1..#glasses are ignored.

### Probing the per-round intoxication maximum

`Mod.game.fam.state().max` reads `BCS_Drinker_Bartender.DrinkerStatus.AlcoholMax`. The
player-facing maximum setter uses speculative fallbacks, including a direct write to
Femme's component. The hard-mode rule option `hardFamAlcoholMax` is a multiplier.
A per-round override needs a Femme-specific write with confirmed timing and gameplay effect.

In a live session, record when each round's maximum appears and inspect the actual component
for reflected functions. Advance normally through multiple rounds of one Story Level.

```lua
local function sample(label)
    local s = Mod.game.fam.state()
    if s then
        Mod.log("%s level=%s round=%s turn=%s max=%s", label, tostring(s.level),
            tostring(s.round), tostring(s.turn), tostring(s.max))
    end
end

local startHook = Mod.hook("/Script/Bacchus.BCS_MainGameSubsystem:Start", {
    pre = function() sample("Start pre") end,
    post = function() sample("Start post") end,
})
local offRound = Mod.game.on("roundChange", function(index)
    sample("roundChange " .. tostring(index))
end)
local offPhase = Mod.game.on("phase", function(name)
    if name == "1stCheers" then sample(name) end
end)
local offTurn = Mod.game.on("turnStart", function() sample("turnStart") end)
local offDrink = Mod.game.on("drink", function(info)
    if info.who == "fam" then sample("Femme drink notification") end
end)

ExecuteInGameThread(function()
    local fam = FindFirstOf("BCS_Drinker_Bartender")
    if not fam or not fam:IsValid() then return end
    local status = fam.DrinkerStatus
    for _, obj in ipairs({ fam, status }) do
        if obj:IsValid() then
            local names, err = Mod.debug.functions(obj)
            if err then Mod.log("%s", err) end
            for _, name in ipairs(names) do Mod.log("%s %s", obj:GetName(), name) end
        end
    end
end)
-- Call the off functions and, if registered, startHook:unhook() when finished.
```

After confirming a reflected setter's signature, test it after the last vanilla initialization
and before the first drink. Check that the value survives to the first drink and that the
gauge and bust threshold use it. The read-only trace can establish ordering and identify a
candidate for that test.

## Limitations

* The exact asset classes, pool property names, live "active rule" property and rule-change / glass
  selection functions have not been confirmed in the game. The module probes several plausible names and
  silently skips the ones that do not exist.
* Pools are usually object arrays. Writing to a `TSet` pool is not supported yet; a `TMap` pool can
  receive new/updated ids, but removing an id can only clear its value, not the key.
* Custom rule name/description are written as literal `FText` when the asset exposes such fields.
  If the asset only stores a localization key, the key is written but the game will not show custom
  text until the loader can add rows to the game's text tables.
* `onApply` / `onTurn` / `onRemove` depend on the live active-rule property. If the game does not
  expose one, pool editing and asset cloning still work but behaviour callbacks do not fire.

Note: `Mod.game.on("ruleChanged", fn(ruleIds))` (see [game phases](game_phases.md)) and `Mod.game.famRules.on("ruleChanged", fn(ev))` are
two separate subscriptions. The first receives only the sorted list of active rule ids; the second receives
`{rules, previous, added, removed, initial?}`. Both are experimental and fire from independent polls.
