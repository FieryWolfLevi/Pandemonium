local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_cards_ext: script-effect cards, transient token cards and the player level DataTable.
--
--  * tricks.add{ ..., onUse = function(ctx) end } registers a card cloned from a harmless template; the Lua
--    callback runs from the (verified) pre-hook of BCS_MainGameSubsystem:NotifyTrickUsed, i.e. from the
--    game's `trickUsed` event.
--  * tricks.addToken{ id, name, perGlass=, turns=, template=101|201 } clones Demon's Liver (101) or Bad Buzz
--    (201) and applies the per-glass amount (the turn timer is engine-side and tuned best effort).
--  * levels.get/modify/count/probe read and write rows of DT_PlayerLevelStatus.
--
-- Everything that needs the engine is best effort: features return `nil, err` / `false, err`, never throw
-- into the game, and unverified field names are probed at runtime. Pure helpers are unit tested.
local log = require("core.log")
local defs = require("api.game_defs")
local lang = require("api.lang")
local fs = require("core.fs")

local M = {}

-- Engine paths / class names. Anything not proven in docs/GAME_SYSTEMS.md is marked untested.
local PATHS = {
    trickUsed = "/Script/Bacchus.BCS_MainGameSubsystem:NotifyTrickUsed", -- tested (hook fires in a real game)
    levelTable = "/Game/Bacchus/Gameplay/MainGame/DT_PlayerLevelStatus", -- from the offline data extraction
    levelTableShort = "DT_PlayerLevelStatus",
    dataTableClass = "DataTable",
    glassClass = "BP_Glass_C",                 -- untested
    playerClass = "BCS_Drinker_Player",        -- tested
    famClass = "BCS_Drinker_Bartender",        -- tested
    trickClass = "BCS_SkillItemDataAsset",     -- tested
}
M.PATHS = PATHS

M.MIN_CUSTOM_ID = defs.MIN_CUSTOM_ID
M.MAX_CUSTOM_ID = defs.MAX_CUSTOM_ID

-- A card whose own effect is close to harmless. The engine still executes the template's effect, so the
-- script-card helper zeroes the known numeric effect parameters by default (`neutralize = false` keeps them).
-- untested: "1" is the game's Check card; if it still reveals/fails visibly, pass another template id.
M.DEFAULT_SCRIPT_TEMPLATE = 1
-- Neutral numeric values for the effect parameters the game's BP_SkillEffect_* classes expose.
M.NEUTRAL_PARAMS = { Value = 0, Multiply = 1, Multiplier = 1, AlcoholMultiplier = 1, RandomPercent = 0 }

-- Demon's Liver / Bad Buzz. Both already expire after two turns (see the plan's verified data).
M.TOKEN_TEMPLATES = { [101] = true, [201] = true }
M.DEFAULT_TOKEN_TURNS = 2

---------------------------------------------------------------------------------------------------
-- small helpers
---------------------------------------------------------------------------------------------------
local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function addr(o)
    if not valid(o) then return nil end
    local ok, v = pcall(function() return o:GetAddress() end)
    return ok and v or nil
end

local function fullName(o)
    if not valid(o) then return nil end
    local ok, n = pcall(function() return o:GetFullName() end)
    if ok and type(n) == "string" then return n end
    return nil
end

local function isInt(v) return type(v) == "number" and v == math.floor(v) and v == v end
local function isNum(v) return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge end

local function copy(t)
    local out = {}
    for k, v in pairs(t or {}) do out[k] = v end
    return out
end

local function mergeSafe(base, over)
    local out = copy(base)
    for k, v in pairs(over or {}) do out[k] = v end
    return out
end

local WARNED = {}
local function warnOnce(owner, key, fmt, ...)
    local id = tostring(owner) .. ":" .. tostring(key)
    if WARNED[id] then return end
    WARNED[id] = true
    log.modWarn(owner, fmt, ...)
end

local function gameThread(fn)
    if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(fn) else fn() end
end

local function paramValue(v)
    if v == nil then return nil end
    local ok, x = pcall(function() return v:get() end)
    if ok then return x end
    return v
end

local function keyString(k)
    local v = k
    if type(v) ~= "string" then pcall(function() v = k:get() end) end
    if type(v) ~= "string" then pcall(function() v = v:ToString() end) end
    return tostring(v)
end

---------------------------------------------------------------------------------------------------
-- pure: card definitions
---------------------------------------------------------------------------------------------------
-- Returns the normalised trick definition and the onUse callback, or nil, err.
function M.normalizeScriptCard(def)
    if type(def) ~= "table" then return nil, "script card definition must be an object" end
    if type(def.onUse) ~= "function" then return nil, "script card needs onUse = function(ctx) end" end
    local core = copy(def)
    core.onUse = nil
    core.neutralize = nil
    if core.template == nil then core.template = M.DEFAULT_SCRIPT_TEMPLATE end
    if def.params ~= nil and type(def.params) ~= "table" then return nil, "params must be an object" end
    core.neutralize = def.neutralize ~= false
    if core.neutralize then core.params = mergeSafe(M.NEUTRAL_PARAMS, def.params) end
    -- Cloned template text would lie about the card; default to an empty description.
    if core.description == nil then core.description = "" end
    local t, err = defs.normalizeTrick(core)
    if not t then return nil, err end
    return t, def.onUse
end

-- Returns the normalised trick definition and a metadata table, or nil, err.
function M.normalizeToken(def)
    if type(def) ~= "table" then return nil, "token definition must be an object" end
    local template = def.template
    if template == nil then template = 101 end
    if not M.TOKEN_TEMPLATES[template] then
        return nil, "template must be 101 (Demon's Liver) or 201 (Bad Buzz)"
    end
    local turns = def.turns
    if turns == nil then turns = M.DEFAULT_TOKEN_TURNS end
    if not isInt(turns) or turns < 1 or turns > 99 then return nil, "turns must be an integer 1..99" end
    local perGlass = def.perGlass
    if perGlass ~= nil and (not isInt(perGlass) or perGlass < -99 or perGlass > 99) then
        return nil, "perGlass must be an integer -99..99"
    end
    local core = copy(def)
    core.turns = nil
    core.perGlass = nil
    core.template = template
    if core.description == nil then core.description = "" end
    local params = copy(def.params)
    if perGlass ~= nil then params.Value = perGlass end
    core.params = params
    local t, err = defs.normalizeTrick(core)
    if not t then return nil, err end
    return t, { turns = turns, perGlass = perGlass, template = template }
end

-- Highest rank (1..4) whose required-alcohol threshold is <= alcohol; 1 when unknown.
function M.rankFromThresholds(thresholds, alcohol)
    if type(thresholds) ~= "table" or not isNum(alcohol) then return 1 end
    local rank = 1
    for i = 1, math.min(#thresholds, 4) do
        local n = thresholds[i]
        if isNum(n) and alcohol >= n then rank = i end
    end
    return rank
end

local function isArrayLike(t)
    if type(t) ~= "table" then return false end
    local hasNum, hasStr = false, false
    for k in pairs(t) do
        if type(k) == "number" then hasNum = true else hasStr = true end
    end
    return hasNum and not hasStr
end

local function pickLocalizedFromMap(tbl, langCode)
    local lowerMap = {}
    for k, v in pairs(tbl) do
        if type(k) == "string" then lowerMap[k:gsub("_", "-"):lower()] = v end
    end
    for _, c in ipairs(lang.candidates(langCode)) do
        if lowerMap[c] ~= nil then return lowerMap[c] end
    end
    if lowerMap["en"] ~= nil then return lowerMap["en"] end
    for _, v in pairs(tbl) do return v end
    return nil
end

-- Resolves a string, localized map ({ en = ..., ja = ... }), or 1..4 rank array of strings/maps.
function M.resolveLocalizedText(value, langCode, translateFn)
    if value == nil then return nil end
    if type(value) == "string" then
        if type(translateFn) == "function" then
            local ok, res = pcall(translateFn, value)
            if ok and type(res) == "string" then return res end
        end
        return value
    end
    if type(value) ~= "table" then return nil, "text must be a string or table" end
    if next(value) == nil then return value end
    if isArrayLike(value) then
        local out = {}
        for i = 1, #value do
            local r, err = M.resolveLocalizedText(value[i], langCode, translateFn)
            if r == nil then return nil, err end
            out[i] = r
        end
        return out
    end
    local picked = pickLocalizedFromMap(value, langCode)
    if picked == nil then return nil, "localized text table has no valid entries" end
    return M.resolveLocalizedText(picked, langCode, translateFn)
end

-- Resolves rank art paths (1..4), background, and fallback.
-- Auto-discovers card_1.png .. card_4.png in modDir or modDir/art/ when fileExistsFn is given.
function M.resolveCardArtPaths(def, modDir, fileExistsFn)
    local out = { rankArt = {}, background = nil, fallback = nil }
    if type(def) ~= "table" then return out end
    local art = def.art
    if type(art) == "table" and not isArrayLike(art) and (art.ranks or art.background or art.fallback) then
        out.background = art.background
        out.fallback = art.fallback
        art = art.ranks
    end
    if type(def.background) == "string" and def.background ~= "" then out.background = def.background end
    if type(def.fallback) == "string" and def.fallback ~= "" then out.fallback = def.fallback end

    local singleArt = type(art) == "string" and art or nil
    local singleIcon = type(def.icon) == "string" and def.icon or nil

    for r = 1, 4 do
        local p
        if type(def.ranks) == "table" then
            local re = def.ranks[r] or def.ranks[tostring(r)]
            if type(re) == "table" then p = re.art or re.icon end
        end
        if not p and type(art) == "table" then p = art[r] or art[tostring(r)] end
        if not p and type(def.icons) == "table" then p = def.icons[r] or def.icons[tostring(r)] end
        if not p and modDir and type(fileExistsFn) == "function" then
            local fname = "card_" .. r .. ".png"
            if fileExistsFn(modDir .. fname) then
                p = fname
            elseif fileExistsFn(modDir .. "art/" .. fname) then
                p = "art/" .. fname
            end
        end
        if not p then p = singleArt or singleIcon or out.fallback end
        out.rankArt[r] = p
    end

    local firstFound = out.rankArt[1] or out.rankArt[2] or out.rankArt[3] or out.rankArt[4] or out.fallback
    if firstFound then
        for r = 1, 4 do
            if not out.rankArt[r] then out.rankArt[r] = firstFound end
        end
    end
    return out
end

-- Normalises a Mod.addCard / Mod.game.tricks.add definition with 4-rank, art, localization, and script support.
function M.normalizeCard(def, opts)
    if type(def) ~= "table" then return nil, "card definition must be an object" end
    opts = opts or {}
    if def.onUse ~= nil and type(def.onUse) ~= "function" then return nil, "onUse must be a function" end
    if def.onRankChange ~= nil and type(def.onRankChange) ~= "function" then return nil, "onRankChange must be a function" end
    if def.params ~= nil and type(def.params) ~= "table" then return nil, "params must be an object" end

    local core = copy(def)
    core.onUse = nil
    core.onRankChange = nil
    core.ranks = nil
    core.art = nil
    core.icons = nil

    if def.name ~= nil then
        local resolvedName, nerr = M.resolveLocalizedText(def.name, opts.lang, opts.translate)
        if not resolvedName then return nil, nerr or "invalid name" end
        core.name = resolvedName
    end

    if def.description ~= nil then
        if type(def.description) == "table" and next(def.description) == nil then
            core.description = def.description
        else
            local resolvedDesc, derr = M.resolveLocalizedText(def.description, opts.lang, opts.translate)
            if resolvedDesc == nil then return nil, derr or "invalid description" end
            core.description = resolvedDesc
        end
    end

    if def.ranks ~= nil then
        if type(def.ranks) ~= "table" then return nil, "ranks must be a table (keys 1..4)" end
        local reqArr, descArr, rankParams = {}, {}, copy(def.rankParams)
        local hasReq, hasDesc = false, false
        for r = 1, 4 do
            local re = def.ranks[r] or def.ranks[tostring(r)]
            if re ~= nil then
                if type(re) ~= "table" then return nil, "ranks[" .. r .. "] must be an object" end
                if re.requiredAlcohol ~= nil then
                    reqArr[r] = re.requiredAlcohol
                    hasReq = true
                end
                if re.description ~= nil then
                    local rd, rerr = M.resolveLocalizedText(re.description, opts.lang, opts.translate)
                    if rd == nil then return nil, rerr or "invalid rank description" end
                    descArr[r] = rd
                    hasDesc = true
                end
                if re.params ~= nil then rankParams[r] = re.params end
            end
        end
        if hasReq then
            for r = 1, 4 do
                if reqArr[r] == nil then
                    reqArr[r] = defs.requiredAlcoholForRank(def.requiredAlcohol, r) or reqArr[r - 1] or 0
                end
            end
            core.requiredAlcohol = reqArr
        end
        if hasDesc then
            for r = 1, 4 do
                if descArr[r] == nil then
                    descArr[r] = defs.descriptionForRank(core.description, r) or descArr[r - 1] or ""
                end
            end
            core.description = descArr
        end
        if next(rankParams) ~= nil then core.rankParams = rankParams end
    end

    if def.onUse ~= nil then
        if core.template == nil then core.template = M.DEFAULT_SCRIPT_TEMPLATE end
        core.neutralize = def.neutralize ~= false
        if core.neutralize then core.params = mergeSafe(M.NEUTRAL_PARAMS, def.params) end
        if core.description == nil then core.description = "" end
    end

    local artInfo = M.resolveCardArtPaths(def, opts.modDir, opts.fileExists)
    if next(artInfo.rankArt) ~= nil then
        core.rankArt = artInfo.rankArt
        if not core.icon then core.icon = artInfo.rankArt[1] end
    end
    if artInfo.background then core.background = artInfo.background end
    if artInfo.fallback then core.fallback = artInfo.fallback end

    local t, err = defs.normalizeTrick(core)
    if not t then return nil, err end
    return t, {
        onUse = def.onUse,
        onRankChange = def.onRankChange,
        rankArt = artInfo.rankArt,
        background = artInfo.background,
        fallback = artInfo.fallback,
    }
end

function M.checkRankTransition(entry, alcohol, deps)
    if type(entry) ~= "table" then return false, 1, 1 end
    local prev = entry.lastRank or 1
    local nextRank = M.rankFromThresholds(entry.requiredAlcohol, alcohol or 0)
    if nextRank ~= prev then
        entry.lastRank = nextRank
        if deps and type(deps.onRankChange) == "function" then
            deps.onRankChange(entry, nextRank, prev)
        end
        return true, nextRank, prev
    end
    return false, nextRank, prev
end

---------------------------------------------------------------------------------------------------
-- pure: level table field discovery
---------------------------------------------------------------------------------------------------
-- Column order decoded offline: XP, XP(hard), AlcoholMax, InitialHand, HandLimit, LP, TrickCount,
-- SoulCapacity. Field names are unverified, so every column lists candidate names and the resolver
-- validates the value sequence (integer, range, non-decreasing). Exact/expected names come first.
M.LEVEL_FIELDS = {
    { key = "xp", names = { "XP", "Xp", "Experience", "TotalXP", "Exp", "TotalExperience",
        "LevelUpXP", "RequiredXP", "NeedXP", "NextXP" },
      min = 0, max = 2147483647, growth = true },
    { key = "xpHard", names = { "XPHard", "XpHard", "HardXP", "HardXp", "XP_Hard", "HardExperience", "XPHardValue",
        "LevelUpXPHard", "HardLevelUpXP", "NeedXPHard", "HardRequiredXP" },
      min = 0, max = 2147483647, growth = true },
    { key = "alcoholMax", names = { "AlcoholMax", "MaxAlcohol", "AlcoholMaxValue", "AlcoholLimit", "IntoxicationMax",
        "MaxIntoxication", "AlcoholMaxTotal", "DefaultAlcoholMax" },
      min = 1, max = 9999, growth = true },
    { key = "initialHand", names = { "InitialHand", "InitialHandCount", "InitialHandSize", "StartingHand", "StartHand",
        "HandInitial", "InitHand", "HandInitialCount", "HandStart" },
      min = 0, max = 99, growth = false },
    { key = "handLimit", names = { "HandLimit", "MaxHand", "HandLimitMax", "MaxHandSize", "HandMax",
        "MaxHandLimit", "HandSizeMax", "HandCapacity" },
      min = 1, max = 999, growth = true },
    { key = "lives", names = { "LP", "Lp", "Lives", "Life", "LifePoints", "LifePoint", "MaxLP", "LifeCount" },
      min = 0, max = 99, growth = false },
    { key = "trickCount", names = { "TrickCount", "InitialTrickCount", "SkillItemCount", "TrickNum", "TrickLimit",
        "CardCount", "MaxTrickCount", "TrickCapacity", "TrickCardCount" },
      min = 0, max = 99, growth = true },
    { key = "soulCapacity", names = { "SoulCapacity", "SoulCapacityMax", "SoulCapacityValue", "MaxSoul", "SoulLimit",
        "SoulMax", "SoulCapacityLimit", "MaxSoulCapacity" },
      min = 0, max = 999, growth = true },
}

function M.parseLevelKey(key)
    local s = tostring(key)
    local n = tonumber(s)
    if n then return n end
    local digits = s:match("(%d+)")
    if digits then return tonumber(digits) end
    return nil
end

function M.keyMatchesLevel(key, lv)
    if not isInt(lv) then return false end
    local s = tostring(key)
    if s == tostring(lv) then return true end
    local n = M.parseLevelKey(s)
    return n == lv
end

-- Exact match to the plain level string wins; otherwise the first key whose numeric part matches.
function M.findRow(rows, lv)
    if type(rows) ~= "table" then return nil end
    for _, r in ipairs(rows) do
        if tostring(r.key) == tostring(lv) then return r end
    end
    for _, r in ipairs(rows) do
        if M.keyMatchesLevel(r.key, lv) then return r end
    end
    return nil
end

local function sequenceValid(spec, name, samples)
    local pts = {}
    for _, s in ipairs(samples) do
        local v = s.values and s.values[name]
        if v ~= nil then
            if not isInt(v) or v < spec.min or v > spec.max then return false end
            pts[#pts + 1] = { level = s.level or (#pts + 1), value = v }
        end
    end
    if #pts < 1 then return false end
    table.sort(pts, function(a, b) return a.level < b.level end)
    for i = 2, #pts do
        if pts[i].value < pts[i - 1].value then return false end
    end
    if spec.growth and #pts >= 3 and pts[#pts].value <= pts[1].value then return false end
    return true
end

-- samples: { { level = 1, values = { XP = 0, AlcoholMax = 15, ... } }, ... } -> { xp = "XP", ... }.
-- The input rows may be in any order. Candidate names are tried in order; a name is used only once.
function M.resolveLevelColumns(samples)
    local out = {}
    if type(samples) ~= "table" then return out end
    for _, spec in ipairs(M.LEVEL_FIELDS) do
        for _, name in ipairs(spec.names) do
            local used = false
            for _, taken in pairs(out) do if taken == name then used = true end end
            if not used then
                local projected = {}
                for _, s in ipairs(samples) do
                    projected[#projected + 1] = { level = s.level, values = { [name] = s.values and s.values[name] } }
                end
                if sequenceValid(spec, name, projected) then
                    out[spec.key] = name
                    break
                end
            end
        end
    end
    return out
end

local LEVEL_PATCH = {
    xp = { min = 0, max = 2147483647 },
    alcoholMax = { min = 0, max = 9999 },
    initialHand = { min = 0, max = 99 },
    handLimit = { min = 1, max = 999 },
    lives = { min = 0, max = 99 },
}

function M.normalizeLevelPatch(patch)
    if type(patch) ~= "table" then return nil, "patch must be an object" end
    local out = {}
    for k, v in pairs(patch) do
        local spec = LEVEL_PATCH[k]
        if not spec then
            return nil, "unknown field '" .. tostring(k) .. "' (allowed: " .. table.concat(M.patchFields(), ", ") .. ")"
        end
        if not isNum(v) then return nil, k .. " must be a number" end
        v = math.floor(v + 0.5)
        if v < spec.min then v = spec.min elseif v > spec.max then v = spec.max end
        out[k] = v
    end
    if next(out) == nil then return nil, "patch has no known fields" end
    return out
end

function M.patchFields()
    local out = {}
    for k in pairs(LEVEL_PATCH) do out[#out + 1] = k end
    table.sort(out)
    return out
end

---------------------------------------------------------------------------------------------------
-- engine: drinkers and cards
---------------------------------------------------------------------------------------------------
local function findObject(class)
    if type(FindAllOf) == "function" then
        local ok, list = pcall(FindAllOf, class)
        if ok and type(list) == "table" then
            for _, o in ipairs(list) do
                if valid(o) then
                    local okN, n = pcall(function() return o:GetName() end)
                    if not (okN and type(n) == "string" and n:match("^Default__")) then return o end
                end
            end
        end
    end
    if type(FindFirstOf) ~= "function" then return nil end
    local ok, o = pcall(FindFirstOf, class)
    if ok and valid(o) then return o end
    return nil
end

local function findAll(class)
    if type(FindAllOf) ~= "function" then return {} end
    local ok, list = pcall(FindAllOf, class)
    if not ok or type(list) ~= "table" then return {} end
    local out = {}
    for _, o in ipairs(list) do if valid(o) then out[#out + 1] = o end end
    return out
end

local DRINKERS = { player = PATHS.playerClass, fam = PATHS.famClass, bartender = PATHS.famClass,
    femme = PATHS.famClass, opponent = PATHS.famClass }

local function normalizeWho(who)
    if type(who) ~= "string" then return nil end
    local key = who:lower()
    if key == "player" or key == "you" then return "player" end
    if key == "fam" or key == "bartender" or key == "femme" or key == "opponent" then return "fam" end
    return nil
end

local function drinkerObject(who)
    local cls = DRINKERS[normalizeWho(who) or ""]
    if not cls then return nil end
    return findObject(cls)
end

local function drinkerState(who)
    local d = drinkerObject(who)
    if not valid(d) then return nil end
    local ok, st = pcall(function()
        local s = d.DrinkerStatus
        if not valid(s) then return nil end
        return { alcohol = s.AlcoholCurrent, max = s.AlcoholMax, object = s }
    end)
    if ok then return st end
    return nil
end

local function findTrickObject(id)
    for _, t in ipairs(findAll(PATHS.trickClass)) do
        local ok, sid = pcall(function() return t.SkillItemID end)
        if ok and sid == id then return t end
    end
    return nil
end

local function rankOf(id, alcohol)
    local t = findTrickObject(id)
    if not valid(t) then return 1 end
    local thresholds = {}
    local ok = pcall(function()
        local arr = t.RankRequiredAlcohol
        if arr == nil then return end
        local n
        if type(arr.GetArrayNum) == "function" then n = arr:GetArrayNum() else n = #arr end
        for i = 1, math.min(n, 4) do thresholds[i] = arr[i] end
    end)
    if not ok then return 1 end
    return M.rankFromThresholds(thresholds, alcohol or 0)
end

local function addAlcoholTo(who, n)
    if not isNum(n) then return false, "amount must be a number" end
    local key = normalizeWho(who)
    if not key then return false, "who must be 'player' or 'fam'" end
    local d = drinkerObject(key)
    if not valid(d) then return false, "drinker not found" end
    local st
    local okStatus = pcall(function() st = d.DrinkerStatus end)
    if not okStatus or not valid(st) then return false, "DrinkerStatus not found" end
    -- UFunction first: the game may update the UI and derived state there.
    local funcs = { "AddAlcohol", "AddAlcoholCurrent", "ChangeAlcohol", "AddIntoxication" }
    for _, name in ipairs(funcs) do
        local ok = pcall(function() st[name](st, n) end)
        if ok then return true end
        ok = pcall(function() d[name](d, n) end)
        if ok then return true end
    end
    local ok = pcall(function()
        local cur = st.AlcoholCurrent
        local max = st.AlcoholMax
        if not isNum(cur) then error("AlcoholCurrent is not a number") end
        local v = cur + n
        if isNum(max) and v > max then v = max end
        if v < 0 then v = 0 end
        st.AlcoholCurrent = v
    end)
    if ok then return true end
    return false, "could not change AlcoholCurrent"
end

local GLASS_REVEAL_BOOLS = { "bIsRevealed", "bRevealed", "bIsKnown", "bKnown", "bIsOpened", "bOpened", "bOpen", "bIsVisible" }
local GLASS_REVEAL_FUNCS = { "Reveal", "SetRevealed", "Open", "SetOpened", "SetKnown" }
local GLASS_DRINK_PROPS = { "Drink", "DrinkData", "DrinkAsset", "CurrentDrink", "DrinkDataAsset" }
local GLASS_ALCOHOL_PROPS = { "Alcohol", "AlcoholValue", "ABV", "DefaultAlcohol" }

local function glassAt(i)
    if not isInt(i) or i < 1 then return nil, "glass index must be a positive integer" end
    local list = findAll(PATHS.glassClass)
    if #list == 0 then return nil, "no " .. PATHS.glassClass .. " actors" end
    local g = list[i]
    if not valid(g) then return nil, "no glass " .. tostring(i) end
    return g
end

local function revealGlass(i)
    local g, err = glassAt(i)
    if not g then return false, err end
    local done = false
    for _, name in ipairs(GLASS_REVEAL_BOOLS) do
        local ok = pcall(function() g[name] = true end)
        if ok then done = true end
    end
    for _, name in ipairs(GLASS_REVEAL_FUNCS) do
        local ok = pcall(function() g[name](g) end)
        if ok then done = true end
        pcall(function() g[name](g, true) end)
    end
    if done then return true end
    return false, "no known reveal field/function on " .. PATHS.glassClass
end

local function setGlassAlcohol(i, value)
    if not isNum(value) then return false, "alcohol must be a number" end
    local g, err = glassAt(i)
    if not g then return false, err end
    local done = false
    -- A glass may show a drink asset; prefer changing that asset's ABV.
    for _, prop in ipairs(GLASS_DRINK_PROPS) do
        pcall(function()
            local drink = g[prop]
            if valid(drink) then
                for _, abv in ipairs(GLASS_ALCOHOL_PROPS) do
                    local ok = pcall(function() drink[abv] = value end)
                    if ok then done = true end
                end
            end
        end)
    end
    for _, prop in ipairs(GLASS_ALCOHOL_PROPS) do
        local ok = pcall(function() g[prop] = value end)
        if ok then done = true end
    end
    if done then return true end
    return false, "no known alcohol field on " .. PATHS.glassClass
end

---------------------------------------------------------------------------------------------------
-- engine: level DataTable
---------------------------------------------------------------------------------------------------
local S = { script = {}, tokens = {}, cards = {}, rankHooked = false, levelCache = nil, levelMapping = nil }

local function objIdentity(o)
    local a = addr(o)
    return a ~= nil and tostring(a) or tostring(o)
end

local function findLevelTable()
    if S.levelCache and S.levelCache.obj and valid(S.levelCache.obj) then return S.levelCache.obj end
    local candidates = {}
    local function try(o)
        if not valid(o) then return nil end
        -- StaticFindObject on the bare asset path often returns the package; the
        -- DataTable instance is `<Package>.<Asset>` and has class DataTable.
        local classOk, className = pcall(function() return o:GetClass():GetName() end)
        if classOk and type(className) == "string" and not className:find("DataTable", 1, true) then
            return nil
        end
        if not candidates[objIdentity(o)] then
            candidates[objIdentity(o)] = true
            return o
        end
        return nil
    end
    local levelPaths = { PATHS.levelTable .. "." .. PATHS.levelTableShort, PATHS.levelTable }
    if type(StaticFindObject) == "function" then
        for _, path in ipairs(levelPaths) do
            local ok, o = pcall(StaticFindObject, path)
            if ok and o ~= nil then
                if try(o) then return o end
                -- Some bindings return a soft-path wrapper; accept the object behind it.
                local g = paramValue(o)
                if g ~= nil and try(g) then return g end
            end
        end
    end
    for _, dt in ipairs(findAll(PATHS.dataTableClass)) do
        local n = fullName(dt) or ""
        if n:find(PATHS.levelTableShort, 1, true) then return dt end
    end
    if type(LoadAsset) == "function" then
        for _, path in ipairs(levelPaths) do
            local ok, o = pcall(LoadAsset, path)
            if ok and o ~= nil then
                local g = paramValue(o)
                if g ~= nil and try(g) then return g end
                if try(o) then return o end
            end
        end
    end
    return nil, "level table " .. PATHS.levelTable .. " not found/loaded"
end

local function rowValue(v)
    if v == nil then return nil end
    local x = paramValue(v)
    if x == nil then return nil end
    if type(x) == "number" and x == 0 then return nil end
    return x
end

local function readRowMap(dt)
    -- `UDataTable::RowMap` is a direct TMap member, not a reflected
    -- `FMapProperty`, so the generic property reader usually returns nil for
    -- `dt.RowMap`.  The native bridge reads the live map and RowStruct fields on
    -- the game thread and hands Lua a detached row snapshot.
    local nativeRows = rawget(_G, "GetDataTableRows")
    if type(nativeRows) == "function" and valid(dt) then
        local ok, snap, nerr = pcall(nativeRows, dt)
        if ok and type(snap) == "table" then
            local rows = {}
            for key, fields in pairs(snap) do
                if type(fields) == "table" then
                    rows[#rows + 1] = {
                        key = tostring(key),
                        level = M.parseLevelKey(key),
                        row = fields,
                        detached = true,
                    }
                end
            end
            table.sort(rows, function(a, b)
                if a.level and b.level and a.level ~= b.level then return a.level < b.level end
                return tostring(a.key) < tostring(b.key)
            end)
            return rows
        elseif not ok or nerr ~= nil then
            -- Fall through to the generic path: a fake/mock DataTable in unit
            -- tests exposes a plain Lua `RowMap` and has no native rows.
            local fallback = tostring(nerr or "native row snapshot unavailable")
            local map
            local mapOk = pcall(function() map = dt.RowMap end)
            if not mapOk or map == nil then
                return nil, "DataTable.RowMap is not readable (" .. fallback .. ")"
            end
        end
    end
    local map
    local ok, err = pcall(function() map = dt.RowMap end)
    if not ok or map == nil then
        return nil, "DataTable.RowMap is not readable (" .. tostring(ok and "nil" or err) .. ")"
    end
    local rows = {}
    local fok, ferr = pcall(function()
        map:ForEach(function(k, v)
            local row = rowValue(v)
            if row ~= nil then
                local key = keyString(k)
                rows[#rows + 1] = { key = key, level = M.parseLevelKey(key), row = row, raw = type(row) == "number" }
            end
        end)
    end)
    if not fok then return nil, "RowMap:ForEach failed: " .. tostring(ferr) end
    return rows
end

local function rowNames(dt)
    local names = {}
    local ok = pcall(function()
        local arr = dt:GetRowNames()
        arr = paramValue(arr) or arr
        if arr and arr.GetArrayNum then
            for i = 1, arr:GetArrayNum() do names[i] = keyString(arr[i]) end
        end
    end)
    if not ok then return nil end
    return names
end

local function levelRows()
    local dt, err = findLevelTable()
    if not dt then return nil, nil, err end
    if S.levelCache and S.levelCache.obj and valid(S.levelCache.obj) and objIdentity(S.levelCache.obj) == objIdentity(dt) then
        return dt, S.levelCache.rows, S.levelCache.err
    end
    local rows, rerr = readRowMap(dt)
    if rows then
        table.sort(rows, function(a, b)
            if a.level and b.level and a.level ~= b.level then return a.level < b.level end
            return tostring(a.key) < tostring(b.key)
        end)
        S.levelCache = { obj = dt, rows = rows }
        S.levelMapping = nil
        return dt, rows, nil
    end
    -- Keep the table so count()/probe() can still report row names when the value type is unsupported.
    S.levelCache = { obj = dt, rows = nil, err = rerr }
    return dt, nil, rerr
end

local levelPatchSlots = setmetatable({}, { __mode = "k" })

local function fieldValue(row, name)
    if row == nil or type(row) == "number" then return nil end
    local ok, v = pcall(function() return row[name] end)
    if ok and isNum(v) then return v end
    return nil
end

local function buildSamples(rows)
    local samples = {}
    for _, r in ipairs(rows) do
        local values = {}
        if type(r.row) ~= "number" then
            for _, spec in ipairs(M.LEVEL_FIELDS) do
                for _, name in ipairs(spec.names) do
                    if values[name] == nil then
                        local v = fieldValue(r.row, name)
                        if v ~= nil then values[name] = v end
                    end
                end
            end
        end
        samples[#samples + 1] = { level = r.level, key = r.key, values = values }
    end
    return samples
end

local function levelMapping(dt, rows)
    if S.levelMapping and S.levelCache and S.levelCache.obj and objIdentity(S.levelCache.obj) == objIdentity(dt) then
        return S.levelMapping
    end
    S.levelMapping = M.resolveLevelColumns(buildSamples(rows)) or {}
    return S.levelMapping
end

---------------------------------------------------------------------------------------------------
-- engine: token tuning
---------------------------------------------------------------------------------------------------
local TOKEN_TURN_PROPS = { "Turns", "Turn", "TurnCount", "Duration", "DurationTurns", "LifeTurns", "EffectTurns", "RemainingTurns" }
local TOKEN_EFFECT_PROPS = { "Turns", "Turn", "TurnCount", "Duration", "DurationTurns", "LifeTurns", "EffectTurns" }

local function eachRankEffect(obj, fn)
    if not valid(obj) then return end
    pcall(function()
        obj.SkillDataMap:ForEach(function(_, v)
            local sd = v:get()
            sd.RankDataMap:ForEach(function(_, rv)
                local rd = rv:get()
                local arr = rd.SkillEffects
                if arr then for i = 1, arr:GetArrayNum() do fn(arr[i]) end end
            end)
        end)
    end)
end

local function tuneToken(entry)
    local obj = findTrickObject(entry.id)
    if not valid(obj) then return false, "token " .. tostring(entry.id) .. " not realised yet" end
    local turnsSet = false
    for _, name in ipairs(TOKEN_TURN_PROPS) do
        local ok = pcall(function() obj[name] = entry.turns end)
        if ok then turnsSet = true end
    end
    eachRankEffect(obj, function(e)
        if not valid(e) then return end
        for _, name in ipairs(TOKEN_EFFECT_PROPS) do
            local ok = pcall(function() e[name] = entry.turns end)
            if ok then turnsSet = true end
        end
    end)
    entry.tuned = true
    entry.turnsSet = turnsSet
    return true
end

local function tuneTokens(owner)
    for id, entry in pairs(S.tokens) do
        if entry.owner == owner then
            local ok = pcall(tuneToken, entry)
            if not ok then warnOnce(owner, "token-tune", "token %d: tuning failed", id) end
        end
    end
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
-- m: registry mod record; api: modenv api table; Mod: the mod's Mod table (needs Mod.game).
function M.forMod(m, api, Mod)
    local owner = m.id
    local dir = m.dir
    local g = Mod and Mod.game
    if type(g) ~= "table" or type(g.tricks) ~= "table" then
        log.modWarn(owner, "[cards-ext] Mod.game unavailable; script cards and levels disabled")
        return { tricks = {}, levels = {} }
    end

    local baseAdd = g.tricks.add
    local baseGive = g.tricks.give
    local hooked = false

    local function fail(fmt, ...)
        local msg = string.format(fmt, ...)
        log.mod(owner, "[cards-ext] %s", msg)
        return false, msg
    end

    local function ensureHook()
        if hooked then return true end
        if type(g.on) ~= "function" then
            warnOnce(owner, "no-on", "[cards-ext] Mod.game.on unavailable; onUse callbacks cannot run")
            return false
        end
        local ok, err = pcall(g.on, "trickUsed", function(info)
            if type(info) ~= "table" then return end
            local entry = S.script[info.id]
            if not entry or entry.owner ~= owner then return end
            local ctx = M.buildContext(entry, info, {
                give = baseGive,
                findTrick = findTrickObject,
                rank = rankOf,
            })
            local okCall, errCall = pcall(entry.onUse, ctx)
            if not okCall then
                log.modError(owner, "[cards-ext] card %s onUse failed: %s", tostring(info.id), tostring(errCall))
            end
        end)
        if not ok then
            warnOnce(owner, "hook-fail", "[cards-ext] cannot subscribe to trickUsed: %s", tostring(err))
            return false
        end
        hooked = true
        return true
    end

    local ext = { tricks = {}, levels = {} }
    local rankSyncSubscribed = false

    local function resolveCardTexture(path, fallback)
        if type(Mod.assets) ~= "table" or type(Mod.assets.texture) ~= "function" then return nil end
        local function loadOne(p)
            if type(p) ~= "string" or p == "" then return nil end
            local tex = Mod.assets.texture(p)
            return valid(tex) and tex or nil
        end
        return loadOne(path) or loadOne(fallback)
    end

    local function syncCardRanks()
        local p = drinkerState("player")
        local alcohol = p and p.alcohol or 0
        for _, entry in pairs(S.cards) do
            if entry.owner == owner then
                M.checkRankTransition(entry, alcohol, {
                    onRankChange = function(e, newRank, prevRank)
                        local obj = findTrickObject(e.id)
                        if valid(obj) and type(e.rankArt) == "table" then
                            local tex = resolveCardTexture(e.rankArt[newRank], e.fallback)
                            if valid(tex) then pcall(function() obj.Icon = tex end) end
                        end
                        if type(e.onRankChange) == "function" then
                            local ctx = M.buildContext(e, { id = e.id, name = e.name }, {
                                give = baseGive,
                                findTrick = findTrickObject,
                                rank = function() return newRank end,
                                previousRank = prevRank,
                            })
                            local okCall, errCall = pcall(e.onRankChange, ctx)
                            if not okCall then
                                log.modError(owner, "[cards-ext] card %s onRankChange failed: %s", tostring(e.id), tostring(errCall))
                            end
                        end
                    end,
                })
            end
        end
    end

    local function ensureRankHooks()
        if not rankSyncSubscribed then
            rankSyncSubscribed = true
            if type(g.on) == "function" then
                for _, ev in ipairs({ "gameStart", "roundStart", "turnStart", "drinkConsumed", "trickUsed" }) do
                    pcall(g.on, ev, function() pcall(syncCardRanks) end)
                end
            end
        end
        if not S.rankHooked and type(RegisterHook) == "function" then
            S.rankHooked = true
            for _, fn in ipairs({ "SetCurrentAlcohol", "AddCurrentAlcohol", "AddAlcohol", "Drink" }) do
                pcall(RegisterHook, "/Script/Bacchus.BCS_DrinkerStatusComponent:" .. fn, function() end, function()
                    for _, e in pairs(S.cards) do
                        if type(e._syncFn) == "function" then pcall(e._syncFn) end
                    end
                end)
            end
        end
    end

    function ext.addCard(def)
        if m and m.enabled == false then return false, "mod is disabled" end
        if type(def) ~= "table" then return fail("addCard: card definition must be an object") end
        local card, meta = M.normalizeCard(def, {
            modDir = dir,
            lang = type(Mod.lang) == "table" and type(Mod.lang.current) == "function" and Mod.lang.current() or nil,
            translate = type(Mod.lang) == "table" and type(Mod.lang.t) == "function" and Mod.lang.t or nil,
            fileExists = function(p) return fs.exists(p) end,
        })
        if not card then return fail("addCard: %s", tostring(meta)) end
        if type(baseAdd) ~= "function" then return fail("addCard: base implementation unavailable") end
        local ok, err = baseAdd(card)
        if not ok then return false, err end

        if meta.onUse then
            local sentry = { id = card.id, onUse = meta.onUse, owner = owner, dir = dir }
            S.script[card.id] = sentry
            ownership.defer(m, "script card " .. card.id, function()
                if S.script[card.id] == sentry then S.script[card.id] = nil end
            end)
            ensureHook()
        end

        local reqThresholds = type(card.requiredAlcohol) == "table" and card.requiredAlcohol or { card.requiredAlcohol or 0 }
        local p = drinkerState("player")
        local initialRank = M.rankFromThresholds(reqThresholds, p and p.alcohol or 0)
        local centry = {
            id = card.id,
            name = card.name,
            owner = owner,
            dir = dir,
            requiredAlcohol = reqThresholds,
            rankArt = meta.rankArt,
            background = meta.background,
            fallback = meta.fallback,
            onRankChange = meta.onRankChange,
            lastRank = initialRank,
            _syncFn = syncCardRanks,
        }
        S.cards[card.id] = centry
        ownership.defer(m, "card " .. card.id, function()
            if S.cards[card.id] == centry then S.cards[card.id] = nil end
        end)
        if meta.onRankChange or (meta.rankArt and next(meta.rankArt) ~= nil) then
            ensureRankHooks()
        end
        return true
    end

    ext.tricks.add = ext.addCard

    -- Clones Demon's Liver (101) / Bad Buzz (201). `perGlass` is written to the effect's Value;
    -- `turns` is applied best effort (the template already expires after two turns).
    function ext.tricks.addToken(def)
        local card, meta = M.normalizeToken(def)
        if not card then return fail("tricks.addToken: %s", tostring(meta)) end
        if type(baseAdd) ~= "function" then return fail("tricks.addToken: base implementation unavailable") end
        local ok, err = baseAdd(card)
        if not ok then return false, err end
        local entry = { id = card.id, name = card.name, owner = owner, dir = dir,
            turns = meta.turns, perGlass = meta.perGlass, template = meta.template, tuned = false }
        S.tokens[card.id] = entry
        ownership.defer(m, "token card " .. card.id, function()
            if S.tokens[card.id] == entry then S.tokens[card.id] = nil end
        end)
        local function later()
            gameThread(function()
                if S.tokens[card.id] == entry then pcall(tuneToken, entry) end
            end)
        end
        if type(Mod.timer) == "table" and type(Mod.timer.nextFrame) == "function" then
            pcall(Mod.timer.nextFrame, later)
        else
            later()
        end
        if type(g.on) == "function" then
            pcall(g.on, "gameStart", function() pcall(tuneTokens, owner) end)
        end
        return true
    end

    function ext.tricks.tokens()
        local out = {}
        for _, e in pairs(S.tokens) do
            if e.owner == owner then
                out[#out + 1] = { id = e.id, name = e.name, template = e.template, perGlass = e.perGlass,
                    turns = e.turns, tuned = e.tuned, turnsSet = e.turnsSet }
            end
        end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end

    ---------------- levels
    function ext.levels.count()
        local dt, rows, err = levelRows()
        if not dt then return 0, err end
        if rows then return #rows end
        local names = rowNames(dt)
        if names then return #names end
        return 0, err
    end

    function ext.levels.get(lv)
        if not isInt(lv) or lv < 1 then return nil, "level must be a positive integer" end
        local dt, rows, err = levelRows()
        if not dt then return nil, err end
        if not rows then return nil, err end
        local found = M.findRow(rows, lv)
        if not found then return nil, "level " .. tostring(lv) .. " not found" end
        if type(found.row) == "number" then
            return nil, "row value is a raw pointer; the runtime cannot read DataTable row structs yet (see F1)"
        end
        local mapping = levelMapping(dt, rows)
        local out, missing = { level = lv, key = found.key, names = copy(mapping) }, {}
        for _, spec in ipairs(M.LEVEL_FIELDS) do
            local name = mapping[spec.key]
            if name then
                local v = fieldValue(found.row, name)
                out[spec.key] = v
                if spec.key == "lives" then out.lp = v end
                if v == nil then missing[#missing + 1] = spec.key end
            else
                missing[#missing + 1] = spec.key
            end
        end
        out.missing = missing
        if out.alcoholMax == nil and out.handLimit == nil and out.lives == nil and out.xp == nil then
            return nil, "row fields not resolved; run Mod.game.levels.probe() and report the field names"
        end
        return out
    end

    function ext.levels.modify(lv, patch)
        if m.enabled == false then return false, "mod is disabled" end
        local clean, perr = M.normalizeLevelPatch(patch)
        if not clean then return fail("levels.modify: %s", tostring(perr)) end
        if not isInt(lv) or lv < 1 then return fail("levels.modify: level must be a positive integer") end
        local dt, rows, err = levelRows()
        if not dt then return fail("levels.modify: %s", tostring(err)) end
        if not rows then return fail("levels.modify: %s", tostring(err)) end
        local found = M.findRow(rows, lv)
        if not found then return fail("levels.modify: level %d not found", lv) end
        if type(found.row) == "number" then
            return fail("levels.modify: row value is a raw pointer; runtime support is missing (see F1)")
        end
        if found.detached then
            return fail("levels.modify: live DataTable rows are read-only snapshots; write the reflected row fields through a future native API")
        end
        local mapping = levelMapping(dt, rows)
        local failed, undo = {}, {}
        local slots = levelPatchSlots[found.row] or {}
        levelPatchSlots[found.row] = slots
        ownership.defer(m, "level " .. lv .. " table patch", function() return ownership.drain(undo) end)
        for _, key in ipairs(M.patchFields()) do
            local value = clean[key]
            if value == nil then goto continue end
            local name = mapping[key]
            if not name then
                failed[#failed + 1] = key .. " (field name not resolved)"
            else
                local ok = ownership.run(function()
                    return ownership.patch(undo, slots, name, function() return found.row[name] end, function(v)
                        if not valid(dt) then return true end
                        found.row[name] = v
                        if fieldValue(found.row, name) ~= v then return false, name .. " read-back differs" end
                    end, value)
                end)
                if not ok then
                    failed[#failed + 1] = key .. " (write failed)"
                elseif fieldValue(found.row, name) ~= value then
                    failed[#failed + 1] = key .. " (read-back differs)"
                end
            end
            ::continue::
        end
        if #failed > 0 then
            warnOnce(owner, "level-write", "[cards-ext] levels.modify(%d): %s", lv, table.concat(failed, ", "))
            return false, table.concat(failed, ", ")
        end
        return true
    end

    function ext.levels.probe()
        local out = { path = PATHS.levelTable, found = false, mapping = {}, unresolved = {} }
        local dt, err = findLevelTable()
        if not dt then out.error = err; return out end
        out.found = true
        out.name = fullName(dt)
        local rows, rerr = readRowMap(dt)
        if not rows then
            out.error = rerr
            local names = rowNames(dt)
            if names then out.rowNames = names; out.rows = #names end
            return out
        end
        table.sort(rows, function(a, b)
            if a.level and b.level and a.level ~= b.level then return a.level < b.level end
            return tostring(a.key) < tostring(b.key)
        end)
        out.rows = #rows
        out.rawValuePointers = 0
        out.keys = {}
        for i, r in ipairs(rows) do
            if i <= 25 then out.keys[i] = r.key end
            if type(r.row) == "number" then out.rawValuePointers = out.rawValuePointers + 1 end
        end
        local mapping = levelMapping(dt, rows)
        out.mapping = mapping
        for _, spec in ipairs(M.LEVEL_FIELDS) do
            if not mapping[spec.key] then out.unresolved[#out.unresolved + 1] = spec.key end
        end
        if rows[1] and type(rows[1].row) ~= "number" then
            out.firstRow = { key = rows[1].key }
            for _, spec in ipairs(M.LEVEL_FIELDS) do
                for _, name in ipairs(spec.names) do
                    local v = fieldValue(rows[1].row, name)
                    if v ~= nil then out.firstRow[name] = v end
                end
            end
            out.firstRowValues = {}
            for _, spec in ipairs(M.LEVEL_FIELDS) do
                local name = mapping[spec.key]
                if name then out.firstRowValues[spec.key] = fieldValue(rows[1].row, name) end
            end
        end
        return out
    end

    return ext
end

---------------------------------------------------------------------------------------------------
-- ctx construction (shared; kept outside forMod so tests can call it directly)
---------------------------------------------------------------------------------------------------
-- deps: { give = fn(id), findTrick = fn(id), rank = fn(id, alcohol) }
function M.buildContext(entry, info, deps)
    deps = deps or {}
    local ctx = {
        id = info and info.id or entry.id,
        trickId = info and info.id or entry.id,
        name = info and info.name or nil,
        info = info or {},
    }
    ctx.player = drinkerState("player")
    ctx.fam = drinkerState("fam")
    local alcohol = ctx.player and ctx.player.alcohol or 0
    if type(deps.rank) == "function" then
        local ok, r = pcall(deps.rank, ctx.trickId, alcohol)
        ctx.rank = ok and r or 1
    else
        ctx.rank = 1
    end
    if deps.previousRank ~= nil then ctx.previousRank = deps.previousRank end
    function ctx.revealGlass(i) return revealGlass(i) end
    function ctx.setGlassAlcohol(i, v) return setGlassAlcohol(i, v) end
    function ctx.addAlcohol(who, n) return addAlcoholTo(who, n) end
    function ctx.giveCard(id)
        if type(deps.give) == "function" then return deps.give(id) end
        return false, "tricks.give unavailable"
    end
    return ctx
end

return M
