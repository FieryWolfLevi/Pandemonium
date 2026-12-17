-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_defs: validation + normalisation of data-driven definitions (drinks, tricks, rules).
-- Pure Lua (unit tested). The in-game side lives in api.game.
local M = {}

M.MIN_CUSTOM_ID = 1000
M.MAX_CUSTOM_ID = 99999

local function isInt(v) return type(v) == "number" and v == math.floor(v) end
local function str(v, max) return type(v) == "string" and #v > 0 and #v <= (max or 512) end

-- Rule table: friendly name -> property on UBCS_MainGameRuleDataAsset (or a runtime multiplier on the live subsystem).
-- kind: int | float | bool | "hard" (field of the HardModifiers struct) | "state" (field of UBCS_MainGameSubsystem)
M.RULES = {
    initialCoins            = { prop = "InitialCoins", kind = "int", min = 0, max = 9999 },
    challengeInitialCoins   = { prop = "ChallengeInitialCoins", kind = "int", min = 0, max = 9999 },
    maxCoins                = { prop = "MaxCoins", kind = "int", min = 1, max = 99999 },
    handDiscardCoinPerCard  = { prop = "HandDiscardCoinPerCard", kind = "int", min = 0, max = 9999 },
    overkillAlcoholMargin   = { prop = "OverkillAlcoholMargin", kind = "int", min = 0, max = 999 },
    overkillCoinPerAlcohol  = { prop = "OverkillCoinPerAlcohol", kind = "int", min = 0, max = 9999 },
    initialAlcoholMax       = { prop = "InitialAlcoholMax", kind = "int", min = 1, max = 999 },
    maxAlcoholMax           = { prop = "MaxAlcoholMax", kind = "int", min = 1, max = 999 },
    initialTrickCount       = { prop = "InitialCurrentSkillItemCount", kind = "int", min = 0, max = 20 },
    famRuleGaugeMax         = { prop = "FamRuleGaugeMax", kind = "int", min = 1, max = 99 },
    specialDrinkRatePerKind = { prop = "SpecialDrinkRatePerKind", kind = "int", min = 0, max = 100 },
    weakSpecialDrinkWeight  = { prop = "WeakSpecialDrinkWeight", kind = "int", min = 0, max = 1000 },
    strongSpecialDrinkWeight = { prop = "StrongSpecialDrinkWeight", kind = "int", min = 0, max = 1000 },
    baseDrinkMinRate        = { prop = "BaseDrinkMinRate", kind = "int", min = 0, max = 100 },
    rabbitAppearChance      = { prop = "RabbitAppearChance", kind = "float", min = 0, max = 1 },
    coinRabbitChance        = { prop = "CoinRabbitChance", kind = "float", min = 0, max = 1 },
    tripDeathChance         = { prop = "TripDeathChance", kind = "float", min = 0, max = 1 },
    maxSearchAvailableCount = { prop = "MaxSearchAvailableCount", kind = "int", min = 0, max = 99 },
    selfDestructUseCount    = { prop = "SelfDestructUseCount", kind = "int", min = 1, max = 99 },
    -- hard difficulty multipliers (struct FBCS_DifficultyModifiers)
    hardSpecialDrinkRate    = { prop = "SpecialDrinkRateMultiplier", kind = "hard", min = 0, max = 100 },
    hardRerollCost          = { prop = "DrinkRerollCostMultiplier", kind = "hard", min = 0, max = 100 },
    hardFamRuleChangeCost   = { prop = "FamRuleChangeCostMultiplier", kind = "hard", min = 0, max = 100 },
    hardTrickUseCost        = { prop = "TrickUseCoinCostMultiplier", kind = "hard", min = 0, max = 100 },
    hardSoulCost            = { prop = "SoulCostMultiplier", kind = "hard", min = 0, max = 100 },
    hardXP                  = { prop = "XPMultiplier", kind = "hard", min = 0, max = 100 },
    hardFamAlcoholMax       = { prop = "FamAlcoholMaxMultiplier", kind = "hard", min = 0.1, max = 100 },
    -- live battle multipliers (re-applied at the start of every battle)
    coinGainMultiplier      = { prop = "CoinGainedMultiplier", kind = "state", min = 0, max = 100 },
    coinCostMultiplier      = { prop = "CoinUsedMultiplier", kind = "state", min = 0, max = 100 },
    famCoinGainMultiplier   = { prop = "FamCoinGainedMultiplier", kind = "state", min = 0, max = 100 },
}

function M.ruleNames()
    local out = {}
    for k in pairs(M.RULES) do out[#out + 1] = k end
    table.sort(out)
    return out
end

-- Returns the coerced value, or nil, err.
function M.checkRule(name, value)
    local r = M.RULES[name]
    if not r then return nil, "unknown rule '" .. tostring(name) .. "'" end
    if type(value) ~= "number" then return nil, "rule '" .. name .. "' expects a number" end
    if value ~= value then return nil, "rule '" .. name .. "' is NaN" end
    if value < r.min then value = r.min elseif value > r.max then value = r.max end
    if r.kind == "int" then value = math.floor(value + 0.5) end
    return value
end

local function checkId(def, what)
    if not isInt(def.id) then return "id must be an integer" end
    if def.id < M.MIN_CUSTOM_ID or def.id > M.MAX_CUSTOM_ID then
        return string.format("id %s out of range %d..%d (ids below %d belong to the game)", tostring(def.id), M.MIN_CUSTOM_ID, M.MAX_CUSTOM_ID, M.MIN_CUSTOM_ID)
    end
    return nil
end

local function copyKnown(def, allowed)
    local out = {}
    for k, v in pairs(def) do
        if allowed[k] then out[k] = v end
    end
    return out
end

local DRINK_KEYS = { id = 1, name = 1, description = 1, template = 1, alcohol = 1, tp = 1, special = 1,
    onlyByTransform = 1, followsBartender = 1, ignorePerGlassEffects = 1, icon = 1, unlock = 1, onConsumed = 1 }
local DRINK_MODIFY_KEYS = { name = 1, description = 1, alcohol = 1, tp = 1, special = 1, onlyByTransform = 1,
    followsBartender = 1, ignorePerGlassEffects = 1, icon = 1 }

local function checkDrinkFields(d, requireAll)
    if d.name ~= nil and not str(d.name, 64) then return "name must be a non-empty string (max 64)" end
    if d.description ~= nil and type(d.description) ~= "string" then return "description must be a string" end
    if d.alcohol ~= nil and not (isInt(d.alcohol) and d.alcohol >= -99 and d.alcohol <= 99) then return "alcohol must be an integer -99..99" end
    if d.tp ~= nil and not (isInt(d.tp) and d.tp >= 0 and d.tp <= 99) then return "tp must be an integer 0..99" end
    for _, k in ipairs({ "special", "onlyByTransform", "followsBartender", "ignorePerGlassEffects", "unlock" }) do
        if d[k] ~= nil and type(d[k]) ~= "boolean" then return k .. " must be true/false" end
    end
    if d.icon ~= nil and not str(d.icon, 260) then return "icon must be a relative file path" end
    return nil
end

-- Returns a clean copy with defaults filled, or nil, err.
function M.normalizeDrink(def)
    if type(def) ~= "table" then return nil, "drink definition must be an object" end
    local err = checkId(def, "drink")
    if err then return nil, err end
    if not str(def.name, 64) then return nil, "name must be a non-empty string (max 64)" end
    err = checkDrinkFields(def)
    if err then return nil, err end
    if def.onConsumed ~= nil and type(def.onConsumed) ~= "function" then return nil, "onConsumed must be a function" end
    if def.onConsume ~= nil and type(def.onConsume) ~= "function" then return nil, "onConsume must be a function" end
    if def.onConsumed ~= nil and def.onConsume ~= nil then return nil, "specify either onConsume or onConsumed, not both" end
    local d = copyKnown(def, DRINK_KEYS)
    if d.alcohol == nil and def.abv ~= nil then d.alcohol = def.abv end
    if d.alcohol == nil then d.alcohol = 5 end
    if d.tp == nil then d.tp = 1 end
    if d.template == nil then d.template = (d.alcohol >= 3) and 20 or 10 end
    if not isInt(d.template) then return nil, "template must be a drink id" end
    if d.unlock == nil then d.unlock = true end
    if d.description == nil then d.description = "" end
    return d
end

function M.normalizeDrinkPatch(patch)
    if type(patch) ~= "table" then return nil, "patch must be an object" end
    local err = checkDrinkFields(patch)
    if err then return nil, err end
    local p = copyKnown(patch, DRINK_MODIFY_KEYS)
    if next(p) == nil then return nil, "patch has no known fields (" .. table.concat(M.keys(DRINK_MODIFY_KEYS), ", ") .. ")" end
    return p
end

local TRICK_KEYS = { id = 1, name = 1, description = 1, template = 1, drawRate = 1, requiredAlcohol = 1, special = 1,
    params = 1, rankParams = 1, icon = 1, rankArt = 1, background = 1, fallback = 1, unlock = 1, neutralize = 1 }
local TRICK_MODIFY_KEYS = { name = 1, description = 1, drawRate = 1, requiredAlcohol = 1, params = 1, rankParams = 1,
    icon = 1, rankArt = 1, background = 1, fallback = 1 }
-- effect properties a definition may set (all are plain numbers on the game's BP_SkillEffect_* classes)
M.EFFECT_PARAMS = { Value = 1, Multiply = 1, RandomPercent = 1, AlcoholMultiplier = 1, Multiplier = 1 }

local function checkParams(p, label)
    if type(p) ~= "table" then return label .. " must be an object" end
    for k, v in pairs(p) do
        if not M.EFFECT_PARAMS[k] then return label .. ": unknown effect parameter '" .. tostring(k) .. "' (allowed: " .. table.concat(M.keys(M.EFFECT_PARAMS), ", ") .. ")" end
        if type(v) ~= "number" then return label .. "." .. k .. " must be a number" end
    end
    return nil
end

local function checkTrickFields(t)
    if t.name ~= nil and not str(t.name, 64) then return "name must be a non-empty string (max 64)" end
    if t.description ~= nil then
        if type(t.description) == "table" then
            if #t.description < 1 or #t.description > 4 then return "description list needs 1-4 entries (one per rank)" end
            for _, s in ipairs(t.description) do if type(s) ~= "string" then return "description entries must be strings" end end
        elseif type(t.description) ~= "string" then return "description must be a string or a list of strings" end
    end
    if t.drawRate ~= nil and not (isInt(t.drawRate) and t.drawRate >= 0 and t.drawRate <= 1000) then return "drawRate must be an integer 0..1000" end
    if t.requiredAlcohol ~= nil then
        if type(t.requiredAlcohol) == "table" then
            if #t.requiredAlcohol < 1 or #t.requiredAlcohol > 4 then return "requiredAlcohol list needs 1-4 entries" end
            for _, n in ipairs(t.requiredAlcohol) do if not isInt(n) then return "requiredAlcohol entries must be integers" end end
        elseif not isInt(t.requiredAlcohol) then return "requiredAlcohol must be an integer or a list of integers" end
    end
    if t.params ~= nil then
        local e = checkParams(t.params, "params")
        if e then return e end
    end
    if t.rankParams ~= nil then
        if type(t.rankParams) ~= "table" then return "rankParams must be an object keyed by rank (1-4)" end
        for rk, p in pairs(t.rankParams) do
            local n = tonumber(rk)
            if not (n and n >= 1 and n <= 4 and n == math.floor(n)) then return "rankParams keys must be 1..4" end
            local e = checkParams(p, "rankParams[" .. tostring(rk) .. "]")
            if e then return e end
        end
    end
    if t.icon ~= nil and not str(t.icon, 260) then return "icon must be a relative file path" end
    if t.background ~= nil and not str(t.background, 260) then return "background must be a relative file path" end
    if t.fallback ~= nil and not str(t.fallback, 260) then return "fallback must be a relative file path" end
    if t.rankArt ~= nil then
        if type(t.rankArt) ~= "table" then return "rankArt must be a list of file paths" end
        for r, p in pairs(t.rankArt) do
            local n = tonumber(r)
            if not (n and n >= 1 and n <= 4 and n == math.floor(n)) then return "rankArt keys must be 1..4" end
            if not str(p, 260) then return "rankArt[" .. tostring(r) .. "] must be a file path" end
        end
    end
    for _, k in ipairs({ "special", "unlock", "neutralize" }) do
        if t[k] ~= nil and type(t[k]) ~= "boolean" then return k .. " must be true/false" end
    end
    return nil
end

function M.normalizeTrick(def)
    if type(def) ~= "table" then return nil, "trick definition must be an object" end
    local err = checkId(def, "trick")
    if err then return nil, err end
    if not str(def.name, 64) then return nil, "name must be a non-empty string (max 64)" end
    err = checkTrickFields(def)
    if err then return nil, err end
    local t = copyKnown(def, TRICK_KEYS)
    if t.template == nil then t.template = 3 end
    if not isInt(t.template) then return nil, "template must be a trick id" end
    if t.unlock == nil then t.unlock = true end
    return t
end

function M.normalizeTrickPatch(patch)
    if type(patch) ~= "table" then return nil, "patch must be an object" end
    local err = checkTrickFields(patch)
    if err then return nil, err end
    local p = copyKnown(patch, TRICK_MODIFY_KEYS)
    if next(p) == nil then return nil, "patch has no known fields (" .. table.concat(M.keys(TRICK_MODIFY_KEYS), ", ") .. ")" end
    return p
end

function M.keys(t)
    local out = {}
    for k in pairs(t) do out[#out + 1] = k end
    table.sort(out)
    return out
end

-- Rank-wise description: string -> same for all ranks, list -> last entry repeats.
function M.descriptionForRank(desc, rank)
    if type(desc) == "string" then return desc end
    if type(desc) == "table" then return desc[rank] or desc[#desc] end
    return nil
end

function M.requiredAlcoholForRank(req, rank)
    if type(req) == "number" then return req end
    if type(req) == "table" then return req[rank] or req[#req] end
    return nil
end

-- Parses the text of a data file. Accepts {"<key>": [...]} or a bare array. Returns list, err.
function M.entriesFromJson(decoded, key)
    if type(decoded) ~= "table" then return nil, "data file must contain a JSON object or array" end
    local list = decoded[key]
    if list == nil and #decoded > 0 then list = decoded end
    if type(list) ~= "table" then return nil, "no \"" .. key .. "\" array found" end
    return list
end

return M
