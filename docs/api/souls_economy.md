# Souls, player stats, keys and per-run data

Runnable examples: [SoulsAndRules](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/SoulsAndRules), [RunTracker](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/RunTracker).

These APIs are added by `api/game_souls.lua` and `api/run_state.lua`:

* `Mod.addSoul` / `Mod.game.souls` - read, patch, register, slot-assign, and grant souls.
* `Mod.game.player` - read and change the player's intoxication and lives.
* `Mod.game.keys` - read the Silver/Gold/Goddess Fragment key flags.
* `Mod.game.on("coinsChanging", fn)` - change a coin gain before it is applied.
* `Mod.run` - a key/value table that starts empty on every new run.

Soul assets are `BCS_SoulDataAsset` data assets (`DA_Soul_Unique_*`, `DA_Soul_Common_*`, `DA_Soul_Special_*`).
A custom soul is a clone of one of them; its `onSwallow` callback runs when the player takes it.

## Souls

| Call | |
|---|---|
| `Mod.game.souls.list()` | all game and custom souls, sorted by id |
| `Mod.game.souls.get(nameOrPath)` | one soul by numeric id, `soulId`, display name, asset name or full path |
| `Mod.game.souls.modify(nameOrPath, patch)` | change `name`, `description`, `price`, `spawn`/`slots`, `duration` or `enabled` |
| `Mod.addSoul(def)` / `Mod.game.souls.add(def)` | clone a template, set the fields and register the soul |
| `Mod.game.souls.assignSlot(spot, soulRef)` | assign a soul to an existing search-mode slot (`SearchAssignments`) |
| `Mod.game.souls.getAssigned(spot)` | read the soul currently assigned to `spot` |
| `Mod.game.souls.acquire(soulRef, opts?)` | acquire or grant a soul (`permanent` or `nextRound`) |
| `Mod.game.souls.grant(soulRef, duration?)` | grant a soul with explicit `"permanent"` or `"nextRound"` duration |
| `Mod.game.souls.isOwned(soulRef)` | check whether a soul is currently owned or active for next round |
| `Mod.game.souls.isActive(soulRef)` | alias of `Mod.game.souls.isOwned` |
| `Mod.game.souls.getAcquired()` | list all currently owned/active souls |
| `Mod.game.souls.on("swallow", fn)` | observe every soul swallow; returns an unsubscribe function |

A soul entry looks like this:

```lua
local soul = {
  id = 101, name = "Greed", description = "Avarice incarnate",
  price = 50, spawn = "ToiletMirror", spawnValue = 2,
  duration = "permanent", custom = false, loaded = true,
  asset = "DA_Soul_Unique_Greed_01", kind = "Unique", tier = "01",
  path = "/Game/.../DA_Soul_Unique_Greed_01.DA_Soul_Unique_Greed_01",
  textKeys = { name = "SOULS_UNIQUE_GREED01_NAME", text = "...", rank1 = "...", rank2 = "..." },
}
```

`spawn` is a name of the `EBCS_SearchModeInteractPointID` enum when it can be resolved, otherwise
the numeric enum value. The aliases `"bar"` (= `WallMirror`) and `"restroom"` (= `ToiletMirror`) are accepted
by `add` and `modify`.

### Changing a soul

```lua
Mod.game.souls.modify("Greed", { price = 30 })
Mod.game.souls.modify("DA_Soul_Common_LostSoul_01", { price = 25, spawn = "bar" })
```

Modifications are re-applied when a battle starts. Only fields the asset really exposes are written; a
patch that cannot be applied returns `false, reason`.

### Adding a soul (`Mod.addSoul`)

```lua
Mod.addSoul({
  id = 2001,
  name = "Moonshine Soul",
  description = "The next drink is 3 points weaker.",
  price = 25,
  slots = { "restroom", "bar" },   -- or spawn = "restroom" / enum name / value
  duration = "nextRound",          -- default "permanent"
  template = "Greed",              -- existing soul to clone (optional)
  nextRoundEffect = { alcoholMaxBonus = 2 },
  onSwallow = function(ctx)
    Mod.log("swallowed %s (%s)", ctx.name, ctx.source)
    -- ctx = {soul, id, name, path, price, spawn, duration, source, object}
  end,
})
```

Custom ids must be in `1000..99999` (ids below 1000 belong to the game). `Mod.addSoul` (alias of `Mod.game.souls.add`) returns `true` or
`false, reason`; the asset is created on the game thread as soon as `BCS_SoulSubsystem` is ready, registered in `SoulCache` under `soulId` (default `"PNDM_Soul_<id>"`), and retried at the next battle start. The same mod may replace an id; another mod may not take it.

`onSwallow` runs through `BCS_SoulSubsystem:AcquireSoul` when hooked, or via polling on `BCS_PlayerProgressSubsystem:SetCurrentRoundIndex` / `BCS_MainGameSubsystem:SetupDrinkDeck`. Both
paths call the same callback; `ctx.source` is `"hook"`, `"poll"`, or `"api"`.

### Slots, Grants, Persistence, and Expiration

- **Existing slots**: Pass `spawn` or `slots` (e.g. `slots = { "WallMirror", "ToiletMirror" }`) to populate `FixedSpotCandidates` on the asset, or call `Mod.game.souls.assignSlot(spot, soulRef)` to place a soul into `BCS_SoulSubsystem.SearchAssignments` (restored automatically on mod disable/unload).
- **Permanent vs. `nextRound` grants**: `Mod.game.souls.acquire(soulRef, opts)` / `Mod.game.souls.grant(soulRef, duration)` grants a soul immediately. `"permanent"` grants update `AcquiredSoulCounts` and persist across saves (`WriteToSaveData` / `ReadFromSaveData`) and restarts until `runReset`. `"nextRound"` grants queue into `PendingNextRoundSoulIDs` and expire automatically when the round advances or the run resets.
- **Persistence & cleanup**: Custom souls are re-realized before `ReadFromSaveData` so saved `AcquiredSoulCounts` and `PendingNextRoundSoulIDs` survive save/reload, backed by `Mod.data` grant tracking. Disabling or unloading a mod removes its `SoulCache` entry, disables the asset, restores `assignSlot` patches, and clears its pending drink links.

### Unlocking a drink on swallow

```lua
-- Soul mod
Mod.game.souls.add({ id = 2001, name = "Moonshine Soul", unlocksDrink = 3001 })

-- Drink mod (these calls can run in either order)
Mod.game.drinks.add({ id = 3001, name = "Moonshine", pool = "start", unlock = false })
```

With a soul-side-only declaration, set `unlock = false` on the drink in either load order. The base drink
API otherwise unlocks custom drinks when they load. A late declaration cannot undo an unlock that
already happened. The drink mod can alternatively declare [`unlockedBySoul`](game_drinks_ext.md#unlocking-a-drink-with-a-soul),
which sets the initial unlock flag for you. Both declarations can name the same pair.

At battle start, the loader checks for unresolved IDs and warns once per missing ID. If the acquisition
hook fires before the drink is ready, the unlock is retried when the drink registers or the next battle
starts. Disabling a mod clears pending work for its registrations. A detected run reset clears pending
unlocks and keeps the definitions available for future acquisitions.

The binding uses the existing acquisition hook and the native drink unlock used for persistent pool
eligibility. Only a soul with a readable `permanent` duration can trigger it. `nextRound` and unknown
durations log a warning and skip the unlock. Next-round expiry still needs an engine mechanism
that can safely remove the drink from the pool. The acquisition-to-pool path is covered by Lua mocks
and has not been tested in the game.

## Player stats

| Call | |
|---|---|
| `Mod.game.player.get()` | `{alcohol, alcoholMax, lives, coins, playerLevel, level, round}` |
| `Mod.game.player.setAlcohol(v)` | clamped to `0..alcoholMax` |
| `Mod.game.player.setAlcoholMax(v)` | sets the player's maximum intoxication |
| `Mod.game.player.addLives(n)` | add (or subtract, with a negative `n`) lives |
| `Mod.game.player.setLives(n)` | set the player's remaining lives |
| `Mod.game.player.getCoins()` | current balance, or `nil` if player progress is unavailable |
| `Mod.game.player.addCoins(n)` | add coins or pass a negative amount to deduct coins |
| `Mod.game.player.setCoins(n)` | set the balance |

```lua
Mod.game.player.setAlcohol(0)          -- sober up
Mod.game.player.setAlcoholMax(20)
Mod.game.player.addLives(1)
Mod.game.player.setLives(0)            -- last life
```

Setters return `true` or `false, reason`. They prefer the game's own player-progress functions and fall
back to the live drinker status; if the running game exposes no writable field they fail softly and log
once. `setLives` / `addLives` report success only when the readable LP matches the clamped target, and
when no direct setter is available they use the zero-argument `DecreaseLP` one step at a time and
return `false, "lives read-back mismatch"` if lives end partially changed or unchanged. A successful
read-back at the maximum still counts as the requested above-maximum clamp.

`Mod.game.player.addCoins` and `Mod.game.player.setCoins` round down the amount and return
`ok, err`. The latter rejects negative balances and usually applies the difference through
`AddCoin` to refresh the HUD. It falls back to `SetCoin` if the balance is unavailable.
The older `Mod.game.setCoins` calls `SetCoin` directly. Recheck the balance before deducting
or use [the confirmation prompt](ui_widgets.md).

## Keys and inventory flags

```lua
if Mod.game.keys.has("Silver") then Mod.log("Silver key owned") end
if Mod.game.keys.has("Gold") then Mod.log("Gold key owned") end
if Mod.game.keys.has("GoddessFragment") then Mod.log("Goddess Fragment owned") end
```

The built-in names are `"Silver"`, `"Gold"` and `"GoddessFragment"` (`Mod.game.keys.list()` returns them).
The check reads the player-progress flags first and then the owned souls, because the Silver and Gold keys
are granted by the Silver/Gold souls.

Any other name is looked up as a mod-defined flag:

```lua
Mod.run.set("key:FoundThePainting", true)
if Mod.game.keys.has("FoundThePainting") then Mod.log("Found the painting") end
```

`Mod.run` is checked first, then `Mod.data`; a missing flag returns `false`.

## Coins before they change

`Mod.game.on("coinsChanging", fn)` is a pre-hook of `BCS_PlayerProgressSubsystem:AddCoin`. The handler gets
the amount and a best-effort source label and may return a different amount:

```lua
Mod.game.on("coinsChanging", function(delta, source)
  if Mod.game.player.get().level == 1 then
    return delta * 2           -- double every coin gain on level 1
  end
  return delta                 -- nil also keeps the current amount
end)
```

* Handlers run in registration order; each one sees the amount returned by the previous one.
* A fractional result is rounded to the nearest integer.
* A handler that throws is logged and skipped; other handlers still run.
* `coinsChanged(delta, total)` still fires after the game applied the final amount.

## Mod.run

`Mod.run` is a small key/value table for the current run. It is stored in the mod's `data.json` with the
run id, so `Mod.data` keeps surviving across runs while `Mod.run` starts empty.

| Call | |
|---|---|
| `Mod.run.get(key, default)` | read a value |
| `Mod.run.set(key, value)` | write a JSON-encodable value (`nil` deletes) |
| `Mod.run.delete(key)` | delete a key |
| `Mod.run.all()` | copy of all values |
| `Mod.run.reset(reason?)` | start a new run now and return its id |
| `Mod.run.onReset(fn)` | called with `{id, previousId, reason, started, endingId?, detail?}` when a run starts |
| `Mod.run.id()` | id of the current run |
| `Mod.run.started()` | creation time of the current run (Unix seconds) |

A new run starts automatically on every real run boundary, all detected by one shared lifecycle detector:

* a new game - the title screen's **New Game** button or the `SYS_NEWGAME` dialogue flow (with the battle
  start at level 1 / round 0 as a fallback);
* a game over with zero lives (`GA_MainGameState_GameOver`);
* every ending (`GA_MainGameState_Ending*` / `WB_Ending*`, the same observer as `Mod.endings`).

`onReset` fires when a previous run is replaced (the first run of a session is adopted, not reset).
`reason` is `"newGame"`, `"perdition"` (zero-lives game over or `END_000`) or `"ending"`; ending events also
carry `endingId`. The detection is best effort: if the game starts a new run without passing a known
boundary, call `Mod.run.reset()` yourself.

```lua
Mod.run.set("metFemme", true)
if not Mod.run.get("paidTheTab") then Mod.log("The tab is unpaid") end

Mod.run.onReset(function(ctx)
  Mod.log("new run %s (%s)", ctx.id, ctx.reason)
end)
```

Values must be JSON-encodable (strings, numbers, booleans, tables, arrays). `set` returns `false, reason`
when a value cannot be stored. The loader keeps the run record in `Mod.data` under the reserved key
`"_run"`; do not use that key for your own `Mod.data` values.

## Limitations

* Soul field names, the soul cache and the acquisition function are discovered defensively; if a game
  update renames them, reads return `nil` and `add` still creates the asset but may not register it. The
  loader logs a warning once per missing feature.
* Custom soul text is written as literal `FText` when the asset has text fields. If it only has
  localization keys, the loader writes generated `SOULS_*` keys and uses `Mod.text.add` when that module is
  available; otherwise the game shows the key until a text-table row exists.
* `duration = "nextRound"` and the exact spawn enum values depend on fields that are not exposed by every
  soul template. Check `Mod.game.souls.get(id)` after adding one.
