local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_drinks_ext: extended `Mod.game.drinks` fields (dynamic ABV, pool, card weights, localized
-- name/description, reaction keys) and the editable `lineup` event.
--
-- This module is deliberately separate from api/game.lua so the fragile, unverified engine details stay in
-- one place. `forMod` returns `{ drinks = { ... }, rules = { ... } }`; the loader merges those tables over
-- `Mod.game.drinks` / `Mod.game.rules` (see docs/api/game_drinks_ext.md and the report for exact lines).
--
-- Everything is pcall-protected and fails soft: unknown engine properties only produce one warning and a
-- `nil, err` return. Pure helpers at the top are unit tested without engine globals.
local log = require("core.log")

local M = {}

-----------------------------------------------------------------------------------------------
-- constants / engine paths
-----------------------------------------------------------------------------------------------
-- untested: `SetupDrinkDeck` is a known function of the battle subsystem, but its parameters, the
-- property that holds the three selected drinks and the exact point where the deck is shuffled are not
-- confirmed. The module emits `lineup` and writes edits back only when a 3-element array is found in one
-- of `lineupProps`; `drinks.probe()` lists what exists at runtime.
local PATHS = {
    gameStart = "/Script/Bacchus.BCS_MainGameSubsystem:Start",
    setupDrinkDeck = "/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck",
    -- Blueprint function behind the bar's reroll button (tested: fires once per reroll). The class is not
    -- loaded until a run starts, so the hook is installed with retries.
    reroll = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_PlayDrinkToBoard.GA_MainGameState_PlayDrinkToBoard_C:Reroll",
    selectedGlassBothActivate = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectedGlassBoth.GA_MainGameState_SelectedGlassBoth_C:K2_ActivateAbility",
    cheerActivate = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C:K2_ActivateAbilityFromEvent",
    cheerEnd = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C:K2_OnEndAbility",
    applyDrinkPlayer = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C:Apply Drink Player",
    applyDrinkBartender = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_Cheer.GA_MainGameState_Cheer_C:Apply Drink Bartender",
    glassClass = "BP_Glass_C",
    drinkClass = "BCS_DrinkDataAsset",
    stationClass = "BCS_MainGameSubsystem",
    progressClass = "BCS_PlayerProgressSubsystem",
    ruleAssetClass = "BCS_MainGameRuleDataAsset",
    playerDrinker = "BCS_Drinker_Player",
    famDrinker = "BCS_Drinker_Bartender",
    -- untested property names, tried in order
    lineupProps = {
        "DrinkLineup", "CurrentDrinkLineup", "DrinkDeck", "CurrentDrinkDeck",
        "BoardDrinks", "CurrentBoardDrinks", "DeckDrinks", "SelectedDrinks",
    },
    -- where the per-drink card weight map lives (array of BCS_WeightedAdditionalSkill or TMap)
    cardProps = {
        "AdditionalSkills",
        "CardWeights", "DrinkCardWeights", "SkillItemWeights", "SkillItemWeightMap", "CardWeightMap",
    },
    -- untested: where the active Femme rules are stored (used for ctx.rules ids)
    ruleProps = {
        "CurrentFamRules", "FamRules", "ActiveFamRules", "CurrentFamRule",
    },
    -- untested: friendly name -> candidate fields (rule asset and/or live battle subsystem)
    freeChangeFields = {
        "FreeDrinkChangeCount", "FreeChangeCount", "FreeDrinkChange", "FreeRerollCount",
    },
    changeCostFields = {
        "DrinkRerollCost", "DrinkChangeCost", "ChangeCost", "RerollCost",
    },
}
M.PATHS = PATHS

-- The game ships these weights for card ids 1 (Check), 2 (Double-Fist), 3 (Cool Off).
M.DEFAULT_CARDS = { [1] = 70, [2] = 20, [3] = 10 }
M.POOLS = { start = true, special = true, rule = true, card = true }

-- Friendly names for the live fields we could not verify offline. `rules.set`/`get` accept these names;
-- they fail soft with a probe hint until a field from the candidate list exists.
local RULE_FIELDS = {
    freeChanges = PATHS.freeChangeFields,
    changeCost = PATHS.changeCostFields,
}

local S = {
    extras = {},       -- drink id -> extra definition (module-wide, all mods)
    lastLineup = {},   -- last ids seen in the lineup
    lastContext = nil, -- last ctx passed to an alcohol function
    lastAlcohol = {},  -- drink id -> last computed ABV
    ruleValues = {},   -- friendly rule name -> value set through the ext helpers
    warned = {},       -- warn-once keys
    gameBus = nil,
    hook = { state = "idle", attempts = 0, scheduled = false, lastError = nil },
    lineupThisCall = false,
    modifiers = {},
    nextModifierId = 1,
    cheerHooked = false,
    cheerScheduled = false,
    cheerEventHookIds = {},
    cheerClassAddrs = {},
    gameStartHooked = false,
    rerollHookIds = {},
    inApplyDrink = { player = false, fam = false },
    turnDrinkApplied = { player = false, fam = false },
    pendingDrinkRestore = { player = nil, fam = nil },
    lifecycleHooked = false,
    hideAbvTokens = {},
    nextHideAbvId = 1,
    savedAbvVis = {},
    hideAbvHooked = false,
}

-----------------------------------------------------------------------------------------------
-- small helpers
-----------------------------------------------------------------------------------------------
local function isInt(v) return type(v) == "number" and v == math.floor(v) end
local function copy(t) local o = {} for k, v in pairs(t or {}) do o[k] = v end return o end
local function copyList(t) local o = {} for i, v in ipairs(t or {}) do o[i] = v end return o end
local function method(o, name)
    if o == nil then return nil end
    local ok, v = pcall(function() return o[name] end)
    if ok and type(v) == "function" then return v end
    return nil
end
-- UObjects are userdata; tests feed plain tables marked with `__valid`.
local function valid(o)
    if o == nil then return false end
    if type(o) == "userdata" then
        local ok, v = pcall(function() return o:IsValid() end)
        return ok and v == true
    end
    if type(o) == "table" then return o.__valid ~= false end
    return false
end
local function fullName(o)
    if not valid(o) then return nil end
    local ok, n = pcall(function() return o:GetFullName() end)
    return ok and n or nil
end
local function warnOnce(key, fmt, ...)
    if S.warned[key] then return end
    S.warned[key] = true
    log.warn("[drinks] " .. fmt, ...)
end

-----------------------------------------------------------------------------------------------
-- localized text (pure)
-----------------------------------------------------------------------------------------------
local function languageCandidates(lang)
    local out, seen = {}, {}
    local function add(c)
        if type(c) == "string" and c ~= "" and not seen[c] then seen[c] = true; out[#out + 1] = c end
    end
    if type(lang) == "string" then
        local norm = lang:gsub("_", "-"):lower()
        add(norm)
        add(norm:match("^(%a+%-[%a]+)"))
        add(norm:match("^(%a+)"))
    end
    add("en")
    return out
end
M.languageCandidates = languageCandidates

-- Picks the best string from `{ en = "...", ja = "..." }`. `textApi` is an optional future `Mod.text`
-- helper with a `pick(tbl, lang)` function; otherwise the lookup is local and uses `Mod.lang.current()`.
function M.pickLocalized(tbl, lang, textApi)
    if type(tbl) ~= "table" then return nil end
    if textApi and type(textApi.pick) == "function" then
        local ok, v = pcall(textApi.pick, tbl, lang)
        if ok and type(v) == "string" and v ~= "" then return v end
    end
    local map = {}
    for k, v in pairs(tbl) do
        if type(k) == "string" and type(v) == "string" and v ~= "" then
            map[k:gsub("_", "-"):lower()] = v
        end
    end
    for _, c in ipairs(languageCandidates(lang)) do
        if map[c] then return map[c] end
    end
    local keys = {}
    for k in pairs(map) do keys[#keys + 1] = k end
    table.sort(keys)
    return keys[1] and map[keys[1]] or nil
end

function M.currentLanguage(Mod)
    local textApi = Mod and Mod.text
    if type(textApi) == "table" then
        if type(textApi.current) == "function" then
            local ok, v = pcall(textApi.current)
            if ok and type(v) == "string" and v ~= "" then return v end
        elseif type(textApi.lang) == "string" and textApi.lang ~= "" then
            return textApi.lang
        end
    elseif type(textApi) == "function" then
        local ok, v = pcall(textApi)
        if ok and type(v) == "string" and v ~= "" then return v end
    end
    local lang = Mod and Mod.lang
    if type(lang) == "table" and type(lang.current) == "function" then
        local ok, v = pcall(lang.current)
        if ok and type(v) == "string" and v ~= "" then return v end
    end
    return "en"
end

-----------------------------------------------------------------------------------------------
-- definition validation (pure)
-----------------------------------------------------------------------------------------------
-- start: normal pool; special: House Special; rule: only granted by a rule; card: only granted by a card.
function M.poolFlags(pool)
    if pool == nil then return nil end
    if not M.POOLS[pool] then
        return nil, "pool must be \"start\", \"special\", \"rule\" or \"card\""
    end
    return {
        special = pool == "special",
        onlyByTransform = pool == "rule" or pool == "card",
    }
end

function M.resolveCards(cards)
    local out = copy(M.DEFAULT_CARDS)
    for k, v in pairs(cards or {}) do out[k] = v end
    return out
end

local function normalizeCards(cards)
    if cards == nil then return nil, nil end
    if type(cards) ~= "table" then return nil, "cards must be an object { [skillId] = weight }" end
    local out = {}
    for k, w in pairs(cards) do
        local id = tonumber(k)
        if not (id and isInt(id) and id > 0) then
            return nil, "cards keys must be positive integer skill ids"
        end
        if not (isInt(w) and w >= 0 and w <= 1000) then
            return nil, "cards[" .. tostring(k) .. "] must be an integer 0..1000"
        end
        out[id] = w
    end
    if next(out) == nil then return nil, "cards must not be empty" end
    return out
end

local function normalizeReaction(reaction)
    if reaction == nil then return nil, nil end
    if type(reaction) == "string" then reaction = { reaction } end
    if type(reaction) ~= "table" then return nil, "reaction must be a string or a list of strings" end
    for k in pairs(reaction) do
        if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
            return nil, "reaction must be a list (array) of strings"
        end
    end
    local out, seen = {}, {}
    for i = 1, #reaction do
        local s = reaction[i]
        if type(s) ~= "string" or s == "" or #s > 260 then
            return nil, "reaction entries must be non-empty strings (max 260)"
        end
        if seen[s] then return nil, "reaction contains the duplicate key '" .. s .. "'" end
        seen[s] = true
        out[#out + 1] = s
    end
    if #out == 0 then return nil, "reaction must not be empty" end
    if #out > 32 then return nil, "reaction has more than 32 entries" end
    return out
end

local function normalizeText(v, what, max, lang, textApi, required)
    if v == nil then
        if required then return nil, nil, what .. " is required" end
        return nil, nil, nil
    end
    if type(v) == "string" then
        if v == "" then return nil, nil, what .. " must not be empty" end
        if #v > max then return nil, nil, what .. " is too long (max " .. max .. ")" end
        return v, nil, nil
    end
    if type(v) ~= "table" then
        return nil, nil, what .. " must be a string or a language table { en=, ja=, ... }"
    end
    local picked = M.pickLocalized(v, lang, textApi)
    if not picked then return nil, nil, what .. " language table has no non-empty string" end
    if #picked > max then return nil, nil, what .. " is too long (max " .. max .. ")" end
    local tbl = {}
    for k, s in pairs(v) do
        if type(k) == "string" and type(s) == "string" and s ~= "" then tbl[k] = s end
    end
    return picked, tbl, nil
end

-- Splits a drink definition/patch into the fields api.game.lua understands and our extra fields.
-- Returns core, extra, err. `opts.patch` makes name optional.
function M.splitDrink(def, opts)
    opts = opts or {}
    if type(def) ~= "table" then return nil, nil, "drink definition must be an object" end
    local core, extra = {}, {}
    for k, v in pairs(def) do core[k] = v end

    if def.alcohol ~= nil and def.abv ~= nil then
        return nil, nil, "specify either alcohol or abv, not both"
    end
    local abvValue = def.alcohol ~= nil and def.alcohol or def.abv
    if type(abvValue) == "function" then
        extra.dynamicAlcohol = abvValue
        core.alcohol = nil
    elseif abvValue ~= nil and not isInt(abvValue) then
        return nil, nil, "alcohol must be an integer or a function(ctx)"
    elseif abvValue ~= nil then
        core.alcohol = abvValue
        if opts.patch then extra.staticAlcohol = true end -- a numeric patch drops an earlier dynamic function
    end
    core.abv = nil

    if def.tp ~= nil then
        if not isInt(def.tp) then return nil, nil, "tp must be an integer 1..3" end
        if def.tp < 1 or def.tp > 3 then
            -- keep the historical 0..99 range accepted by api.game_defs, but the game expects 1..3
            warnOnce("tp", "drink tp=%d is outside the game's 1..3 challenge-bonus range", def.tp)
        end
    end

    if def.unlockedBySoul ~= nil then
        if opts.patch then return nil, nil, "unlockedBySoul is only supported by drinks.add" end
        if not (isInt(def.unlockedBySoul) and def.unlockedBySoul > 0 and def.unlockedBySoul < math.huge) then
            return nil, nil, "unlockedBySoul must be a positive integer soul id"
        end
        if def.unlock ~= nil and def.unlock ~= false then
            return nil, nil, "unlockedBySoul requires unlock to be omitted or false"
        end
        extra.unlockedBySoul = def.unlockedBySoul
        core.unlockedBySoul = nil
        core.unlock = false
    end

    if def.pool ~= nil then
        local flags, perr = M.poolFlags(def.pool)
        if not flags then return nil, nil, perr end
        extra.pool = def.pool
        core.pool = nil
        if def.special == nil then core.special = flags.special end
        if def.onlyByTransform == nil then core.onlyByTransform = flags.onlyByTransform end
    end

    if def.cards ~= nil and def.weights ~= nil then
        return nil, nil, "specify either cards or weights, not both"
    end
    local cardWeights = def.cards ~= nil and def.cards or def.weights
    if cardWeights ~= nil then
        local cards, cerr = normalizeCards(cardWeights)
        if not cards then return nil, nil, cerr end
        extra.cards = cards
        core.cards = nil
    end
    core.weights = nil

    if def.reaction ~= nil then
        local reaction, rerr = normalizeReaction(def.reaction)
        if not reaction then return nil, nil, rerr end
        extra.reaction = reaction
        core.reaction = nil
    end

    if def.onConsumed ~= nil and def.onConsume ~= nil then
        return nil, nil, "specify either onConsume or onConsumed, not both"
    end
    local consumeField = def.onConsume ~= nil and "onConsume" or "onConsumed"
    local consumeFn = def.onConsume ~= nil and def.onConsume or def.onConsumed
    if consumeFn ~= nil then
        if type(consumeFn) ~= "function" then return nil, nil, consumeField .. " must be a function(ctx)" end
        extra.onConsumed = consumeFn
        core.onConsumed = nil
    end
    core.onConsume = nil

    local lang = opts.lang or M.currentLanguage(opts.Mod)
    local textApi = opts.textApi or (opts.Mod and opts.Mod.text)
    local name, names, nerr = normalizeText(def.name, "name", 64, lang, textApi, not opts.patch)
    if nerr then return nil, nil, nerr end
    if name then core.name = name end
    if names then extra.nameByLang = names end

    local description, descriptions, derr = normalizeText(def.description, "description", 4096, lang, textApi, false)
    if derr then return nil, nil, derr end
    if description ~= nil then core.description = description end
    if descriptions then extra.descriptionByLang = descriptions end

    return core, extra, nil
end

-- Evaluates a dynamic ABV function. Returns an integer -99..99 or nil, err.
function M.evalAlcohol(fn, ctx)
    if type(fn) ~= "function" then return nil, "alcohol must be a function" end
    local ok, v = pcall(fn, ctx)
    if not ok then return nil, "alcohol(ctx) failed: " .. tostring(v) end
    if type(v) ~= "number" or v ~= v then return nil, "alcohol(ctx) must return a number" end
    if v >= 0 then v = math.floor(v + 0.5) else v = math.ceil(v - 0.5) end
    if v < -99 then v = -99 elseif v > 99 then v = 99 end
    return v
end

-- Normalises the read values into the ctx passed to `alcohol(ctx)`.
function M.makeContext(src)
    src = src or {}
    local function who(s)
        if type(s) ~= "table" then return nil end
        local a, m = tonumber(s.alcohol), tonumber(s.max)
        if a == nil and m == nil then return nil end
        return { alcohol = a, max = m }
    end
    local ctx = {
        player = who(src.player),
        fam = who(src.fam),
        level = tonumber(src.level),
        round = tonumber(src.round),
        turn = tonumber(src.turn),
        difficulty = src.difficulty,
        challenge = src.challenge == true,
        rules = {},
    }
    for _, id in ipairs(src.rules or {}) do
        if type(id) == "number" then ctx.rules[#ctx.rules + 1] = id end
    end
    return ctx
end

-----------------------------------------------------------------------------------------------
-- engine readers (all pcall-protected)
-----------------------------------------------------------------------------------------------
local function param(p)
    if p == nil then return nil end
    local ok, v = pcall(function() return p:get() end)
    return ok and v or nil
end

local function findFirst(className)
    local f = rawget(_G, "FindFirstOf")
    if type(f) ~= "function" then return nil end
    local ok, o = pcall(f, className)
    return ok and valid(o) and o or nil
end

local function findAll(className)
    local f = rawget(_G, "FindAllOf")
    if type(f) ~= "function" then return {} end
    local ok, list = pcall(f, className)
    return ok and type(list) == "table" and list or {}
end

local function objectField(o, name)
    if not valid(o) then return nil end
    local ok, v = pcall(function() return o[name] end)
    return ok and v or nil
end

-- Structs are userdata too but have no IsValid; read their fields with pcall only.
local function anyField(o, name)
    if type(o) ~= "userdata" and type(o) ~= "table" then return nil end
    local ok, v = pcall(function() return o[name] end)
    return ok and v or nil
end

local function call0(o, name)
    if not valid(o) then return nil end
    local fn = method(o, name)
    if not fn then return nil end
    local ok, v = pcall(fn, o)
    return ok and v or nil
end

local function readStatus(className)
    local o = findFirst(className)
    if not o then return nil end
    local st = objectField(o, "DrinkerStatus")
    if not valid(st) then return nil end
    local a = objectField(st, "AlcoholCurrent")
    local m = objectField(st, "AlcoholMax")
    if a == nil and m == nil then return nil end
    return { alcohol = a, max = m }
end

local function ruleIdOf(e)
    if type(e) == "number" then return e end
    for _, field in ipairs({ "FamSkillItemID", "SkillItemID", "RuleID", "ID" }) do
        local v = anyField(e, field)
        if type(v) == "number" then return v end
    end
    return nil
end

local function readRuleIds(mg)
    if not valid(mg) then return {} end
    for _, prop in ipairs(PATHS.ruleProps) do
        local v = objectField(mg, prop)
        if v ~= nil then
            local out = {}
            if type(v) == "table" then
                for i = 1, #v do
                    local id = ruleIdOf(v[i])
                    if id then out[#out + 1] = id end
                end
            else
                local n = call0(v, "GetArrayNum")
                if type(n) == "number" then
                    for i = 1, n do
                        local e
                        local ok = pcall(function() e = v[i] end)
                        local id = ok and ruleIdOf(e) or nil
                        if id then out[#out + 1] = id end
                    end
                else
                    local id = ruleIdOf(v)
                    if id then out[1] = id end
                end
            end
            if #out > 0 then return out end
        end
    end
    return {}
end

function M.readContext(mg)
    mg = valid(mg) and mg or findFirst(PATHS.stationClass)
    local pp = findFirst(PATHS.progressClass)
    local src = {
        player = readStatus(PATHS.playerDrinker),
        fam = readStatus(PATHS.famDrinker),
        level = call0(pp, "GetCurrentGameLevel"),
        round = call0(pp, "GetCurrentRoundIndex"),
        challenge = call0(pp, "IsInChallengeMode"),
        difficulty = call0(pp, "GetDifficulty"),
    }
    if valid(mg) then
        src.turn = objectField(mg, "CurrentTurn")
        src.rules = readRuleIds(mg)
    end
    return M.makeContext(src)
end

-----------------------------------------------------------------------------------------------
-- drink objects / extras application
-----------------------------------------------------------------------------------------------
local function drinkObjects(id)
    local out = {}
    for _, d in ipairs(findAll(PATHS.drinkClass)) do
        if valid(d) and objectField(d, "DrinkID") == id then out[#out + 1] = d end
    end
    -- The progress cache also knows assets that FindAllOf may not have returned yet.
    local pp = findFirst(PATHS.progressClass)
    local cache = pp and objectField(pp, "DrinkCache")
    local find = cache and method(cache, "Find")
    if find then
        local ok, obj = pcall(find, cache, id)
        if ok and obj ~= nil and not valid(obj) then pcall(function() obj = obj:get() end) end
        if valid(obj) then
            local seen = false
            for _, d in ipairs(out) do if d == obj then seen = true break end end
            if not seen then out[#out + 1] = obj end
        end
    end
    return out
end

local function findDrinkObject(id)
    local first
    for _, d in ipairs(drinkObjects(id)) do
        local n = fullName(d) or ""
        if n:find("/Gameplay/MainGame/Drink/", 1, true) then return d end
        first = first or d
    end
    return first
end

local extraSlots, extraDefinitions, ruleSlots = {}, {}, {}

local function writeExtra(extra, owner, key, readOriginal, setter, value)
    if not extra.undo then return setter(value) end
    local ok, address = pcall(function() return owner:GetAddress() end)
    local identity = ok and address or owner
    local slots = extraSlots[identity] or {}
    extraSlots[identity] = slots
    return ownership.run(function()
        local fields = extra.applied[identity] or {}
        extra.applied[identity] = fields
        if fields[key] then return setter(value) end
        fields[key] = true
        return ownership.patch(extra.undo, slots, key, readOriginal, setter, value)
    end)
end

local function writeAlcohol(extra, drink, value)
    local changed = false
    for _, field in ipairs({ "Alcohol", "DefaultAlcohol" }) do
        local ok = writeExtra(extra, drink, field, function() return drink[field] end, function(v)
            if valid(drink) then drink[field] = v end
        end, value)
        if ok then changed = true end
    end
    return changed
end

local function applyDynamicAlcohol(id, extra, ctx)
    local value, err = M.evalAlcohol(extra.dynamicAlcohol, ctx)
    if value == nil then
        warnOnce("abv:" .. tostring(id), "drink %s alcohol(ctx) failed: %s", tostring(id), tostring(err))
        return false
    end
    local objs = drinkObjects(id)
    if #objs == 0 then return false end
    local changed = 0
    for _, d in ipairs(objs) do
        local ok = writeAlcohol(extra, d, value)
        if ok then changed = changed + 1 end
    end
    if changed == 0 then return false end
    S.lastAlcohol[id] = value
    extra.lastAlcohol = value
    return true
end

local function writeStructWeight(extra, owner, prop, index, entry, weight)
    for _, field in ipairs({ "Weight", "Rate", "DrawRate" }) do
        local ok, v = pcall(function() return entry[field] end)
        if ok and v ~= nil then
            local ok2 = writeExtra(extra, owner, prop .. ":" .. index .. ":" .. field,
                function() return v end, function(value)
                    if valid(owner) then entry[field] = value end
                end, weight)
            if ok2 then return true end
        end
    end
    return false
end

local function applyCardWeights(obj, cards, extra)
    for _, prop in ipairs(PATHS.cardProps) do
        local v = objectField(obj, prop)
        if v ~= nil then
            local applied = false
            local add = method(v, "Add")
            local find = method(v, "Find")
            if add and find then
                local ids = {}
                for id in pairs(cards) do ids[#ids + 1] = id end
                table.sort(ids)
                for _, id in ipairs(ids) do
                    local ok = writeExtra(extra, obj, prop .. ":" .. id, function()
                        local old = find(v, id)
                        if type(old) == "userdata" then return old:get() end
                        return old
                    end, function(value)
                        if not valid(obj) then return true end
                        if value == nil and method(v, "Remove") then v:Remove(id)
                        else add(v, id, value) end
                        if value == nil and find(v, id) ~= nil then return false, "card weight could not be removed" end
                    end, cards[id])
                    if ok then applied = true end
                end
            else
                local n = call0(v, "GetArrayNum")
                if type(n) == "number" then
                    for i = 1, n do
                        local entry
                        local ok = pcall(function() entry = v[i] end)
                        if ok and entry ~= nil then
                            local sid = anyField(entry, "SkillItemID") or anyField(entry, "SkillID")
                            if sid == nil then
                                local sk = objectField(entry, "Skill")
                                if sk then sid = anyField(sk, "SkillItemID") or anyField(sk, "SkillID") end
                            end
                            if sid ~= nil and cards[sid] ~= nil then
                                if writeStructWeight(extra, obj, prop, i, entry, cards[sid]) then applied = true end
                            end
                        end
                    end
                end
            end
            if applied then return true, prop end
        end
    end
    return false, nil
end

local function applyCards(id, extra)
    local objs = drinkObjects(id)
    if #objs == 0 then return false end
    local cards = M.resolveCards(extra.cards)
    local any = false
    for _, d in ipairs(objs) do
        local ok, prop = applyCardWeights(d, cards, extra)
        if ok then any = true; extra.cardsProp = prop end
    end
    if not any then
        warnOnce("cards:" .. tostring(id),
            "drink %s: no card weight property found (tried %s); use Mod.game.drinks.probe()",
            tostring(id), table.concat(PATHS.cardProps, ", "))
    end
    return any
end

local function applyEntry(id, extra, ctx)
    if type(extra) ~= "table" then return end
    if extra.dynamicAlcohol then applyDynamicAlcohol(id, extra, ctx) end
    if extra.cards then applyCards(id, extra) end
end

-----------------------------------------------------------------------------------------------
-- lineup hook + editable event
-----------------------------------------------------------------------------------------------
local function gameBus()
    if S.gameBus then return S.gameBus end
    local ok, g = pcall(require, "api.game")
    if ok and type(g) == "table" and g.bus then S.gameBus = g.bus; return g.bus end
    return nil
end

local function asArray(v)
    if type(v) == "table" then
        local n = #v
        if n == 0 then return nil end
        return {
            len = n,
            get = function(i) return v[i] end,
            set = function(i, x) v[i] = x end,
        }
    end
    local n = call0(v, "GetArrayNum")
    if type(n) ~= "number" or n == 0 then return nil end
    return {
        len = n,
        get = function(i) local ok, x = pcall(function() return v[i] end); return ok and x or nil end,
        set = function(i, x) v[i] = x end,
    }
end

-- Returns the id of a lineup element and how it is stored (number / object / struct).
local function lineupElement(e)
    if type(e) == "number" then return e, "number" end
    if e == nil then return nil end
    for _, field in ipairs({ "DrinkID", "DrinkId", "id" }) do
        local v = anyField(e, field)
        if type(v) == "number" then
            local kind = method(e, "GetClass") and "object" or "struct"
            return v, kind
        end
    end
    return nil
end

local function findLineup(mg)
    if not valid(mg) then return nil end
    for _, prop in ipairs(PATHS.lineupProps) do
        local arr = objectField(mg, prop)
        if arr ~= nil then
            local a = asArray(arr)
            if a and a.len == 3 then
                local entries, ids, okAll = {}, {}, true
                for i = 1, 3 do
                    local e = a.get(i)
                    local id, kind = lineupElement(e)
                    entries[i] = { id = id, kind = kind, raw = e }
                    ids[i] = id
                    if not id then okAll = false end
                end
                if okAll then
                    return { prop = prop, arr = arr, a = a, entries = entries, ids = ids }
                end
            end
        end
    end
    return nil
end

local function applyWriteback(found)
    for i = 1, 3 do
        local id, old = found.ids[i], found.entries[i].id
        if id ~= old then
            local obj = findDrinkObject(id)
            if not obj then
                found.ids[i] = old
                warnOnce("lineup:id:" .. tostring(id), "lineup: unknown drink id %s (kept %s)",
                    tostring(id), tostring(old))
            else
                local entry = found.entries[i]
                local ok = pcall(function()
                    if entry.kind == "number" then
                        found.a.set(i, id)
                    elseif entry.kind == "object" then
                        found.a.set(i, obj)
                    else
                        entry.raw.DrinkID = id
                    end
                end)
                if ok then
                    entry.id = id
                    entry.raw = (entry.kind == "object") and obj or entry.raw
                else
                    found.ids[i] = old
                    warnOnce("lineup:write:" .. tostring(id), "lineup: cannot write drink %s into %s",
                        tostring(id), tostring(found.prop))
                end
            end
        end
    end
end

local function processLineup(mg)
    local found = findLineup(mg)
    if not found then return false end
    S.lastLineup = copyList(found.ids)
    local ctx = M.readContext(mg)
    S.lastContext = ctx

    local bus = gameBus()
    if bus then bus.emit("lineup", found.ids, ctx) end

    -- handlers edit in place; reject values that are not ids
    for i = 1, 3 do
        if not isInt(found.ids[i]) then found.ids[i] = found.entries[i].id end
    end
    applyWriteback(found)
    S.lastLineup = copyList(found.ids)
    for i = 1, 3 do applyEntry(found.ids[i], S.extras[found.ids[i]], ctx) end
    if next(S.hideAbvTokens) ~= nil then M._refreshHideAbv() end
    return true
end

local function writeRuleField(patch, target, field)
    return writeExtra(patch, target, field, function() return target[field] end, function(v)
        if valid(target) then
            target[field] = v
            if target[field] ~= v then return false, field .. " read-back differs" end
        end
    end, patch.value)
end

local function applyStoredRules()
    for name, patch in pairs(S.ruleValues) do
        local targets = {}
        for _, a in ipairs(findAll(PATHS.ruleAssetClass)) do if valid(a) then targets[#targets + 1] = a end end
        local mg = findFirst(PATHS.stationClass)
        if mg then targets[#targets + 1] = mg end
        for _, t in ipairs(targets) do
            for _, field in ipairs(RULE_FIELDS[name]) do
                if objectField(t, field) ~= nil then writeRuleField(patch, t, field) end
            end
        end
    end
end

local ensureCheerHooks
local function restorePendingDrink(who)
    local restore = S.pendingDrinkRestore[who]
    S.pendingDrinkRestore[who] = nil
    if not restore then return end
    for _, item in ipairs(restore.glasses or {}) do
        if valid(item.drinkData) then
            pcall(function() item.drinkData.Alcohol = item.origAlcohol end)
        end
    end
end

local function classAddrOf(fnPath)
    local sf = rawget(_G, "StaticFindObject")
    if type(sf) ~= "function" or type(fnPath) ~= "string" then return nil end
    local clsPath = fnPath:match("^([^:]+):")
    if not clsPath then return nil end
    local ok, cls = pcall(sf, clsPath)
    if not (ok and valid(cls)) then return nil end
    local okA, addr = pcall(function() return cls:GetAddress() end)
    if okA and addr ~= nil then return addr end
    return cls
end

local function isCDO(o)
    local n = fullName(o)
    return type(n) == "string" and n:find("Default__", 1, true) ~= nil
end

local function objAddr(o)
    if not valid(o) then return nil end
    local ok, addr = pcall(function() return o:GetAddress() end)
    if ok and addr ~= nil then return addr end
    return nil
end

local function liveMainGame()
    local fallback
    for _, o in ipairs(findAll(PATHS.stationClass)) do
        if valid(o) and not isCDO(o) then
            if valid(objectField(o, "GlassPlacementHandler"))
                or valid(objectField(o, "Player"))
                or valid(objectField(o, "Bartender")) then
                return o
            end
            if not fallback then fallback = o end
        end
    end
    if fallback then return fallback end
    return findFirst(PATHS.stationClass)
end

local function recordCheerClassAddrs()
    for _, k in ipairs({ "selectedGlassBothActivate", "cheerActivate" }) do
        local addr = classAddrOf(PATHS[k])
        if addr ~= nil then S.cheerClassAddrs[k] = addr end
    end
end

local function cheerClassesChanged()
    local keys = { "selectedGlassBothActivate", "cheerActivate" }
    for _, k in ipairs(keys) do
        local addr = classAddrOf(PATHS[k])
        if addr ~= nil then
            if S.cheerClassAddrs[k] == nil then
                S.cheerClassAddrs[k] = addr
            elseif S.cheerClassAddrs[k] ~= addr then
                return true
            end
        end
    end
    return false
end

local function hookPre(self)
    M.expireModifiers("turn")
    S.turnDrinkApplied.player = false
    S.turnDrinkApplied.fam = false
    restorePendingDrink("player")
    restorePendingDrink("fam")
    if ensureCheerHooks then
        if cheerClassesChanged() then
            ensureCheerHooks(true)
        elseif #S.modifiers > 0 then
            ensureCheerHooks()
        end
    end
    local mg = param(self) or findFirst(PATHS.stationClass)
    S.lineupThisCall = false
    if not valid(mg) then return end
    local ok, done = pcall(processLineup, mg)
    if ok then S.lineupThisCall = done end
end

local function hookPost(self)
    local mg = param(self) or findFirst(PATHS.stationClass)
    if not valid(mg) then return end
    if not S.lineupThisCall then pcall(processLineup, mg) end
    -- Re-apply every turn: dynamic ABV (current player/Fam intoxication) and card weights.
    local ctx = M.readContext(mg)
    for id, extra in pairs(S.extras) do
        pcall(applyEntry, id, extra, ctx)
    end
    pcall(applyStoredRules)
    S.lineupThisCall = false
    M._retryMissing(0)
end

-- Extended drinks are added to the game's drink cache a moment after the first lineup hook fires, so
-- an entry whose asset does not exist yet is retried shortly afterwards (and re-rolled after each drink).
function M._retryMissing(attempt)
    local missing = false
    for id, extra in pairs(S.extras) do
        if type(extra) == "table" and (extra.dynamicAlcohol or extra.cards) and #drinkObjects(id) == 0 then
            missing = true
        end
    end
    if not missing or attempt >= 20 or S.retryPending then return end
    local delay = rawget(_G, "ExecuteWithDelay")
    if type(delay) ~= "function" then return end
    S.retryPending = true
    local onGame = rawget(_G, "ExecuteInGameThread")
    delay(1500, function()
        local function run()
            S.retryPending = false
            local ok, err = pcall(function()
                local ctx = M.readContext()
                for id, extra in pairs(S.extras) do
                    local applied, aerr = pcall(applyEntry, id, extra, ctx)
                    if not applied then warnOnce("retry:" .. tostring(id), "drink %s retry failed: %s", tostring(id), tostring(aerr)) end
                end
            end)
            if not ok then warnOnce("retryall", "drink retry failed: %s", tostring(err)) end
            M._retryMissing(attempt + 1)
        end
        if type(onGame) == "function" then onGame(run) else run() end
    end)
end

-- Dynamic ABVs (`alcohol = function(ctx)`) are re-rolled on every reroll as well as at turn start: the bar
-- reads the value when it builds the bottle, so the roll happens just before the draw and is written again
-- just after it (the game duplicates drink assets, and the duplicates are written too).
local function rerollPre()
    pcall(function()
        local ctx = M.readContext()
        for id, extra in pairs(S.extras) do
            if type(extra) == "table" and extra.dynamicAlcohol then pcall(applyDynamicAlcohol, id, extra, ctx) end
        end
    end)
end

local function rerollPost()
    pcall(function()
        for id, extra in pairs(S.extras) do
            if type(extra) == "table" and extra.dynamicAlcohol and extra.lastAlcohol ~= nil then
                for _, d in ipairs(drinkObjects(id)) do
                    writeAlcohol(extra, d, extra.lastAlcohol)
                end
            end
        end
    end)
end

local function ensureRerollHook(forceRefresh)
    if forceRefresh then
        local un = rawget(_G, "UnregisterHook")
        if type(un) == "function" then
            for _, id in ipairs(S.rerollHookIds) do
                if id ~= nil and id ~= 0 then pcall(un, id) end
            end
        end
        S.rerollHookIds = {}
        S.rerollHooked = false
    end
    if S.rerollHooked then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return false end
    local ok, preId, postId = pcall(reg, PATHS.reroll, rerollPre, rerollPost)
    if ok then
        S.rerollHooked = true
        if preId ~= nil and preId ~= 0 then
            S.rerollHookIds[#S.rerollHookIds + 1] = preId
        end
        if postId ~= nil and postId ~= 0 and postId ~= preId then
            S.rerollHookIds[#S.rerollHookIds + 1] = postId
        end
    end
    return ok
end

local function onGameStartPre()
    S.turnDrinkApplied.player = false
    S.turnDrinkApplied.fam = false
    restorePendingDrink("player")
    restorePendingDrink("fam")
    if type(rawget(_G, "UnregisterHook")) == "function" then
        if ensureCheerHooks and (S.cheerHooked or #S.modifiers > 0) then
            ensureCheerHooks(true)
        end
        if S.rerollHooked then
            ensureRerollHook(true)
        end
    end
end

local function scheduleRerollRetry(attempt)
    if S.rerollHooked or S.rerollScheduled or attempt > 60 then return end
    local delay = rawget(_G, "ExecuteWithDelay")
    if type(delay) ~= "function" then return end
    S.rerollScheduled = true
    delay(3000, function()
        local onGame = rawget(_G, "ExecuteInGameThread")
        local function run()
            S.rerollScheduled = false
            if not ensureRerollHook() then scheduleRerollRetry(attempt + 1) end
        end
        if type(onGame) == "function" then onGame(run) else run() end
    end)
end

local function ensureHook(Mod)
    if S.hook.state == "ok" then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return false end
    local ok, err = pcall(reg, PATHS.setupDrinkDeck, hookPre, hookPost)
    if ok then
        S.hook.state = "ok"
        S.hook.attempts = 0
        S.hook.lastError = nil
        if not S.gameStartHooked then
            local okGS = pcall(reg, PATHS.gameStart, onGameStartPre, nil)
            if okGS then S.gameStartHooked = true end
        end
        if not ensureRerollHook() then scheduleRerollRetry(0) end

        -- The battle class may already exist: apply our extras once.
        local mg = findFirst(PATHS.stationClass)
        if mg then
            pcall(function()
                local ctx = M.readContext(mg)
                for id, extra in pairs(S.extras) do applyEntry(id, extra, ctx) end
                applyStoredRules()
            end)
        end
        return true
    end
    S.hook.lastError = tostring(err)
    return false
end

local function scheduleHookRetry(Mod)
    if S.hook.state == "ok" or S.hook.scheduled then return end
    local t = Mod and Mod.timer
    if not (t and type(t.after) == "function") then return end
    S.hook.scheduled = true
    t.after(2000, function()
        S.hook.scheduled = false
        S.hook.attempts = S.hook.attempts + 1
        if ensureHook(Mod) then return end
        if S.hook.attempts >= 30 then
            warnOnce("hook", "lineup hook could not be installed: %s", tostring(S.hook.lastError))
        else
            scheduleHookRetry(Mod)
        end
    end)
end

function M._installHook(Mod)
    ensureCheerHooks()
    if ensureHook(Mod) then return true end
    scheduleHookRetry(Mod)
    return false, S.hook.lastError
end

-----------------------------------------------------------------------------------------------
-- rules helpers (freeChanges / changeCost probes)
-----------------------------------------------------------------------------------------------
local function ruleTargets()
    local out = {}
    for _, a in ipairs(findAll(PATHS.ruleAssetClass)) do if valid(a) then out[#out + 1] = a end end
    local mg = findFirst(PATHS.stationClass)
    if mg then out[#out + 1] = mg end
    return out
end

local function findRuleField(targets, fields)
    for _, field in ipairs(fields) do
        for _, t in ipairs(targets) do
            local v = objectField(t, field)
            if v ~= nil then return field, t, v end
        end
    end
    return nil
end

local function setExtRule(name, value, mod)
    local fields = RULE_FIELDS[name]
    if not fields then return nil, "unknown rule '" .. tostring(name) .. "'" end
    if type(value) ~= "number" or value ~= value then return nil, "rule '" .. name .. "' expects a number" end
    if name == "freeChanges" then
        if value < 0 then value = 0 elseif value > 99 then value = 99 end
    else
        if value < 0 then value = 0 elseif value > 9999 then value = 9999 end
    end
    value = math.floor(value + 0.5)
    local targets = ruleTargets()
    local field = findRuleField(targets, fields)
    if not field then
        warnOnce("rule:" .. name,
            "rule '%s': no field found on %s or the battle subsystem (tried %s); use Mod.game.rules.probe()",
            name, PATHS.ruleAssetClass, table.concat(fields, ", "))
        return nil, "rule '" .. name .. "': field not found (probe at runtime)"
    end
    local patch = { undo = {}, applied = {}, value = value }
    ownership.defer(mod, "extended rule " .. name, function() return ownership.drain(patch.undo) end)
    local changed = 0
    for _, t in ipairs(targets) do
        if objectField(t, field) ~= nil then
            local ok = writeRuleField(patch, t, field)
            if ok then changed = changed + 1 end
        end
    end
    if changed == 0 then return nil, "rule '" .. name .. "': field is not writable" end
    ownership.patch(patch.undo, ruleSlots, name, function() return S.ruleValues[name] end,
        function(v) S.ruleValues[name] = v end, patch)
    return true
end

local function getExtRule(name)
    local fields = RULE_FIELDS[name]
    if not fields then return nil, "unknown rule '" .. tostring(name) .. "'" end
    if S.ruleValues[name] ~= nil then return S.ruleValues[name].value end
    local field, _, value = findRuleField(ruleTargets(), fields)
    if field then return value end
    return nil, "rule '" .. name .. "': field not found (probe at runtime)"
end

function M.probeRules()
    local targets = ruleTargets()
    local out = { targets = #targets, fields = {} }
    for name, fields in pairs(RULE_FIELDS) do
        local entry = {}
        for _, field in ipairs(fields) do
            local _, owner, value = findRuleField(targets, { field })
            entry[#entry + 1] = { name = field, found = owner ~= nil, value = value }
        end
        out.fields[name] = entry
    end
    return out
end

-----------------------------------------------------------------------------------------------
-- public diagnostics
-----------------------------------------------------------------------------------------------
local function sampleContainer(v)
    local out = {}
    local foreach = method(v, "ForEach")
    if foreach then
        pcall(foreach, v, function(k, val)
            if #out >= 5 then return end
            local key, value = k, val
            if type(key) ~= "number" and type(key) ~= "string" then
                local ok, x = pcall(function() return key:get() end)
                if ok then key = x end
            end
            if type(value) ~= "number" and type(value) ~= "string" then
                local ok, x = pcall(function() return value:get() end)
                if ok then value = x end
            end
            out[#out + 1] = { key = tostring(key), value = tostring(value) }
        end)
        return out
    end
    local n = call0(v, "GetArrayNum")
    if type(n) == "number" then
        for i = 1, math.min(n, 5) do
            local e
            pcall(function() e = v[i] end)
            out[#out + 1] = { key = tostring(i), value = tostring(e) }
        end
    end
    return out
end

local function probeContainer(name, v)
    local a = v ~= nil and asArray(v) or nil
    return {
        name = name,
        found = v ~= nil,
        length = a and a.len or nil,
        sample = v ~= nil and sampleContainer(v) or nil,
    }
end

function M.probeStation()
    local mg = findFirst(PATHS.stationClass)
    local out = { lineupProps = {}, ruleProps = {} }
    for _, prop in ipairs(PATHS.lineupProps) do
        out.lineupProps[#out.lineupProps + 1] = probeContainer(prop, mg and objectField(mg, prop) or nil)
    end
    for _, prop in ipairs(PATHS.ruleProps) do
        out.ruleProps[#out.ruleProps + 1] = probeContainer(prop, mg and objectField(mg, prop) or nil)
    end
    return out
end

function M.probeDrink(id)
    local d = nil
    for _, o in ipairs(drinkObjects(id)) do
        local n = fullName(o) or ""
        if n:find("/Gameplay/MainGame/Drink/", 1, true) then d = o; break end
        d = d or o
    end
    if not d then return nil, "drink " .. tostring(id) .. " not found" end
    local out = M.probeStation()
    out.id = id
    out.object = fullName(d)
    out.cardProps = {}
    for _, prop in ipairs(PATHS.cardProps) do
        out.cardProps[#out.cardProps + 1] = probeContainer(prop, objectField(d, prop))
    end
    out.rules = M.probeRules()
    return out
end

-----------------------------------------------------------------------------------------------
-- nextDrinkModifier: pure evaluation, consumption, expiry, and live Cheer hooks
-----------------------------------------------------------------------------------------------
local VALID_TARGETS = { player = "player", fam = "fam", bartender = "fam", both = "both" }
local VALID_EXPIRES = { drink = true, turn = true, battle = true }

local function isFiniteNumber(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function roundClampAbv(v)
    if v >= 0 then v = math.floor(v + 0.5) else v = math.ceil(v - 0.5) end
    if v < -99 then return -99 end
    if v > 99 then return 99 end
    return v
end

local function modifierMatches(m, who)
    if m.active ~= true then return false end
    if m.deferUntilAfterApply and m.deferUntilAfterApply[who] then return false end
    if m.target ~= who and m.target ~= "both" then return false end
    if m.expires == "drink" and (m.remaining[who] or 0) <= 0 then return false end
    return true
end

-- Evaluates all active modifiers for `who` ("player"|"fam") against `baseAbv`.
-- Evaluation order:
--   1. addAbv (summed in registration order)
--   2. multAbv (multiplied in registration order)
--   3. capAbv (minimum cap across matching modifiers)
--   4. round half-away-from-zero and clamp to -99..99
--   5. preventPuke (logical OR across matching modifiers)
function M.evaluateDrinkModifiers(baseAbv, who)
    local abv = tonumber(baseAbv) or 0
    local matched = {}
    for _, m in ipairs(S.modifiers) do
        if modifierMatches(m, who) then matched[#matched + 1] = m end
    end
    for _, m in ipairs(matched) do
        if m.addAbv ~= nil then abv = abv + m.addAbv end
    end
    for _, m in ipairs(matched) do
        if m.multAbv ~= nil then abv = abv * m.multAbv end
    end
    for _, m in ipairs(matched) do
        if m.capAbv ~= nil then abv = math.min(abv, m.capAbv) end
    end
    local preventPuke = false
    local ids = {}
    for _, m in ipairs(matched) do
        if m.preventPuke then preventPuke = true end
        ids[#ids + 1] = m.id
    end
    return roundClampAbv(abv), preventPuke, ids
end

local function pruneInactiveModifiers()
    local kept = {}
    for _, m in ipairs(S.modifiers) do
        if m.active then kept[#kept + 1] = m end
    end
    S.modifiers = kept
end

local function clearDeferredModifiers(who)
    for _, m in ipairs(S.modifiers) do
        if m.deferUntilAfterApply then
            m.deferUntilAfterApply[who] = nil
            if next(m.deferUntilAfterApply) == nil then
                m.deferUntilAfterApply = nil
            end
        end
    end
end

function M.consumeDrinkModifiers(who, onlyIds)
    if who ~= "player" and who ~= "fam" then return end
    for _, m in ipairs(S.modifiers) do
        if m.active and m.expires == "drink"
            and (onlyIds == nil or onlyIds[m.id] == true)
            and not (m.deferUntilAfterApply and m.deferUntilAfterApply[who])
            and (m.remaining[who] or 0) > 0 then
            m.remaining[who] = m.remaining[who] - 1
            if (m.remaining.player or 0) <= 0 and (m.remaining.fam or 0) <= 0 then
                m.active = false
            end
        end
    end
    pruneInactiveModifiers()
end

function M.expireModifiers(reason)
    if reason == "turn" then
        for _, m in ipairs(S.modifiers) do
            if m.expires == "turn" then m.active = false end
        end
    elseif reason == "battle" or reason == "runReset" then
        for _, m in ipairs(S.modifiers) do m.active = false end
    end
    pruneInactiveModifiers()
end

function M.listModifiers(who)
    local out = {}
    for _, m in ipairs(S.modifiers) do
        if m.active and (who == nil or modifierMatches(m, who)) then
            out[#out + 1] = {
                id = m.id,
                modId = m.modId,
                target = m.target,
                addAbv = m.addAbv,
                multAbv = m.multAbv,
                capAbv = m.capAbv,
                preventPuke = m.preventPuke,
                expires = m.expires,
                remaining = { player = m.remaining.player, fam = m.remaining.fam },
            }
        end
    end
    return out
end

local function hasActiveModifierFor(who)
    for _, m in ipairs(S.modifiers) do
        if modifierMatches(m, who) then return true end
    end
    return false
end

local function drinkerActorFor(who, mg)
    if valid(mg) then
        local prop = who == "player" and "Player" or "Bartender"
        local d = objectField(mg, prop)
        if valid(d) and not isCDO(d) then return d end
    end
    local cls = who == "player" and PATHS.playerDrinker or PATHS.famDrinker
    return findFirst(cls)
end

local function drinkerStatusFor(who, mg)
    local dr = drinkerActorFor(who, mg)
    return dr and objectField(dr, "DrinkerStatus") or nil
end

local function selectedGlassesFor(who, mg)
    local out = {}
    mg = valid(mg) and mg or liveMainGame()
    local matchWho = who
    if valid(mg) and anyField(mg, "bIsReverseGlassSelect") == true then
        matchWho = (who == "player") and "fam" or "player"
    end
    local actor = drinkerActorFor(matchWho, mg)
    local actorAddr = objAddr(actor)
    local actorName = fullName(actor)
    local needle1 = matchWho == "player" and "Player" or "BT"
    local needle2 = matchWho == "player" and "PL" or "Bartender"
    local glasses = {}
    local handler = valid(mg) and objectField(mg, "GlassPlacementHandler") or nil
    local boardArr = valid(handler) and objectField(handler, "GlassesOnBoard") or nil
    local boardN = call0(boardArr, "GetArrayNum")
    if type(boardN) == "number" and boardN > 0 then
        for i = 1, boardN do
            local ok, g = pcall(function() return boardArr[i] end)
            if ok and valid(g) then glasses[#glasses + 1] = g end
        end
    end
    if #glasses == 0 then
        glasses = findAll(PATHS.glassClass)
    end
    for _, g in ipairs(glasses) do
        if valid(g) then
            local sel = objectField(g, "SelectedBy")
            local dd = objectField(g, "DrinkData")
            if valid(sel) and valid(dd) then
                local selAddr = objAddr(sel)
                local selName = fullName(sel) or ""
                local matched = (actorAddr ~= nil and selAddr == actorAddr)
                    or (actor ~= nil and sel == actor)
                    or (actorName ~= nil and selName == actorName)
                    or (actor == nil and (selName:find(needle1, 1, true) ~= nil or selName:find(needle2, 1, true) ~= nil))
                if matched then
                    out[#out + 1] = { glass = g, drinkData = dd }
                end
            end
        end
    end
    return out
end

local function cheerDrinkDataList(ga, who, mg)
    if valid(ga) then
        local prop = who == "player" and "Drink Datas Player" or "Drink Datas Bartender"
        local arr = objectField(ga, prop)
        local n = call0(arr, "GetArrayNum")
        if type(n) == "number" and n > 0 then
            local out = {}
            for i = 1, n do
                local ok, dd = pcall(function() return arr[i] end)
                if ok and valid(dd) then out[#out + 1] = { drinkData = dd } end
            end
            if #out > 0 then return out end
        end
    end
    return selectedGlassesFor(who, mg)
end

local function cheerDrinkPre(self, who)
    if S.turnDrinkApplied[who] then return end
    if S.pendingDrinkRestore[who] ~= nil then return end
    if not hasActiveModifierFor(who) then return end
    local ga = param(self)
    local mg = liveMainGame()
    local status = drinkerStatusFor(who, mg)
    local curAlc = status and anyField(status, "AlcoholCurrent")
    local maxAlc = status and anyField(status, "AlcoholMax")
    local running = type(curAlc) == "number" and curAlc or 0
    local items = cheerDrinkDataList(ga, who, mg)
    if #items == 0 then return end
    local restore = { glasses = {}, preventPuke = false, ga = ga, appliedIds = {} }
    for _, item in ipairs(items) do
        local dd = item.drinkData
        local orig = anyField(dd, "Alcohol")
        if type(orig) == "number" then
            local eff, prevent, ids = M.evaluateDrinkModifiers(orig, who)
            if type(ids) == "table" then
                for _, mid in ipairs(ids) do restore.appliedIds[mid] = true end
            end
            if prevent then
                restore.preventPuke = true
                if type(maxAlc) == "number" then
                    local safeMax = math.max(0, maxAlc - 1)
                    local headroom = math.max(0, safeMax - running)
                    if eff > headroom then eff = headroom end
                end
            end
            running = running + eff
            restore.glasses[#restore.glasses + 1] = { drinkData = dd, origAlcohol = orig }
            pcall(function() dd.Alcohol = eff end)
            log.info("[drinks] nextDrinkModifier applied (%s): %d -> %d (preventPuke=%s)", who, orig, eff, tostring(prevent))
        end
    end
    S.pendingDrinkRestore[who] = restore
end

local function cheerDrinkPost(self, who, fromDrinkEvent)
    local restore = S.pendingDrinkRestore[who]
    S.pendingDrinkRestore[who] = nil
    if restore then
        for _, item in ipairs(restore.glasses or {}) do
            if valid(item.drinkData) then
                pcall(function() item.drinkData.Alcohol = item.origAlcohol end)
            end
        end
        if restore.preventPuke then
            local status = drinkerStatusFor(who)
            if valid(status) then
                local maxAlc = anyField(status, "AlcoholMax")
                local curAlc = anyField(status, "AlcoholCurrent")
                local busted = anyField(status, "bBusted")
                local safeMax = type(maxAlc) == "number" and math.max(0, maxAlc - 1) or nil
                if safeMax ~= nil and ((type(curAlc) == "number" and curAlc > safeMax) or busted == true) then
                    pcall(function() status:SetCurrentAlcohol(safeMax, false) end)
                    pcall(function() status.bBusted = false end)
                end
            end
            local ga = restore.ga or param(self)
            if valid(ga) then
                local bustProp = who == "player" and "IsBustedPlayer" or "IsBustedBartender"
                pcall(function() ga[bustProp] = false end)
            end
        end
        M.consumeDrinkModifiers(who, restore.appliedIds)
    elseif not fromDrinkEvent then
        M.consumeDrinkModifiers(who)
    end
    if fromDrinkEvent then
        S.turnDrinkApplied[who] = true
    end
    clearDeferredModifiers(who)
end

local function unregisterCheerEventHooks()
    local un = rawget(_G, "UnregisterHook")
    if type(un) == "function" then
        for _, id in ipairs(S.cheerEventHookIds) do
            if id ~= nil and id ~= 0 then pcall(un, id) end
        end
    end
    S.cheerEventHookIds = {}
end

local function recordHookIds(preId, postId)
    if preId ~= nil and preId ~= 0 then
        S.cheerEventHookIds[#S.cheerEventHookIds + 1] = preId
    end
    if postId ~= nil and postId ~= 0 and postId ~= preId then
        S.cheerEventHookIds[#S.cheerEventHookIds + 1] = postId
    end
end

function ensureCheerHooks(forceRefresh)
    if forceRefresh then
        unregisterCheerEventHooks()
        S.cheerHooked = false
    end
    if S.cheerHooked then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return false end

    local okSGB, sgbPre, sgbPost = pcall(reg, PATHS.selectedGlassBothActivate,
        function()
            recordCheerClassAddrs()
            S.turnDrinkApplied.player = false
            S.turnDrinkApplied.fam = false
            restorePendingDrink("player")
            restorePendingDrink("fam")
            pcall(cheerDrinkPre, nil, "player")
            pcall(cheerDrinkPre, nil, "fam")
        end,
        function()
            pcall(cheerDrinkPre, nil, "player")
            pcall(cheerDrinkPre, nil, "fam")
        end)
    if okSGB then
        recordHookIds(sgbPre, sgbPost)
        S.cheerClassAddrs.selectedGlassBothActivate = classAddrOf(PATHS.selectedGlassBothActivate)
    end

    local okCA, caPre, caPost = pcall(reg, PATHS.cheerActivate,
        function(self)
            recordCheerClassAddrs()
            pcall(cheerDrinkPre, self, "player")
            pcall(cheerDrinkPre, self, "fam")
        end,
        nil)
    if okCA then
        recordHookIds(caPre, caPost)
        S.cheerClassAddrs.cheerActivate = classAddrOf(PATHS.cheerActivate)
    end

    local okCE, cePre, cePost = pcall(reg, PATHS.cheerEnd,
        nil,
        function()
            restorePendingDrink("player")
            restorePendingDrink("fam")
            S.turnDrinkApplied.player = false
            S.turnDrinkApplied.fam = false
        end)
    if okCE then
        recordHookIds(cePre, cePost)
    end

    local okP, pPre, pPost = pcall(reg, PATHS.applyDrinkPlayer,
        function(self)
            S.inApplyDrink.player = true
            pcall(cheerDrinkPre, self, "player")
        end,
        function(self)
            pcall(cheerDrinkPost, self, "player")
            S.inApplyDrink.player = false
        end)
    if okP then recordHookIds(pPre, pPost) end

    local okF, fPre, fPost = pcall(reg, PATHS.applyDrinkBartender,
        function(self)
            S.inApplyDrink.fam = true
            pcall(cheerDrinkPre, self, "fam")
        end,
        function(self)
            pcall(cheerDrinkPost, self, "fam")
            S.inApplyDrink.fam = false
        end)
    if okF then recordHookIds(fPre, fPost) end

    if okSGB and okCA and okP and okF then
        S.cheerHooked = true
        return true
    end
    return false
end

local function scheduleCheerRetry(attempt)
    if S.cheerHooked or S.cheerScheduled or attempt > 120 then return end
    local delay = rawget(_G, "ExecuteWithDelay")
    if type(delay) ~= "function" then return end
    S.cheerScheduled = true
    delay(500, function()
        local onGame = rawget(_G, "ExecuteInGameThread")
        local function run()
            S.cheerScheduled = false
            if not ensureCheerHooks() then scheduleCheerRetry(attempt + 1) end
        end
        if type(onGame) == "function" then onGame(run) else run() end
    end)
end

local function ensureLifecycleHook()
    if S.lifecycleHooked then return end
    S.lifecycleHooked = true
    local okL, lifecycle = pcall(require, "api.lifecycle")
    if okL and type(lifecycle) == "table" and type(lifecycle.on) == "function" then
        pcall(lifecycle.on, "runReset", function() M.expireModifiers("runReset") end)
    end
end

function M._installModifierHooks(Mod)
    M._installHook(Mod)
    ensureLifecycleHook()
    if not S.phaseDrinkHooked and Mod and type(Mod.game) == "table" and type(Mod.game.on) == "function" then
        S.phaseDrinkHooked = true
        pcall(Mod.game.on, "phase", function(phase)
            if phase == "SelectGlassPlayer" or phase == "SelectGlassBartender" or phase == "PlayDrinkToBoard" then
                S.turnDrinkApplied.player = false
                S.turnDrinkApplied.fam = false
            elseif phase == "SelectedGlassBoth" then
                pcall(cheerDrinkPre, nil, "player")
                pcall(cheerDrinkPre, nil, "fam")
            end
        end)
        pcall(Mod.game.on, "drink", function(ev)
            if type(ev) == "table" and (ev.who == "player" or ev.who == "fam") then
                pcall(cheerDrinkPost, nil, ev.who, true)
            end
        end)
    end
    if not S.modifierPollActive and Mod and type(Mod.timer) == "table" and type(Mod.timer.every) == "function"
        and type(Mod.game) == "table" and type(Mod.game.phase) == "function" then
        S.modifierPollActive = true
        local timerHandle
        timerHandle = Mod.timer.every(100, function()
            if #S.modifiers == 0 then
                S.modifierPollActive = false
                if timerHandle and type(timerHandle.cancel) == "function" then pcall(timerHandle.cancel, timerHandle) end
                return
            end
            local ok, phase = pcall(Mod.game.phase)
            if ok and phase == "SelectedGlassBoth" then
                pcall(cheerDrinkPre, nil, "player")
                pcall(cheerDrinkPre, nil, "fam")
            end
        end)
    end
    if not ensureCheerHooks() then scheduleCheerRetry(0) end
end

function M.addModifier(opts, modInfo, Mod)
    if modInfo and modInfo.enabled == false then return nil, "mod is disabled" end
    if type(opts) ~= "table" then return nil, "nextDrinkModifier: options must be a table" end
    local target = VALID_TARGETS[opts.target]
    if not target then
        return nil, "nextDrinkModifier: target must be 'player', 'fam', or 'both'"
    end
    if opts.addAbv ~= nil and not isFiniteNumber(opts.addAbv) then
        return nil, "nextDrinkModifier: addAbv must be a finite number"
    end
    if opts.multAbv ~= nil and not isFiniteNumber(opts.multAbv) then
        return nil, "nextDrinkModifier: multAbv must be a finite number"
    end
    if opts.capAbv ~= nil and not isFiniteNumber(opts.capAbv) then
        return nil, "nextDrinkModifier: capAbv must be a finite number"
    end
    if opts.preventPuke ~= nil and type(opts.preventPuke) ~= "boolean" then
        return nil, "nextDrinkModifier: preventPuke must be a boolean"
    end
    if opts.addAbv == nil and opts.multAbv == nil and opts.capAbv == nil and opts.preventPuke ~= true then
        return nil, "nextDrinkModifier: specify at least one of addAbv, multAbv, capAbv, or preventPuke"
    end
    local expires = opts.expires == nil and "drink" or opts.expires
    if not VALID_EXPIRES[expires] then
        return nil, "nextDrinkModifier: expires must be 'drink', 'turn', or 'battle'"
    end
    local uses = opts.uses == nil and 1 or opts.uses
    if opts.uses ~= nil then
        if expires ~= "drink" then
            return nil, "nextDrinkModifier: uses is only supported when expires == 'drink'"
        end
        if not (isInt(uses) and uses >= 1) then
            return nil, "nextDrinkModifier: uses must be a positive integer"
        end
    end

    local entry = {
        id = S.nextModifierId,
        modId = modInfo and modInfo.id or "unknown",
        target = target,
        addAbv = opts.addAbv,
        multAbv = opts.multAbv,
        capAbv = opts.capAbv,
        preventPuke = opts.preventPuke == true,
        expires = expires,
        remaining = {
            player = (target == "player" or target == "both") and uses or 0,
            fam = (target == "fam" or target == "both") and uses or 0,
        },
        active = true,
    }
    local deferPlayer = (target == "player" or target == "both") and S.inApplyDrink.player == true
    local deferFam = (target == "fam" or target == "both") and S.inApplyDrink.fam == true
    if deferPlayer or deferFam then
        entry.deferUntilAfterApply = {
            player = deferPlayer or nil,
            fam = deferFam or nil,
        }
    end
    S.nextModifierId = S.nextModifierId + 1
    S.modifiers[#S.modifiers + 1] = entry

    local function cancel()
        if not entry.active then return false end
        entry.active = false
        pruneInactiveModifiers()
        return true
    end

    if modInfo then
        ownership.defer(modInfo, "nextDrinkModifier " .. entry.id, function()
            cancel()
        end)
    end
    M._installModifierHooks(Mod)

    return {
        id = entry.id,
        cancel = cancel,
        isActive = function() return entry.active == true end,
    }, nil
end

-----------------------------------------------------------------------------------------------
-- hidden ABV widgets
-----------------------------------------------------------------------------------------------
function M.normalizeHiddenTarget(target)
    if target == nil or target == false then return nil end
    if target == true then return true end
    if isInt(target) and target > 0 then return { [target] = true } end
    if type(target) ~= "table" then
        return nil, "hideAbv target must be true, false, a drink id, or a list of drink ids"
    end
    local out = {}
    local count = 0
    for _, v in ipairs(target) do
        if not (isInt(v) and v > 0) then
            return nil, "hideAbv id list entries must be positive integers"
        end
        out[v] = true
        count = count + 1
    end
    if count == 0 then
        for k, v in pairs(target) do
            if isInt(k) and k > 0 and v then
                out[k] = true
                count = count + 1
            end
        end
    end
    if count == 0 then return nil end
    return out
end

local function eachArrayItem(arr, fn)
    if arr == nil then return end
    if type(arr) == "table" then
        for _, item in ipairs(arr) do fn(item) end
        return
    end
    local okEach = pcall(function()
        arr:ForEach(function(_, elem)
            local obj = elem
            if type(elem) == "userdata" and type(elem.get) == "function" then
                local okG, v = pcall(function() return elem:get() end)
                if okG then obj = v end
            end
            fn(obj)
        end)
    end)
    if not okEach then
        pcall(function()
            for i = 1, #arr do fn(arr[i]) end
        end)
    end
end

local function widgetDrinkId(widget)
    if not valid(widget) then return nil end
    local ok, data = pcall(function()
        return widget["Current DrinkData"] or widget.CurrentDrinkData
    end)
    if not (ok and valid(data)) then return nil end
    for _, field in ipairs({ "Id", "DrinkID", "ID" }) do
        local okId, v = pcall(function() return data[field] end)
        if okId and isInt(v) then return v end
    end
    return nil
end

local function setWidgetElemHidden(el, hide, savedMap)
    if not valid(el) then return end
    if hide then
        if savedMap[el] == nil then
            local okV, cur = pcall(function() return el:GetVisibility() end)
            savedMap[el] = okV and cur or 0
        end
        pcall(function() el:SetVisibility(1) end)
    elseif savedMap[el] ~= nil then
        local prev = savedMap[el]
        savedMap[el] = nil
        pcall(function() el:SetVisibility(prev) end)
    end
end

function M.applyHideAbvToWidget(widget, hidden, savedMap)
    if not valid(widget) then return false end
    savedMap = savedMap or S.savedAbvVis
    local hide = false
    if hidden == true then
        hide = true
    elseif type(hidden) == "table" then
        local did = widgetDrinkId(widget)
        hide = did ~= nil and hidden[did] == true
    end
    local okImg, img = pcall(function() return widget.Image_67 end)
    if okImg and img ~= nil then
        setWidgetElemHidden(img, hide, savedMap)
    end
    local okPts, pts = pcall(function() return widget.Points end)
    if okPts and pts ~= nil then
        eachArrayItem(pts, function(pt) setWidgetElemHidden(pt, hide, savedMap) end)
    end
    return hide
end

local function effectiveHideAbvTarget()
    local merged
    for _, entry in pairs(S.hideAbvTokens) do
        if entry.active and entry.target ~= nil then
            if entry.target == true then return true end
            if type(entry.target) == "table" then
                merged = merged or {}
                for k, v in pairs(entry.target) do
                    if v then merged[k] = true end
                end
            end
        end
    end
    return merged
end

function M._refreshHideAbv(widgetsOverride)
    local hidden = effectiveHideAbvTarget()
    local widgets = widgetsOverride or findAll("WB_MainGame_Board_Drink_C")
    for _, w in ipairs(widgets or {}) do
        M.applyHideAbvToWidget(w, hidden, S.savedAbvVis)
    end
end

function M._installHideAbvHook(Mod)
    if S.hideAbvHooked then return end
    if type(Mod) ~= "table" or type(Mod.hook) ~= "function" then return end
    S.hideAbvHooked = true
    pcall(Mod.hook, "/Game/Bacchus/Art/UI/MainGame/Board/WB_MainGame_Board_Drink.WB_MainGame_Board_Drink_C:Change DrinkData", {
        post = function(self)
            if next(S.hideAbvTokens) ~= nil then
                M.applyHideAbvToWidget(self, effectiveHideAbvTarget(), S.savedAbvVis)
            end
        end,
    })
    pcall(Mod.hook, "/Game/Bacchus/Art/UI/MainGame/Board/WB_MainGame_Board_Drink.WB_MainGame_Board_Drink_C:Reset", {
        post = function(self)
            if next(S.hideAbvTokens) ~= nil then
                M.applyHideAbvToWidget(self, effectiveHideAbvTarget(), S.savedAbvVis)
            end
        end,
    })
end

-----------------------------------------------------------------------------------------------
-- per-mod facade
-----------------------------------------------------------------------------------------------
function M.forMod(modInfo, api, Mod)
    local id = modInfo and modInfo.id or "?"
    local base = Mod and Mod.game or nil
    -- Snapshots: the loader merges this module's tables over Mod.game.drinks / Mod.game.rules in place, so the
    -- originals must be copied or d.add -> baseDrinks.add would call itself.
    local function snapshot(t)
        if type(t) ~= "table" then return nil end
        local o = {}
        for k, v in pairs(t) do o[k] = v end
        return o
    end
    local baseDrinks = snapshot(base and base.drinks)
    local baseRules = snapshot(base and base.rules)
    local gameDefs = require("api.game_defs")
    local souls = require("api.game_souls")
    local unbind = {}

    local function fail(fmt, ...)
        local msg = string.format(fmt, ...)
        log.mod(id, "[drinks] %s", msg)
        return false, msg
    end

    local function lang()
        return M.currentLanguage(Mod)
    end

    local function mergeExtra(drinkId, extra, replace)
        local cur = {}
        local previous = S.extras[drinkId]
        if not replace and previous and previous.owner == modInfo then
            for k, v in pairs(previous) do cur[k] = v end
        end
        for k, v in pairs(extra) do
            if k == "staticAlcohol" then
                cur.dynamicAlcohol = nil
            elseif k == "cards" and type(cur.cards) == "table" then
                local merged = copy(cur.cards)
                for cid, weight in pairs(v) do merged[cid] = weight end
                cur.cards = merged
            else
                cur[k] = v
            end
        end
        cur.owner, cur.undo, cur.applied = modInfo, {}, {}
        ownership.patch(cur.undo, extraDefinitions, drinkId, function() return previous end,
            function(v) S.extras[drinkId] = v end, cur)
        ownership.defer(modInfo, "drink extras " .. drinkId, function()
            local ok, err = ownership.drain(cur.undo)
            local current = S.extras[drinkId]
            S.lastAlcohol[drinkId] = current and current.lastAlcohol or nil
            return ok, err
        end)
        return cur
    end

    local function applyById(drinkId)
        local extra = S.extras[drinkId]
        if not extra then return true end
        local ctx = M.readContext(nil)
        applyEntry(drinkId, extra, ctx)
        return true
    end

    local d = {}

    -- Per-drink `reaction` keys -> Mod.dialogue: one key of the list is spoken when this drink is drunk.
    -- Mod.dialogue is looked up at call time (it is built after this module); a missing dialogue API is a no-op.
    local reactionOff = {}
    local function wireReaction(drinkId, list)
        if reactionOff[drinkId] then pcall(reactionOff[drinkId]); reactionOff[drinkId] = nil end
        local dlg = Mod and Mod.dialogue
        if not (list and #list > 0 and type(dlg) == "table"
                and type(dlg.pool) == "function" and type(dlg.react) == "function") then return end
        local okP, picker = pcall(dlg.pool, copyList(list))
        if not (okP and picker) then return end
        local okR, off = pcall(dlg.react, "drink", function(ctx)
            local drunk = ctx and ctx.drinks
            for _, di in ipairs(type(drunk) == "table" and drunk or {}) do
                if type(di) == "table" and di.id == drinkId then return picker(ctx) end
            end
        end)
        if okR and type(off) == "function" then reactionOff[drinkId] = off end
    end

    -- Per-drink `onConsumed(ctx)`: runs when this drink is drunk (ctx.who "player"|"fam"). The generic
    -- "drink" game event fires before the drink is applied; one subscription per drink id.
    local consumedOff = {}
    local function wireConsumed(drinkId, fn)
        if consumedOff[drinkId] then pcall(consumedOff[drinkId]); consumedOff[drinkId] = nil end
        local game = Mod and Mod.game
        if not (type(fn) == "function" and type(game) == "table" and type(game.on) == "function") then return end
        local okOn, off = pcall(game.on, "drink", function(ev)
            for _, di in ipairs(type(ev) == "table" and type(ev.drinks) == "table" and ev.drinks or {}) do
                if type(di) == "table" and di.id == drinkId then
                    local ctx = { id = drinkId, who = ev.who, drink = di, drinks = ev.drinks }
                    local okC, cerr = pcall(fn, ctx)
                    if not okC then warnOnce("consumed:" .. tostring(drinkId), "drink %s onConsumed failed: %s", tostring(drinkId), tostring(cerr)) end
                end
            end
        end)
        if okOn then consumedOff[drinkId] = type(off) == "function" and off or true end
    end

    function d.add(def)
        if not baseDrinks then return fail("Mod.game unavailable") end
        local core, extra, err = M.splitDrink(def, { Mod = Mod, lang = lang() })
        if not core then return fail("drinks.add: %s", err) end
        local ok, e = baseDrinks.add(core)
        if not ok then return ok, e end
        local detach = souls._registerDrink(modInfo, baseDrinks, core.id, extra.unlockedBySoul)
        unbind[core.id] = detach
        ownership.defer(modInfo, "drink soul link " .. core.id, function()
            if unbind[core.id] == detach then unbind[core.id] = nil; return detach() end
        end)
        -- A re-add replaces the definition and its extras.
        mergeExtra(core.id, extra, true)
        applyById(core.id)
        wireReaction(core.id, extra.reaction)
        wireConsumed(core.id, extra.onConsumed)
        M._installHook(Mod)
        return true
    end

    function d.addFromFile(rel)
        local data, err = base.loadData(rel or "drinks.json")
        if not data then return fail("drinks.addFromFile: %s", err) end
        local list, lerr = gameDefs.entriesFromJson(data, "drinks")
        if not list then return fail("drinks.addFromFile: %s", lerr) end
        local n = 0
        for i, def in ipairs(list) do
            local ok = d.add(def)
            if ok then n = n + 1 else log.mod(id, "drinks entry #%d skipped", i) end
        end
        return n
    end

    function d.modify(drinkId, patch)
        if modInfo.enabled == false then return false, "mod is disabled" end
        if not baseDrinks then return fail("Mod.game unavailable") end
        local core, extra, err = M.splitDrink(patch, { Mod = Mod, lang = lang(), patch = true })
        if not core then return fail("drinks.modify: %s", err) end
        if next(core) == nil then
            if next(extra) == nil then
                return baseDrinks.modify(drinkId, patch) -- gives the original validation error
            end
            mergeExtra(drinkId, extra)
            applyById(drinkId)
            if extra.reaction then wireReaction(drinkId, extra.reaction) end
            if extra.onConsumed then wireConsumed(drinkId, extra.onConsumed) end
            M._installHook(Mod)
            return true
        end
        local ok, e = baseDrinks.modify(drinkId, core)
        if not ok then return ok, e end
        if next(extra) then
            mergeExtra(drinkId, extra)
            applyById(drinkId)
            if extra.reaction then wireReaction(drinkId, extra.reaction) end
            if extra.onConsumed then wireConsumed(drinkId, extra.onConsumed) end
        end
        M._installHook(Mod)
        return true
    end

    local function mergeInfo(info, drinkId)
        if not info then return nil end
        local extra = S.extras[drinkId]
        if extra then
            if extra.pool then info.pool = extra.pool end
            if extra.unlockedBySoul then info.unlockedBySoul = extra.unlockedBySoul end
            if extra.cards then
                info.cards = M.resolveCards(extra.cards)
                info.cardOverrides = copy(extra.cards)
            end
            if extra.reaction then info.reaction = copyList(extra.reaction) end
            if extra.dynamicAlcohol then info.alcoholDynamic = true end
            if extra.nameByLang then info.nameByLang = copy(extra.nameByLang) end
            if extra.descriptionByLang then info.descriptionByLang = copy(extra.descriptionByLang) end
            if extra.lastAlcohol ~= nil then info.alcohol = extra.lastAlcohol end
        end
        return info
    end

    function d.get(drinkId)
        if not baseDrinks then return nil end
        return mergeInfo(baseDrinks.get(drinkId), drinkId)
    end

    function d.list()
        if not baseDrinks then return {} end
        local out = baseDrinks.list() or {}
        for i, info in ipairs(out) do
            if type(info) == "table" and info.id then mergeInfo(info, info.id) end
        end
        return out
    end

    if baseDrinks then
        d.unlock = function(drinkId) return baseDrinks.unlock(drinkId) end
    end

    -- Ids of the last lineup seen (may be empty before the first battle / if the property is unknown).
    function d.lineup()
        return copyList(S.lastLineup)
    end

    -- Re-applies dynamic ABV/card weights now (e.g. after modifying a drink outside a turn).
    function d.refresh(drinkId)
        if drinkId ~= nil then return applyById(drinkId) end
        local ctx = M.readContext(nil)
        for did, extra in pairs(S.extras) do pcall(applyEntry, did, extra, ctx) end
        return true
    end

    -- Diagnostic dump for a live probe: which candidate properties exist and what they contain.
    function d.probe(drinkId)
        if drinkId == nil then
            local out = M.probeStation()
            out.drinks = {}
            out.rules = M.probeRules()
            out.lineup = d.lineup()
            for id2 in pairs(S.extras) do out.drinks[#out.drinks + 1] = id2 end
            table.sort(out.drinks)
            return out
        end
        return M.probeDrink(drinkId)
    end

    local r = {}
    function r.set(name, value)
        if modInfo.enabled == false then return false, "mod is disabled" end
        if RULE_FIELDS[name] then
            local ok, err = setExtRule(name, value, modInfo)
            if ok then
                local mg = findFirst(PATHS.stationClass)
                if mg then pcall(applyStoredRules) end
                return true
            end
            return fail("rules.set: %s", err)
        end
        if not baseRules then return fail("Mod.game unavailable") end
        return baseRules.set(name, value)
    end
    function r.get(name)
        if RULE_FIELDS[name] then return getExtRule(name) end
        if not baseRules then return nil, "Mod.game unavailable" end
        return baseRules.get(name)
    end
    function r.probe() return M.probeRules() end
    function r.names()
        local out = baseRules and baseRules.names and baseRules.names() or {}
        out = copyList(out)
        local seen = {}
        for _, n in ipairs(out) do seen[n] = true end
        for name in pairs(RULE_FIELDS) do
            if not seen[name] then out[#out + 1] = name end
        end
        table.sort(out)
        return out
    end
    if baseRules and baseRules.clear then
        r.clear = function(name) return baseRules.clear(name) end
    end

    -- The SetupDrinkDeck hook is installed lazily (first extended drink, rule value or "lineup" subscription),
    -- so mods that do not use these features never pay for it.
    local baseOn = base and base.on
    if type(baseOn) == "function" then
        base.on = function(name, ...)
            if name == "lineup" then M._installHook(Mod) end
            return baseOn(name, ...)
        end
    end

    function d.nextModifier(opts)
        return M.addModifier(opts, modInfo, Mod)
    end

    function d.hideAbv(target, _opts)
        if modInfo.enabled == false then return nil, "mod is disabled" end
        local norm, err = M.normalizeHiddenTarget(target)
        if err then return nil, err end
        M._installHideAbvHook(Mod)
        local tokId = S.nextHideAbvId
        S.nextHideAbvId = tokId + 1
        local entry = { id = tokId, modId = id, target = norm, active = true }
        S.hideAbvTokens[tokId] = entry
        M._refreshHideAbv()

        local token = {}
        function token:set(newTarget)
            if not entry.active then return false, "token cleared" end
            local n2, err2 = M.normalizeHiddenTarget(newTarget)
            if err2 then return false, err2 end
            entry.target = n2
            M._refreshHideAbv()
            return true
        end
        function token:clear()
            if not entry.active then return false end
            entry.active = false
            S.hideAbvTokens[tokId] = nil
            M._refreshHideAbv()
            return true
        end
        function token:active()
            return entry.active == true
        end
        ownership.defer(modInfo, "drinks.hideAbv", function() token:clear() end)
        return token
    end

    return {
        drinks = d,
        rules = r,
        addDrink = d.add,
        nextDrinkModifier = d.nextModifier,
    }
end

-- Diagnostics: re-applies every extended drink now and returns what each lookup found.
function M._applyAll()
    local out = {}
    local ctx = M.readContext()
    for id, extra in pairs(S.extras) do
        local objs = #drinkObjects(id)
        local ok, res = pcall(applyEntry, id, extra, ctx)
        out[#out + 1] = ("%s objs=%d ok=%s res=%s abv=%s"):format(tostring(id), objs, tostring(ok), tostring(res), tostring(extra.lastAlcohol))
    end
    return out
end

-- Tests only: clears module state so each test case starts from a clean slate.
function M._reset()
    S.extras = {}
    S.lastLineup = {}
    S.lastContext = nil
    S.lastAlcohol = {}
    S.rerollHooked, S.rerollScheduled = false, false
    S.ruleValues = {}
    S.warned = {}
    S.gameBus = nil
    S.hook = { state = "idle", attempts = 0, scheduled = false, lastError = nil }
    S.lineupThisCall = false
    S.modifiers = {}
    S.nextModifierId = 1
    S.cheerHooked, S.cheerScheduled = false, false
    S.cheerEventHookIds = {}
    S.cheerClassAddrs = {}
    S.gameStartHooked = false
    S.rerollHookIds = {}
    S.inApplyDrink = { player = false, fam = false }
    S.turnDrinkApplied = { player = false, fam = false }
    S.phaseDrinkHooked = false
    S.modifierPollActive = false
    S.pendingDrinkRestore = { player = nil, fam = nil }
    S.lifecycleHooked = false
    S.hideAbvTokens = {}
    S.nextHideAbvId = 1
    S.savedAbvVis = {}
    S.hideAbvHooked = false
end

return M
