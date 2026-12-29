# Extended drinks: dynamic ABV, pools, card odds and lineups

Runnable examples: [NewDrinks](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/NewDrinks), [SoulsAndRules](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SoulsAndRules).

`Mod.addDrink` (alias of `Mod.game.drinks.add`), `Mod.nextDrinkModifier` (alias of `Mod.game.drinks.nextModifier`), `Mod.game.drinks`, and `Mod.game.rules` extend the basic drinks API. They are aimed at drinks whose ABV depends on the battle state, custom House Specials, per-drink card weights, consumption modifiers, and mods that need to see (or change) the three drinks picked for the next board.

All calls stay pcall-protected and return `ok, err` instead of throwing. Engine details that could not be
verified offline fail soft and log one warning; use the `probe` helpers below to confirm them in a live game.

## Drink definition

```lua
Mod.game.drinks.add({
    id = 2001,
    name = { en = "Moonshine Mule", ja = "ムーンシャイン・ミュール" },
    description = { en = "A drink that follows the Fam.", ja = "ファムに合わせる酒。" },
    alcohol = function(ctx)
        -- Astaquila-like: tracks half of the Fam's current intoxication (rounded).
        return math.floor((ctx.fam and ctx.fam.alcohol or 0) / 2)
    end,
    tp = 2,                       -- challenge bonus, 1..3
    pool = "special",             -- start | special | rule | card
    cards = { [1] = 50, [3001] = 15 },
    reaction = { "MYMOD_DRINK_HIGH", "MYMOD_DRINK_LOW" },
})
```

| Field | Type | Meaning |
|---|---|---|
| `alcohol` / `abv` | number or `function(ctx)` | Fixed ABV, or a function evaluated when the lineup is built / each turn. Must return a number; it is rounded and clamped to `-99..99`. Specify `alcohol` or `abv`, not both. |
| `tp` | integer 1..3 | Challenge bonus. `api.game_defs` still accepts the historical `0..99`; values outside `1..3` only log a warning. |
| `pool` | `"start"`, `"special"`, `"rule"`, `"card"` | `start` = normal deck, `special` = House Special (`bIsSpecial`), `rule`/`card` = only obtained by a rule/card (`bDrawOnlyByTransform`). Explicit `special` / `onlyByTransform` fields win over the pool mapping. |
| `cards` / `weights` | `{ [skillId] = weight }` | Per-drink card draw weights (`AdditionalSkills`). The game base map is card id 1 = 70, 2 = 20, 3 = 10; overrides are merged over it. Weights are integers 0..1000. Specify `cards` or `weights`, not both. |
| `icon` | string | Mod-relative image path imported as the drink's icon texture. |
| `name` / `description` | string or language table | A plain string, or `{ en = "...", ja = "..." }`. The table is resolved with the current game language (fallback `en`, then the first available language). |
| `reaction` | string or string list | Dialogue text keys stored on the drink for reaction scripts. They are exposed by `drinks.get(id).reaction`; playing them is the job of the dialogue API. |
| `unlockedBySoul` | positive integer soul ID | Registers an acquisition unlock and sets the drink's initial `unlock` flag to `false`. Available in `add` and `addFromFile`. |
| `onConsume` / `onConsumed` | `function(ctx)` | Callback invoked when this drink is consumed (`ctx.id`, `ctx.who`, `ctx.drink`, `ctx.drinks`). Specify `onConsume` or `onConsumed`, not both. |

The fields above other than `unlockedBySoul` work in `Mod.game.drinks.modify(id, patch)`. A patch that only contains extra fields (for
example `{ reaction = { "KEY" } }`) does not need any of the basic fields.

`Mod.game.drinks.get(id)` reports the extras back:

```lua
local d = Mod.game.drinks.get(2001)
-- d.pool, d.cards (effective map), d.cardOverrides, d.reaction, d.alcoholDynamic,
-- d.nameByLang, d.descriptionByLang, d.unlockedBySoul
```

### Unlocking a drink with a soul

```lua
Mod.game.drinks.add({
    id = 3001, name = "Moonshine", pool = "start", unlockedBySoul = 2001,
})
```

Use a soul ID from `Mod.game.souls.get(...).id` or the ID passed to `souls.add`. The soul can be
registered by another mod in either order. Omit `unlock` or set it to `false`. If the link is
[declared only on the soul](souls_economy.md#unlocking-a-drink-on-swallow), the drink must explicitly
set `unlock = false` to stay locked before acquisition in either load order. This registration uses
the existing permanent unlock path for readable permanent souls. The binding is mock-tested and
has not been tested in the game. Next-round unlocks need a known expiry mechanism.

### Dynamic ABV context

`alcohol(ctx)` receives a snapshot taken when the lineup is built:

```lua
ctx = {
    player = { alcohol = 5, max = 20 },   -- nil if no battle is running
    fam    = { alcohol = 9, max = 18 },   -- nil if no battle is running
    level  = 4,                           -- story level
    round  = 7,                           -- round index
    turn   = 2,                           -- battle turn
    difficulty = 0,
    challenge = false,                    -- true in 99 Showdowns / challenge mode
    rules  = { 18 },                      -- active Femme rule ids, best effort
}
```

The function must be pure and fast: it is called on the game thread. Returning a non-number, NaN or
throwing disables the update for that drink and logs a warning (the previous ABV stays).

## Per-drink consumed callback

```lua
Mod.addDrink({
    id = 2001,
    name = "Moonshine Mule",
    abv = 7,
    onConsume = function(ctx)
        Mod.log("%s drank %s (ABV %s)", ctx.who, ctx.drink.name,
            tostring(ctx.drink.alcohol))
    end,
})
```

`onConsume` (and its legacy alias `onConsumed`) runs once for each matching entry in a `Mod.game.on("drink", fn)` notification.
The loader listens to the player and bartender achievement events. It passes the matching
`id`, the drinker (`who` is `"player"` or `"fam"`), the matching entry as `drink` and the
whole notification list as `drinks`. Read the asset’s alcohol value from `ctx.drink.alcohol`.
The notification does not provide before-and-after intoxication snapshots.

The callback’s return value is ignored. Register it in Lua, since JSON cannot contain functions.
See [drink hooks in the game systems guide](../GAME_SYSTEMS.md#8-tested-in-the-game) for the event sources.

## Drink consumption modifiers (`nextDrinkModifier`)

`Mod.nextDrinkModifier(opts)` (also exposed as `Mod.game.drinks.nextModifier(opts)`) queues a modifier that alters ABV and/or prevents busting on upcoming drink consumptions during `GA_MainGameState_Cheer_C:Apply Drink Player` / `Apply Drink Bartender`:

```lua
local handle, err = Mod.nextDrinkModifier({
    target = "player",     -- "player" | "fam" | "bartender" | "both" (required)
    addAbv = 2,            -- additive delta
    multAbv = 2,           -- multiplier
    capAbv = 10,           -- upper ABV cap
    preventPuke = true,    -- clamp alcohol at AlcoholMax and suppress bust
    expires = "drink",     -- "drink" (default) | "turn" | "battle"
    uses = 1,              -- positive integer per targeted drinker when expires == "drink"
})
```

### Evaluation order & stacking

When multiple active modifiers match a drinker (`target == who` or `target == "both"`), they are evaluated in deterministic phases:

1. **`addAbv`**: all matching `addAbv` deltas are added in registration order.
2. **`multAbv`**: all matching `multAbv` factors are multiplied in registration order.
3. **`capAbv`**: the tightest (minimum) `capAbv` is applied (`math.min(abv, capAbv)`).
4. **Rounding & clamping**: the result is rounded half-away-from-zero to an integer and clamped to `-99..99`.
5. **`preventPuke`**: if any matching modifier has `preventPuke = true`, the drinker's resulting alcohol gain is capped to `max(0, AlcoholMax - 1 - AlcoholCurrent)` so they stay below `AlcoholMax` without busting.

### Expiry & cleanup

- `expires = "drink"` (default): decrements `uses` (default `1`) for the targeted drinker after that drinker's drink is applied. For `target = "both"`, each of `"player"` and `"fam"` has its own `uses` counter.
- `expires = "turn"`: expires at the next turn (`SetupDrinkDeck`).
- `expires = "battle"`: expires on run reset / battle end.
- Manual cancellation: `handle:cancel()` deactivates the modifier immediately; `handle:isActive()` checks whether it is still active.
- Mod unload (automatic cleanup): all modifiers registered by a mod are automatically cancelled when the mod is disabled or unloaded.

## Lineup event

```lua
local off = Mod.game.on("lineup", function(ids, ctx)
    -- ids is exactly three drink ids, e.g. { 10, 20, 30 }
    -- Edit the list in place; returning a value is ignored.
    if ctx.challenge then ids[3] = 2001 end
end)
```

The event is emitted from a `BCS_MainGameSubsystem:SetupDrinkDeck` hook (pre, falling back to post) so a
mod can replace the whole three-drink lineup before the board is used. Unknown ids are rejected (the old id
is kept) and a warning is logged. The array may be backed by a `TArray<DrinkDataAsset*>`, a `TArray<int32>`
of ids or an array of structs with a `DrinkID` field; all three are written back.

`Mod.game.drinks.lineup()` returns the ids seen at the last firing, `{}` before the first battle.
`Mod.game.drinks.refresh(id)` re-runs dynamic ABV and card weights immediately (for example after changing
a setting outside a turn).

### Probing the lineup

The exact property that holds the three drinks is not confirmed for every game build. Run this in a battle:

```lua
local info = Mod.game.drinks.probe()
for _, p in ipairs(info.lineupProps) do
    Mod.log("%s found=%s length=%s", p.name, tostring(p.found), tostring(p.length))
end
```

The first candidate with `found=true` and `length=3` is the property the module uses. `sample` contains up
to five `{ key, value }` entries read from the container, which helps confirm that the field really holds
drink assets. If none matches, the lineup event does not fire; report the output so the candidate list can
be corrected.

## Rules: free changes and change cost

Two friendly rule names are accepted in addition to the fields listed by `Mod.game.rules.names()`:

```lua
Mod.game.rules.set("freeChanges", 2) -- number of free Change actions
Mod.game.rules.set("changeCost", 25) -- coin cost of a Change
Mod.game.rules.get("freeChanges")
```

Both are best-effort: the loader tries the known/plausible data-asset and battle-subsystem fields. If none
exists in the running build the call returns `nil, err` and logs once. Probe first:

```lua
local p = Mod.game.rules.probe()
for _, f in ipairs(p.fields.changeCost) do
    Mod.log("changeCost field %s found=%s value=%s", f.name, tostring(f.found), tostring(f.value))
end
```

Values set through these helpers are re-applied when a battle starts, so the game's duplicated rule asset
does not lose them.

## Limitations

- The lineup property, the per-drink card weight property and the free-change/change-cost field names are
  engine details that have not been tested in the game. Everything above fails soft and the `probe` helpers turn
  the first live run into a one-line diagnostic.
- Card weights can be written to a `TMap`; for an array of structs only entries that already exist can be
  updated (a custom card cannot be appended without knowing the struct layout).
- `reaction` keys are stored only; the dialogue API consumes them.
- Do not call `DrinkerStatusComponent:Drink` from Lua; it crashes. See `docs/GAME_SYSTEMS.md`.
