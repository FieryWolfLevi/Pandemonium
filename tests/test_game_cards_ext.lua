-- Tests for api/game_cards_ext.lua (script cards, transient tokens, level table).
-- Engine globals are faked per test; the pure helpers run without any engine.
local cards = require("api.game_cards_ext")
local test, eq = T.test, T.eq

local function fakeObj(props)
    local o = props or {}
    o.IsValid = function() return o._alive ~= false end
    o.GetAddress = function() return tostring(o) end
    return o
end

local function fakeStatus(alcohol, max)
    return fakeObj({
        AlcoholCurrent = alcohol,
        AlcoholMax = max,
        AddAlcohol = function(self, n) self.AlcoholCurrent = math.min(self.AlcoholMax, self.AlcoholCurrent + n) end,
    })
end

local function withGlobals(g, fn)
    local saved = {}
    for k, v in pairs(g) do saved[k] = _G[k]; _G[k] = v end
    local ok, err = pcall(fn)
    for k in pairs(g) do _G[k] = saved[k] end
    if not ok then error(err, 0) end
end

---------------------------------------------------------------------------------------------------
-- pure helpers
---------------------------------------------------------------------------------------------------
test("cards-ext: script card normalises and neutralises the template", function()
    local t, fn = cards.normalizeScriptCard({ id = 4001, name = "Peek", onUse = function() end })
    T.truthy(t); eq(type(fn), "function")
    eq(t.template, cards.DEFAULT_SCRIPT_TEMPLATE)
    eq(t.params.Value, 0); eq(t.params.Multiply, 1); eq(t.params.RandomPercent, 0)
    eq(t.description, "")
    local t2 = assert(cards.normalizeScriptCard({ id = 4002, name = "Raw", template = 4, neutralize = false,
        params = { Value = 3 }, onUse = function() end }))
    eq(t2.template, 4); eq(t2.params.Value, 3)
    local _, e1 = cards.normalizeScriptCard({ id = 4003, name = "X" }); T.contains(e1, "onUse")
    local _, e2 = cards.normalizeScriptCard({ id = 5, name = "X", onUse = function() end }); T.contains(e2, "out of range")
    local _, e3 = cards.normalizeScriptCard({ id = 4004, name = "X", onUse = function() end, params = { Evil = 1 } })
    T.contains(e3, "unknown effect parameter")
end)

test("cards-ext: token normalises templates, perGlass and turns", function()
    local t, meta = assert(cards.normalizeToken({ id = 4101, name = "Liver", perGlass = 2 }))
    eq(t.template, 101); eq(t.params.Value, 2); eq(meta.turns, 2); eq(meta.perGlass, 2)
    local t2, m2 = assert(cards.normalizeToken({ id = 4102, name = "Buzz", template = 201, perGlass = -1, turns = 3 }))
    eq(t2.template, 201); eq(t2.params.Value, -1); eq(m2.turns, 3)
    local _, e1 = cards.normalizeToken({ id = 4103, name = "X", template = 5 }); T.contains(e1, "101")
    local _, e2 = cards.normalizeToken({ id = 4104, name = "X", turns = 0 }); T.contains(e2, "turns")
    local _, e3 = cards.normalizeToken({ id = 4105, name = "X", perGlass = "1" }); T.contains(e3, "perGlass")
    local _, e4 = cards.normalizeToken({ id = 4106, name = "X", perGlass = 100 }); T.contains(e4, "perGlass")
end)

test("cards-ext: rank from required-alcohol thresholds", function()
    eq(cards.rankFromThresholds({ 2, 14, 26, 38 }, 0), 1)
    eq(cards.rankFromThresholds({ 2, 14, 26, 38 }, 1), 1)
    eq(cards.rankFromThresholds({ 2, 14, 26, 38 }, 14), 2)
    eq(cards.rankFromThresholds({ 2, 14, 26, 38 }, 27), 3)
    eq(cards.rankFromThresholds({ 2, 14, 26, 38 }, 99), 4)
    eq(cards.rankFromThresholds(nil, 5), 1)
    eq(cards.rankFromThresholds({ 2, 14 }, "bad"), 1)
end)

test("cards-ext: level keys parse and match", function()
    eq(cards.parseLevelKey("1"), 1)
    eq(cards.parseLevelKey("Lv03"), 3)
    eq(cards.parseLevelKey("row_20"), 20)
    eq(cards.parseLevelKey("none"), nil)
    T.truthy(cards.keyMatchesLevel("Lv3", 3)); T.truthy(cards.keyMatchesLevel("3", 3)); T.falsy(cards.keyMatchesLevel("Lv30", 3))
end)

local function sampleRows()
    local out = {}
    for i = 1, 20 do
        out[i] = { level = i, values = {
            XP = (i - 1) * 100,
            XPHard = (i - 1) * 50,
            AlcoholMax = 14 + i,
            InitialHand = (i >= 15 and 2) or (i >= 6 and 1) or 0,
            HandLimit = 1 + i,
            LP = (i >= 10 and 3) or (i >= 6 and 2) or (i >= 3 and 1) or 0,
            TrickCount = 2 + i,
            SoulCapacity = 6 + i,
        } }
    end
    return out
end

test("cards-ext: resolve level columns by name, type and order", function()
    local m = cards.resolveLevelColumns(sampleRows())
    eq(m.xp, "XP"); eq(m.xpHard, "XPHard"); eq(m.alcoholMax, "AlcoholMax")
    eq(m.initialHand, "InitialHand"); eq(m.handLimit, "HandLimit")
    eq(m.lives, "LP"); eq(m.trickCount, "TrickCount"); eq(m.soulCapacity, "SoulCapacity")
end)

test("cards-ext: resolver falls back to aliases and never reuses a name", function()
    local rows = sampleRows()
    for _, r in ipairs(rows) do
        r.values.MaxAlcohol = r.values.AlcoholMax; r.values.AlcoholMax = nil
        r.values.Lives = r.values.LP; r.values.LP = nil
    end
    local m = cards.resolveLevelColumns(rows)
    eq(m.alcoholMax, "MaxAlcohol"); eq(m.lives, "Lives")

    local once = {}
    for i = 1, 5 do once[i] = { level = i, values = { XP = i * 10, AlcoholMax = 14 + i, HandLimit = 1 + i } } end
    local m2 = cards.resolveLevelColumns(once)
    eq(m2.xp, "XP"); eq(m2.alcoholMax, "AlcoholMax"); eq(m2.handLimit, "HandLimit")
    eq(m2.xpHard, nil); eq(m2.lives, nil) -- no value sequences left to take
end)

test("cards-ext: resolver rejects wrong types and non-monotonic sequences", function()
    local rows = sampleRows()
    for i, r in ipairs(rows) do
        r.values.AlcoholMax = 20 - i -- decreasing -> exact name must be skipped
        r.values.MaxAlcohol = 14 + i
        r.values.XP = 1.5 -- non-integer -> skip XP entirely
    end
    local m = cards.resolveLevelColumns(rows)
    eq(m.alcoholMax, "MaxAlcohol"); eq(m.xp, nil)
end)

test("cards-ext: level patch validation and clamping", function()
    local p, e = cards.normalizeLevelPatch({ alcoholMax = 50.4, lives = -2, handLimit = 9999 })
    T.truthy(p); eq(e, nil); eq(p.alcoholMax, 50); eq(p.lives, 0); eq(p.handLimit, 999)
    local _, e1 = cards.normalizeLevelPatch({ nonsense = 1 }); T.contains(e1, "unknown field")
    local _, e2 = cards.normalizeLevelPatch({ lives = "1" }); T.contains(e2, "number")
    local _, e3 = cards.normalizeLevelPatch({}); T.contains(e3, "no known fields")
end)

---------------------------------------------------------------------------------------------------
-- per-mod facade: script cards and tokens
---------------------------------------------------------------------------------------------------
local function fakeGame()
    local rec = { added = {}, given = {}, handlers = {} }
    local g = {
        tricks = {
            add = function(def) rec.added[#rec.added + 1] = def; return true end,
            give = function(id) rec.given[#rec.given + 1] = id; return true end,
        },
        on = function(name, fn) rec.handlers[name] = fn; return function() end end,
    }
    return g, rec
end

test("cards-ext: script card add delegates a neutralised clone and runs onUse from trickUsed", function()
    local g, rec = fakeGame()
    local Mod = { game = g, timer = {} }
    local ext = cards.forMod({ id = "CardsTest", dir = "Mods/CardsTest/" }, {}, Mod)
    T.truthy(ext.tricks and ext.levels)

    local used
    local ok, err = ext.tricks.add({ id = 4201, name = "Scripted", onUse = function(ctx) used = ctx end })
    T.truthy(ok, err)
    eq(#rec.added, 1); eq(rec.added[1].id, 4201); eq(rec.added[1].onUse, nil)
    eq(rec.added[1].template, cards.DEFAULT_SCRIPT_TEMPLATE)
    eq(type(rec.handlers.trickUsed), "function")

    rec.handlers.trickUsed({ id = 4201, name = "Scripted" })
    T.truthy(used); eq(used.id, 4201); eq(used.rank, 1)
    eq(type(used.revealGlass), "function"); eq(type(used.setGlassAlcohol), "function")
    eq(type(used.addAlcohol), "function"); eq(type(used.giveCard), "function")

    -- A plain card is passed through unchanged.
    local ok2 = ext.tricks.add({ id = 4202, name = "Plain" })
    T.truthy(ok2); eq(#rec.added, 2); eq(rec.added[2].onUse, nil)
end)

test("cards-ext: onUse errors are logged, not thrown back into the game", function()
    local g, rec = fakeGame()
    local ext = cards.forMod({ id = "CardsErr", dir = "Mods/CardsErr/" }, {}, { game = g, timer = {} })
    assert(ext.tricks.add({ id = 4203, name = "Boom", onUse = function() error("boom") end }))
    local ok = pcall(rec.handlers.trickUsed, { id = 4203, name = "Boom" })
    T.truthy(ok, "handler must not throw")
    local found
    for i = #T.logs, 1, -1 do
        if T.logs[i]:find("onUse failed", 1, true) then found = T.logs[i]; break end
    end
    T.truthy(found, "expected an onUse failure log line")
end)

test("cards-ext: token add clones 101/201 and records metadata", function()
    local g, rec = fakeGame()
    local Mod = { game = g, timer = {} }
    local ext = cards.forMod({ id = "TokenTest", dir = "Mods/TokenTest/" }, {}, Mod)
    local ok, err = ext.tricks.addToken({ id = 4210, name = "House Liver", perGlass = 2 })
    T.truthy(ok, err)
    eq(rec.added[1].template, 101); eq(rec.added[1].params.Value, 2)
    local list = ext.tricks.tokens()
    eq(#list, 1); eq(list[1].id, 4210); eq(list[1].turns, 2); eq(list[1].perGlass, 2)
    local ok2 = ext.tricks.addToken({ id = 4211, name = "House Buzz", template = 201, perGlass = -1, turns = 2 })
    T.truthy(ok2); eq(rec.added[2].template, 201)
    local _, e = ext.tricks.addToken({ id = 4212, name = "Bad", template = 7 }); T.contains(e, "101")
end)

test("cards-ext: ctx helpers use live objects best effort", function()
    local player = fakeObj({ DrinkerStatus = fakeStatus(5, 20) })
    local fam = fakeObj({ DrinkerStatus = fakeStatus(3, 18) })
    local glass = fakeObj({ Alcohol = 3 })
    local trick = fakeObj({ SkillItemID = 4300, RankRequiredAlcohol = { 2, 10, 20, 30 } })
    local g, rec = fakeGame()
    local Mod = { game = g, timer = {} }
    local ext = cards.forMod({ id = "CtxTest", dir = "Mods/CtxTest/" }, {}, Mod)
    local seen
    assert(ext.tricks.add({ id = 4300, name = "Ctx", onUse = function(ctx) seen = ctx end }))
    withGlobals({
        FindFirstOf = function(class)
            if class == cards.PATHS.playerClass then return player end
            if class == cards.PATHS.famClass then return fam end
            return nil
        end,
        FindAllOf = function(class)
            if class == cards.PATHS.glassClass then return { glass } end
            if class == cards.PATHS.trickClass then return { trick } end
            return {}
        end,
    }, function()
        rec.handlers.trickUsed({ id = 4300, name = "Ctx" })
        T.truthy(seen)
        eq(seen.player.alcohol, 5); eq(seen.player.max, 20)
        eq(seen.fam.alcohol, 3); eq(seen.fam.max, 18)
        eq(seen.rank, 1) -- rank 1 threshold is 2, rank 2 is 10; alcohol 5 is rank 1
        T.truthy(seen.revealGlass(1)); eq(glass.bIsRevealed, true)
        T.truthy(seen.setGlassAlcohol(1, 9)); eq(glass.Alcohol, 9)
        T.truthy(seen.addAlcohol("fam", 4)); eq(fam.DrinkerStatus.AlcoholCurrent, 7)
        T.falsy(seen.addAlcohol("nobody", 1))
        T.truthy(seen.giveCard(4300)); eq(rec.given[1], 4300)
        T.falsy(seen.revealGlass(9))
    end)
end)

---------------------------------------------------------------------------------------------------
-- per-mod facade: levels against a fake DataTable
---------------------------------------------------------------------------------------------------
local function fakeDataTable(rows)
    local keys = {}
    for i, r in ipairs(rows) do keys[i] = r.key end
    local map = {
        ForEach = function(_, fn)
            for _, r in ipairs(rows) do fn(r.key, { get = function() return r.row end }) end
        end,
        GetArrayNum = function() return #rows end,
    }
    return fakeObj({
        RowMap = map,
        GetRowNames = function() return { GetArrayNum = function() return #keys end,
            __index = function(_, i) return keys[i] end } end,
    })
end

test("cards-ext: levels get/modify/count/probe on a fake DataTable", function()
    local rows, data = {}, {}
    for i = 1, 20 do
        local row = {
            XP = (i - 1) * 100, XPHard = (i - 1) * 50, AlcoholMax = 14 + i,
            InitialHand = (i >= 15 and 2) or (i >= 6 and 1) or 0, HandLimit = 1 + i,
            LP = (i >= 10 and 3) or (i >= 6 and 2) or (i >= 3 and 1) or 0,
            TrickCount = 2 + i, SoulCapacity = 6 + i,
        }
        rows[i] = { key = "Lv" .. i, row = row }
        data[i] = row
    end
    local dt = fakeDataTable(rows)
    local g, rec = fakeGame()
    local ext = cards.forMod({ id = "LevelTest", dir = "Mods/LevelTest/" }, {}, { game = g, timer = {} })
    withGlobals({ StaticFindObject = function(path) if path == cards.PATHS.levelTable then return dt end end }, function()
        eq(ext.levels.count(), 20)
        local row = assert(ext.levels.get(3))
        eq(row.level, 3); eq(row.xp, 200); eq(row.xpHard, 100); eq(row.alcoholMax, 17)
        eq(row.initialHand, 0); eq(row.handLimit, 4); eq(row.lives, 1); eq(row.lp, 1)
        eq(row.trickCount, 5); eq(row.soulCapacity, 9); eq(#row.missing, 0)

        local ok, err = ext.levels.modify(3, { lives = 2, alcoholMax = 20, initialHand = 1 })
        T.truthy(ok, err)
        eq(data[3].LP, 2); eq(data[3].AlcoholMax, 20); eq(data[3].InitialHand, 1)
        local after = assert(ext.levels.get(3)); eq(after.lives, 2); eq(after.alcoholMax, 20)

        local ok2, e2 = ext.levels.modify(3, { nonsense = 1 }); T.falsy(ok2); T.contains(e2, "unknown field")
        local ok3, e3 = ext.levels.modify(99, { lives = 1 }); T.falsy(ok3); T.contains(e3, "not found")
        local none = ext.levels.get(99); eq(none, nil)

        local p = ext.levels.probe()
        T.truthy(p.found); eq(p.rows, 20); eq(p.mapping.lives, "LP"); eq(#p.unresolved, 0)
        eq(p.firstRowValues.alcoholMax, 15)
    end)
    dt._alive = false
end)

test("cards-ext: levels read a native row snapshot when RowMap is not reflected", function()
    local snapshot = {}
    for i = 1, 20 do
        snapshot["Lv" .. i] = {
            XP = (i - 1) * 100, XPHard = (i - 1) * 50, AlcoholMax = 14 + i,
            InitialHand = (i >= 15 and 2) or (i >= 6 and 1) or 0, HandLimit = 1 + i,
            LP = (i >= 10 and 3) or (i >= 6 and 2) or (i >= 3 and 1) or 0,
            TrickCount = 2 + i, SoulCapacity = 6 + i,
        }
    end
    local dt = fakeObj({}) -- deliberately no Lua `RowMap`
    local g = fakeGame()
    local ext = cards.forMod({ id = "NativeLevels", dir = "Mods/NativeLevels/" }, {}, { game = g, timer = {} })
    local calls = 0
    withGlobals({
        StaticFindObject = function(path) if path == cards.PATHS.levelTable then return dt end end,
        GetDataTableRows = function(obj)
            calls = calls + 1
            eq(obj, dt)
            return snapshot
        end,
    }, function()
        eq(ext.levels.count(), 20)
        eq(calls, 1)
        local row = assert(ext.levels.get(3))
        eq(row.level, 3); eq(row.xp, 200); eq(row.xpHard, 100); eq(row.alcoholMax, 17)
        eq(row.initialHand, 0); eq(row.handLimit, 4); eq(row.lives, 1); eq(row.lp, 1)
        eq(row.trickCount, 5); eq(row.soulCapacity, 9); eq(#row.missing, 0)
        local p = ext.levels.probe()
        T.truthy(p.found); eq(p.rows, 20); eq(p.mapping.lives, "LP"); eq(#p.unresolved, 0)
        -- Live snapshots are read-only; modify must not pretend it wrote the engine.
        local ok, err = ext.levels.modify(3, { lives = 2 })
        T.falsy(ok); T.contains(err, "read-only")
    end)
    dt._alive = false
end)

test("cards-ext: levels fail soft without a game", function()
    local g = fakeGame()
    local ext = cards.forMod({ id = "NoGame", dir = "Mods/NoGame/" }, {}, { game = g, timer = {} })
    local n, err = ext.levels.count(); eq(n, 0); T.truthy(err)
    local r, rerr = ext.levels.get(1); eq(r, nil); T.truthy(rerr)
    local ok, merr = ext.levels.modify(1, { lives = 1 }); T.falsy(ok); T.truthy(merr)
    local p = ext.levels.probe(); eq(p.found, false); T.truthy(p.error)
end)

test("cards-ext: owned level patches survive out-of-order disable and report write failures", function()
    local backing = { XP = 200, AlcoholMax = 20, HandLimit = 5, LP = 1 }
    local reject = false
    local row = setmetatable({}, {
        __index = backing,
        __newindex = function(_, key, value)
            if reject and key == "LP" then error("row is read-only") end
            backing[key] = value
        end,
    })
    local dt = fakeDataTable({ { key = "Lv3", row = row } })
    local a, b = { id = "LevelA" }, { id = "LevelB" }
    local g = fakeGame()
    local x = cards.forMod(a, {}, { game = g })
    local y = cards.forMod(b, {}, { game = g })
    local drain = require("core.ownership").drain
    withGlobals({ StaticFindObject = function(path) if path == cards.PATHS.levelTable then return dt end end }, function()
        T.truthy(x.levels.modify(3, { lives = 2 }))
        T.truthy(y.levels.modify(3, { lives = 3 }))
        T.truthy(drain(a.cleanups)); eq(row.LP, 3)
        T.truthy(drain(b.cleanups)); eq(row.LP, 1)
        T.truthy(x.levels.modify(3, { lives = 2, alcoholMax = 21 }))
        reject = true
        local ok, err = drain(a.cleanups)
        eq(ok, false); T.contains(err, "row is read-only")
        eq(row.AlcoholMax, 20)
        eq(row.LP, 2)
    end)
end)

---------------------------------------------------------------------------------------------------
-- D01: Mod.addCard, 4-rank art, localization, dynamic rank transitions & automatic cleanup
---------------------------------------------------------------------------------------------------
test("cards-ext: localized text resolves language maps, fallbacks and Mod.lang.t", function()
    eq(cards.resolveLocalizedText("Plain", "ja-JP"), "Plain")
    eq(cards.resolveLocalizedText("key.name", "ja-JP", function(k) return k == "key.name" and "Translated" or k end), "Translated")
    eq(cards.resolveLocalizedText({ en = "Frost", ja = "フロスト" }, "ja-JP"), "フロスト")
    eq(cards.resolveLocalizedText({ en = "Frost", ja = "フロスト" }, "fr-FR"), "Frost")
    local arr = cards.resolveLocalizedText({
        { en = "R1", ja = "ランク1" },
        { en = "R2", ja = "ランク2" },
    }, "ja")
    eq(arr[1], "ランク1"); eq(arr[2], "ランク2")
end)

test("cards-ext: resolveCardArtPaths discovers card_1..4.png, explicit art, background and fallback", function()
    local existing = {
        ["Mods/A/card_1.png"] = true,
        ["Mods/A/art/card_2.png"] = true,
    }
    local info = cards.resolveCardArtPaths({ background = "art/bg.png", fallback = "art/fb.png" }, "Mods/A/", function(p) return existing[p] == true end)
    eq(info.rankArt[1], "card_1.png")
    eq(info.rankArt[2], "art/card_2.png")
    eq(info.rankArt[3], "art/fb.png")
    eq(info.rankArt[4], "art/fb.png")
    eq(info.background, "art/bg.png")
    eq(info.fallback, "art/fb.png")

    local explicit = cards.resolveCardArtPaths({
        art = { ranks = { "r1.png", "r2.png" }, background = "bg2.png", fallback = "fb2.png" },
    }, "Mods/B/", function() return false end)
    eq(explicit.rankArt[1], "r1.png")
    eq(explicit.rankArt[2], "r2.png")
    eq(explicit.rankArt[3], "fb2.png")
    eq(explicit.rankArt[4], "fb2.png")
    eq(explicit.background, "bg2.png")
end)

test("cards-ext: normalizeCard handles 4 ranks, localization, art, onUse and validation", function()
    local def, meta = assert(cards.normalizeCard({
        id = 4201,
        name = { en = "Aether", ja = "エーテル" },
        background = "art/bg.png",
        fallback = "art/fb.png",
        ranks = {
            [1] = { requiredAlcohol = 0, art = "art/1.png", description = { en = "D1", ja = "説明1" }, params = { Value = -5 } },
            [2] = { requiredAlcohol = 10, art = "art/2.png", description = { en = "D2", ja = "説明2" }, params = { Value = -10 } },
            [3] = { requiredAlcohol = 20, art = "art/3.png", description = { en = "D3", ja = "説明3" }, params = { Value = -15 } },
            [4] = { requiredAlcohol = 30, art = "art/4.png", description = { en = "D4", ja = "説明4" }, params = { Value = -20 } },
        },
        onUse = function() end,
        onRankChange = function() end,
    }, { lang = "ja-JP", modDir = "Mods/X/", fileExists = function() return false end }))

    eq(def.name, "エーテル")
    eq(def.template, cards.DEFAULT_SCRIPT_TEMPLATE)
    eq(def.requiredAlcohol[1], 0); eq(def.requiredAlcohol[4], 30)
    eq(def.description[1], "説明1"); eq(def.description[4], "説明4")
    eq(def.rankArt[1], "art/1.png"); eq(def.rankArt[4], "art/4.png")
    eq(def.background, "art/bg.png"); eq(def.fallback, "art/fb.png")
    eq(def.rankParams[2].Value, -10)
    eq(type(meta.onUse), "function")
    eq(type(meta.onRankChange), "function")

    local _, badCb = cards.normalizeCard({ id = 4202, name = "Bad", onRankChange = "nope" })
    T.contains(badCb, "onRankChange")
    local _, badRank = cards.normalizeCard({ id = 4203, name = "Bad", ranks = { [1] = "bad" } })
    T.contains(badRank, "ranks[1]")
end)

test("cards-ext: dynamic rank transitions fire onRankChange, update Icon, and clean up via ownership", function()
    local drain = require("core.ownership").drain
    local added, transitions, hooks = {}, {}, {}
    local trickObj = fakeObj({ SkillItemID = 4301, Icon = "init", RankRequiredAlcohol = { 0, 10, 20, 30 } })
    local playerSt = fakeStatus(0, 50)
    local player = fakeObj({ DrinkerStatus = playerSt })
    local g = fakeGame()
    g.tricks.add = function(def) added[#added + 1] = def; return true end
    g.on = function(ev, fn) hooks[ev] = hooks[ev] or {}; hooks[ev][#hooks[ev] + 1] = fn; return function() end end

    local m = { id = "CardMod", dir = "Mods/CardMod/" }
    local mod = {
        game = g,
        lang = { current = function() return "en" end, t = function(s) return s end },
        assets = { texture = function(p) return fakeObj({ _path = p }) end },
    }
    local ext = cards.forMod(m, {}, mod)
    T.truthy(ext.addCard({
        id = 4301,
        name = "Shift",
        art = { "art/r1.png", "art/r2.png", "art/r3.png", "art/r4.png" },
        requiredAlcohol = { 0, 10, 20, 30 },
        onRankChange = function(ctx)
            transitions[#transitions + 1] = { prev = ctx.previousRank, rank = ctx.rank }
        end,
    }))
    eq(#added, 1)

    withGlobals({
        FindFirstOf = function(cls) if cls == cards.PATHS.playerClass then return player end end,
        FindAllOf = function(cls) if cls == cards.PATHS.trickClass then return { trickObj } end return {} end,
    }, function()
        playerSt.AlcoholCurrent = 22
        for _, fn in ipairs(hooks.turnStart or {}) do fn() end
        eq(#transitions, 1)
        eq(transitions[1].prev, 1)
        eq(transitions[1].rank, 3)
        eq(trickObj.Icon._path, "art/r3.png")

        -- automatic cleanup removes card tracking so further events do not fire
        T.truthy(drain(m.cleanups))
        playerSt.AlcoholCurrent = 35
        for _, fn in ipairs(hooks.turnStart or {}) do fn() end
        eq(#transitions, 1)
    end)
end)
