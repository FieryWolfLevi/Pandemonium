# Script-effect cards, `Mod.addCard`, tokens and levels

Extends `Mod.game` and `Mod` with:

* **`Mod.addCard` & script-effect cards** - register custom 4-rank cards with per-rank art (`card_1.png`..`card_4.png` or explicit paths), background/fallback textures, localized text, dynamic rank transitions, and Lua `onUse` callbacks (`Mod.addCard`, `Mod.game.tricks.add`);
* **transient tokens** - Demon's Liver / Bad Buzz style cards (`Mod.game.tricks.addToken`);
* **the level table** - read and change `DT_PlayerLevelStatus` (`Mod.game.levels`).

Everything works on top of the normal `Mod.game.tricks` and `Mod.game.rules` APIs. Calls that need
the running game return `false, err` (or `nil, err`) instead of throwing; failures are written to the
loader log with your mod id.

> These features rely on engine properties that may change between game versions. Use
> `Mod.game.levels.probe()` and the returned `false, err` values to detect a mismatch, and see
> [Limits](#limits) below.

## Script-effect cards

A card registered with `onUse` is cloned from an existing card (`template`, default: Check) and gets
your own name, text, draw rate and requirements. The callback runs when the player uses the card,
just before the game applies the card's own effect. The known effect numbers of the template are
zeroed by default so the template does not add a second, unrelated effect.

```lua
Mod.game.tricks.add{
    id = 4001,
    name = "Peek Behind the Curtain",
    drawRate = 40,
    requiredAlcohol = { 0, 8, 16, 24 },
    description = "Look at a glass and steady the Fam's nerves.",
    onUse = function(ctx)
        ctx.revealGlass(2)              -- 1-based index of a glass on the board
        ctx.addAlcohol("fam", -2)       -- take 2 intoxication off the Fam
        Mod.log("used card %s at rank %d", tostring(ctx.id), ctx.rank)
    end,
}

Mod.game.on("gameStart", function()
    Mod.game.tricks.give(4001)          -- put it in the hand when a battle starts
end)
```

### The `ctx` table

| Field / call | Meaning |
|---|---|
| `ctx.id`, `ctx.trickId`, `ctx.name`, `ctx.info` | card id, name and the raw `trickUsed` payload |
| `ctx.rank` | 1..4, derived from the card's required-alcohol thresholds and your current intoxication |
| `ctx.player`, `ctx.fam` | `{ alcohol, max, object }` snapshots taken before the callback (`object` is the live status component) |
| `ctx.revealGlass(i)` | reveal glass number `i` (1-based, board order) |
| `ctx.setGlassAlcohol(i, value)` | set a glass's ABV (also tries the drink asset attached to the glass) |
| `ctx.addAlcohol(who, n)` | `"player"` or `"fam"`, adds `n` (negative removes), clamped to 0..max |
| `ctx.giveCard(id)` | same as `Mod.game.tricks.give(id)` |

Each helper returns `true` on success or `false, reason`. Unknown glass indices, a missing drifter or
an engine property the game does not have fail soft and do not interrupt the card.

`def.template` chooses the card that is cloned; `def.neutralize = false` keeps that template's own
effect numbers.

### 4-rank art, localization & dynamic rank transitions

`Mod.addCard` (and `Mod.game.tricks.add`) supports 4-rank artwork, localized text, and dynamic rank hooks:

* **Auto-discovered rank art**: if `art`/`icons`/`icon` are omitted for a rank, the loader checks `card_1.png` through `card_4.png` in your mod root or `art/` folder.
* **Explicit art, background & fallback**: pass `art = { "art/r1.png", "art/r2.png", "art/r3.png", "art/r4.png" }`, `icons = { ... }`, `ranks = { [1] = { art = ..., requiredAlcohol = ..., description = ..., params = ... }, ... }`, `background = "art/bg.png"`, and `fallback = "art/fallback.png"`.
* **Localized text**: `name` and `description` accept either strings (passed through `Mod.lang.t`) or language maps (`{ en = "Chill", ja = "チル" }`).
* **Dynamic rank transitions**: when player intoxication crosses a `requiredAlcohol` threshold, the card's detail icon updates automatically and `onRankChange(ctx)` runs with `ctx.rank` and `ctx.previousRank`.

```lua
Mod.addCard({
    id = 4002,
    name = { en = "Frost Sip", ja = "フロスト" },
    template = 3,
    drawRate = 30,
    background = "art/CARD_BACKGROUND.png",
    fallback = "art/LEVEL1.png",
    ranks = {
        [1] = { requiredAlcohol = 0,  art = "art/LEVEL1.png", description = "Rank 1", params = { Value = -10 } },
        [2] = { requiredAlcohol = 10, art = "art/LEVEL2.png", description = "Rank 2", params = { Value = -15 } },
        [3] = { requiredAlcohol = 20, art = "art/LEVEL3.png", description = "Rank 3", params = { Value = -20 } },
        [4] = { requiredAlcohol = 30, art = "art/LEVEL4.png", description = "Rank 4", params = { Value = -30 } },
    },
    onRankChange = function(ctx)
        Mod.log("card %d rank %d -> %d", ctx.id, ctx.previousRank or 1, ctx.rank)
    end,
})
```

## Transient tokens

`addToken` clones Demon's Liver (`template = 101`) or Bad Buzz (`template = 201`). Those cards already
expire after two turns; `turns` is applied to the cloned effect on a best-effort basis, and `perGlass`
is written to its `Value` (the per-glass amount).

```lua
Mod.game.tricks.addToken{
    id = 4010,
    name = "House Special",
    template = 101,     -- Demon's Liver; 201 = Bad Buzz
    perGlass = 2,
    turns = 2,
    drawRate = 15,
}

for _, t in ipairs(Mod.game.tricks.tokens()) do
    Mod.log("token %d: perGlass=%s turns=%d", t.id, tostring(t.perGlass), t.turns)
end
```

If the game has no writable turn/duration property, the token keeps the template's two-turn
lifetime; `tokens()` reports `turnsSet = false` in that case.

## Levels

`Mod.game.levels` is the **Character Level** table API. It reads existing rows of
`/Game/Bacchus/Gameplay/MainGame/DT_PlayerLevelStatus`; offline extraction found 20 rows. These
rows describe character progression rewards and stats.
The column order is known (XP, XP hard, alcohol max, initial hand, hand limit, LP, trick count, soul
capacity) but the struct field names are discovered at runtime by probing the row struct.
Live tables are read through the native `RowMap`/`RowStruct` bridge because `RowMap` is not a
reflected property; `count()`, `get()` and `probe()` work against the live 20 rows.

```lua
local n, err = Mod.game.levels.count()
local row = Mod.game.levels.get(3)
if row then
    Mod.log("Lv3: alcoholMax=%s lives=%s handLimit=%s", row.alcoholMax, row.lives, row.handLimit)
end

Mod.game.levels.modify(3, { alcoholMax = 20, lives = 2, initialHand = 1 })
```

| Call | Result |
|---|---|
| `levels.count()` | number of rows (also reports the row count when only the row names are readable) |
| `levels.get(level)` | `Pndm.LevelRow` with `xp`, `xpHard`, `alcoholMax`, `initialHand`, `handLimit`, `lives`/`lp`, `trickCount`, `soulCapacity` |
| `levels.modify(level, patch)` | writes `xp`, `alcoholMax`, `initialHand`, `handLimit`, `lives` when the table exposes writable row fields; live native snapshots are read-only and return `false, reason` |
| `levels.probe()` | diagnostics: row keys, resolved field names, unresolved columns, first-row values |

This API does not add rows, change the maximum Character Level, or override an XP cap. Those
operations need runtime support for adding DataTable rows and evidence for the game's
level-up/cap behavior. `levels.count()` reports the rows currently visible in the table; it is not
a supported way to extend progression.

**Story Level** is a separate system. The game has five `DA_GameLevel_*` assets with round and
Femme-rule-pool data. This module does not extend those assets or their pools. A Story Level
extension needs asset cloning/reference integration and known fields for rounds, rule
pools, and Femme limits. Do not treat Character Level rows as Story Levels or infer save progress
from either table.

`get` returns `nil, err` for an unknown level or when the row cannot be read. Fields that could not
be resolved are listed in `row.missing`; `row.names` shows which runtime struct field each column
maps to. `modify` verifies every write by reading the value back; on a live native snapshot it
returns `false, err` instead of pretending to change engine memory.

### Field discovery

The DataTable is read through its `RowMap`. If a row value is a raw pointer that the runtime cannot
turn into a struct, the API reports that error and leaves the table untouched. Run this probe in a
real session after loading a save:

```lua
local p = Mod.game.levels.probe()
Mod.log("levels found=%s rows=%s rawPointers=%s", tostring(p.found), tostring(p.rows), tostring(p.rawValuePointers))
for k, name in pairs(p.mapping or {}) do Mod.log("  %s -> %s", k, name) end
for _, missing in ipairs(p.unresolved or {}) do Mod.log("  unresolved: %s", missing) end
if p.firstRow then
    for k, v in pairs(p.firstRow) do Mod.log("  firstRow.%s = %s", k, tostring(v)) end
end
```

## Limits

* The script card still reuses the template's animation, artwork and engine effect class. The callback
  adds behaviour; it cannot replace the template's effect class. Pass `neutralize = false` to keep the
  template's own effect numbers instead of zeroing them.
* `ctx.revealGlass` / `ctx.setGlassAlcohol` depend on `BP_Glass_C` properties that are not tested by
  the public test suite; they log one warning and return `false, err` when nothing matches.
* `ctx.addAlcohol` writes the status component directly when no suitable add/set function exists; the
  HUD may not update until the next game event.
* Level rows are runtime data. `modify` changes the table for future reads and level-ups; already
  cached values on the progress subsystem and the current battle are unaffected.
* Token duration and per-glass amount depend on the cloned effect class. `tokens()` reports whether a
  turn property was found.

## Extending Level 20, XP Caps & Story Levels

`Mod.game.levels.extend(opts)` and `Mod.game.levels.extendStory(opts)` extend character level progression beyond level 20,
raise or customize XP caps, and extend story levels (`GameLevel`):

```lua
local ok, h1 = Mod.game.levels.extend({
    maxLevel = 30,
    xpCap = 50000,
    curve = function(lv)
        return { xp = 10000 + (lv - 20) * 2000, alcoholMax = 100 + (lv - 20) * 5 }
    end,
})

local ok2, h2 = Mod.game.levels.extendStory({ maxStoryLevel = 5 })
```

Convenience helpers on `Mod.game.levels` and `Mod.game.player`:

- `Mod.game.levels.setMaxLevel(maxLevel, curveOrTable?)`, `Mod.game.levels.setXPCap(cap)`, `Mod.game.levels.getExtended(lv)`
- `Mod.game.levels.getStoryLevel()`, `Mod.game.levels.setStoryLevel(lv)`, `Mod.game.levels.getMaxStoryLevel()`
- `Mod.game.player.getLevel()`, `Mod.game.player.setLevel(lv)`, `Mod.game.player.addLevel(delta)`, `Mod.game.player.getMaxLevel()`
- `Mod.game.player.getXP()`, `Mod.game.player.setXP(xp)`, `Mod.game.player.addXP(delta)`, `Mod.game.player.getXPCap()`
- `Mod.game.player.getStoryLevel()`, `Mod.game.player.setStoryLevel(lv)`, `Mod.game.player.getMaxStoryLevel()`

All extensions are ownership-tracked and automatically restored when the mod is disabled.
