local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.modes: Mod.modes, mod-local main-menu modes (99-Showdowns-style). Definitions are pure Lua
-- and fully offline. Launching a mode is experimental: the only known path is the 99 Showdowns
-- challenge flag (IsInChallengeMode), which has no verified setter.
local log = require("core.log")

local M = {}

-- The five "Change the Mood" rule sets (level 1..5 pools).
M.MOODS = {
    [1] = "Breezy",
    [2] = "Hellish",
    [3] = "Solemn",
    [4] = "Wild",
    [5] = "Challenging",
}

-- 99 Showdowns lets the player pay coins to skip ahead.
M.SKIP_TIPS = {
    { rounds = 5, coins = 400 },
    { rounds = 10, coins = 800 },
}

-- The built-in challenge mode, for reference/comparison.
M.VANILLA = {
    { id = "99", name = "99 Showdowns in Hell", rounds = 99, challenge = true },
}

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function normId(id)
    if type(id) == "number" then
        if id ~= math.floor(id) then return nil end
        id = tostring(id)
    end
    if type(id) ~= "string" then return nil end
    id = trim(id)
    if id == "" or #id > 64 then return nil end
    if id:find("[%z\1-\31/\\]") then return nil end
    return id
end

local function copy(v)
    if type(v) ~= "table" then return v end
    local o = {}
    for k, x in pairs(v) do o[k] = copy(x) end
    return o
end

local function normalizeRules(rules)
    if rules == nil then return nil end
    if type(rules) ~= "table" then return nil, "rules must be a table" end
    local out = {}
    local n = #rules
    if n > 0 then
        -- Array form: a list of rule names or ids, applied to the mode's level pool.
        local count = 0
        for k in pairs(rules) do
            if type(k) ~= "number" or k ~= math.floor(k) or k < 1 or k > n then
                return nil, "rules must be a list or a name -> value map, not both"
            end
            count = count + 1
        end
        if count ~= n then return nil, "rules list must not have holes" end
        for i = 1, n do
            local v = rules[i]
            if type(v) ~= "string" and type(v) ~= "number" then
                return nil, "rules[" .. i .. "] must be a rule name or id"
            end
            if type(v) == "string" and not v:match("%S") then
                return nil, "rules[" .. i .. "] must be a non-empty name"
            end
            out[i] = v
        end
        return out
    end
    -- Map form: rule name -> value, like Mod.game.rules.set.
    for k, v in pairs(rules) do
        if type(k) ~= "string" or k == "" then
            return nil, "rule names must be non-empty strings"
        end
        if type(v) ~= "number" and type(v) ~= "boolean" then
            return nil, "rule '" .. k .. "' must be a number or a boolean"
        end
        out[k] = v
    end
    return out
end

local function copyDef(d)
    return {
        id = d.id,
        name = d.name,
        rounds = d.rounds,
        level = d.level,
        rules = copy(d.rules),
        startCoins = d.startCoins,
        save = d.save,
        custom = true,
    }
end

-- Definitions are pure Lua; no timestamps are stored, so there is no now() option.
function M.forMod(m, api, Mod)
    local modId = m.id
    local defs, order = {}, {}
    local t = {
        moods = copy(M.MOODS),
        skipTips = copy(M.SKIP_TIPS),
        vanilla = copy(M.VANILLA),
    }
    local warnedLaunch = false

    local function logWarn(fmt, ...) log.modWarn(modId, "[modes] " .. fmt, ...) end

    -- add{ id, name, rounds?, level?, rules?, startCoins? } -> true | nil, err
    -- rounds defaults to 99, level to 1. level is a "Mood" (1..5). rules accepts either an array
    -- of rule names/ids or a name -> value map.
    function t.add(def)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(def) ~= "table" then return nil, "add: a definition table is required" end
        local id = normId(def.id)
        if not id then return nil, "add: id must be a non-empty string or an integer" end
        if type(def.name) ~= "string" or not def.name:match("%S") then
            return nil, "add: name must be a non-empty string"
        end
        if defs[id] then return nil, "add: mode '" .. id .. "' is already registered" end

        local rounds = def.rounds == nil and 99 or def.rounds
        if type(rounds) ~= "number" or rounds ~= math.floor(rounds) or rounds < 1 or rounds > 9999 then
            return nil, "add: rounds must be an integer in 1..9999"
        end
        local level = def.level == nil and 1 or def.level
        if type(level) ~= "number" or level ~= math.floor(level) or level < 1 or level > 5 then
            return nil, "add: level must be an integer in 1..5 (1=Breezy ... 5=Challenging)"
        end
        local startCoins = def.startCoins
        if startCoins ~= nil then
            if type(startCoins) ~= "number" or startCoins ~= math.floor(startCoins) or startCoins < 0 then
                return nil, "add: startCoins must be a non-negative integer"
            end
        end
        local rules, err = normalizeRules(def.rules)
        if err then return nil, "add: " .. err end
        if def.save ~= nil and def.save ~= "sandbox" then
            return nil, 'add: save must be "sandbox" when specified'
        end

        defs[id] = {
            id = id,
            name = trim(def.name),
            rounds = rounds,
            level = level,
            rules = rules,
            startCoins = startCoins,
            save = def.save,
        }
        order[#order + 1] = id
        ownership.defer(m, "modes registration " .. id, function()
            defs[id] = nil
            for i = #order, 1, -1 do
                if order[i] == id then table.remove(order, i); break end
            end
        end)
        return true
    end

    -- All registered modes in registration order (copies; safe to modify).
    function t.list()
        local out = {}
        for _, id in ipairs(order) do out[#out + 1] = copyDef(defs[id]) end
        return out
    end

    function t.get(id)
        local sid = normId(id)
        return sid and defs[sid] and copyDef(defs[sid]) or nil
    end

    -- experimental/untested: launching has no verified engine path yet. The 99 Showdowns mode
    -- works through BCS_PlayerProgressSubsystem:IsInChallengeMode() plus a rule set ("Mood"),
    -- but no public setter for the challenge flag is known. Always fails soft for now.
    function t.launch(id)
        local sid = normId(id)
        if not sid or not defs[sid] then return nil, "unknown mode '" .. tostring(id) .. "'" end
        if not warnedLaunch then
            warnedLaunch = true
            logWarn("launching modes is disabled until challenge flow and isolated save path are verified")
        end
        return nil, "not supported yet (challenge launch and isolated save path are unverified)"
    end

    -- `start` is an alias for `launch` (both are experimental).
    t.start = t.launch

    return t
end

return M
