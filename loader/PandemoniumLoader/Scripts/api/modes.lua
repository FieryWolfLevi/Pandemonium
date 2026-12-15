local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.modes: Mod.modes, mod-local main-menu modes (99-Showdowns-style) with isolated
-- progression and Mod.storage persistence that never writes to or corrupts vanilla saves.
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

local function isValidObj(Mod, obj)
    if obj == nil then return false end
    if type(Mod) == "table" and type(Mod.isValid) == "function" then
        local ok, v = pcall(Mod.isValid, obj)
        return ok and v == true
    end
    if type(obj) == "table" or type(obj) == "userdata" then
        local ok, v = pcall(function() return obj:IsValid() end)
        if ok then return v == true end
        return true
    end
    return false
end

local function findProgress(Mod)
    local finder = (type(Mod) == "table" and type(Mod.find) == "function" and Mod.find)
        or rawget(_G, "FindFirstOf")
    if type(finder) ~= "function" then return nil end
    local ok, pp = pcall(finder, "BCS_PlayerProgressSubsystem")
    if ok and isValidObj(Mod, pp) then return pp end
    return nil
end

local function callMethod(obj, name, ...)
    if not obj then return nil end
    local fn = obj[name]
    if type(fn) ~= "function" then return nil end
    local ok, res = pcall(fn, obj, ...)
    if ok then return res end
    return nil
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
    local activeSession = nil

    local function logWarn(fmt, ...) log.modWarn(modId, "[modes] " .. fmt, ...) end

    local function installSaveGuard()
        local hookFn = (type(Mod) == "table" and type(Mod.hook) == "function" and Mod.hook)
        local regFn = rawget(_G, "RegisterHook")
        if type(hookFn) ~= "function" and type(regFn) ~= "function" then
            return {}, true
        end

        local guards = {}
        local function addGuard(path, retVal, required)
            if type(hookFn) == "function" then
                local h, err = hookFn(path, {
                    pre = function(...)
                        local n = select("#", ...)
                        local ctx = n > 0 and select(n, ...) or nil
                        if (type(ctx) == "table" or type(ctx) == "userdata") and type(ctx.setReturn) == "function" then
                            pcall(ctx.setReturn, ctx, retVal)
                        end
                    end,
                    block = true,
                })
                if h then
                    guards[#guards + 1] = function() pcall(h.unhook) end
                    return true
                end
                if required then return false, err end
                return true
            end
            local ok, id = pcall(regFn, path, function(...)
                local n = select("#", ...)
                local ctx = n > 0 and select(n, ...) or nil
                if (type(ctx) == "table" or type(ctx) == "userdata") then
                    if type(ctx.setReturn) == "function" then pcall(ctx.setReturn, ctx, retVal) end
                    if type(ctx.skip) == "function" then pcall(ctx.skip, ctx) end
                end
            end)
            if ok and id then
                guards[#guards + 1] = function()
                    local un = rawget(_G, "UnregisterHook")
                    if type(un) == "function" then pcall(un, id) end
                end
                return true
            end
            if required then return false, tostring(id) end
            return true
        end

        local okMain, errMain = addGuard("/Script/Bacchus.BCS_PlayerProgressSubsystem:AsyncSaveData", true, true)
        if not okMain then
            for _, stop in ipairs(guards) do stop() end
            return nil, errMain
        end
        addGuard("/Script/Bacchus.BCS_PlayerProgressSubsystem:DeleteSaveData", false, false)
        addGuard("/Script/Engine.GameplayStatics:SaveGameToSlot", true, false)
        return guards, true
    end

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

    function t.active()
        return activeSession
    end

    function t.stop()
        if not activeSession then return true end
        return activeSession:stop()
    end

    function t.launch(id, opts)
        if m.enabled == false then return nil, "mod is disabled" end
        local sid = normId(id)
        if not sid or not defs[sid] then return nil, "unknown mode '" .. tostring(id) .. "'" end
        if opts ~= nil and type(opts) ~= "table" then
            return nil, "launch: options must be a table"
        end
        opts = opts or {}

        if activeSession then
            if opts.replace then
                activeSession:stop()
            else
                return nil, "mode '" .. activeSession.id .. "' is already active"
            end
        end

        local def = defs[sid]
        local pp = findProgress(Mod)
        if opts.requireGame and not pp then
            return nil, "BCS_PlayerProgressSubsystem not available"
        end

        local guards, gerr = installSaveGuard()
        if not guards then
            logWarn("failed to install save isolation guard for mode '%s': %s", sid, tostring(gerr))
            return nil, "cannot install save isolation guard: " .. tostring(gerr)
        end

        local store = nil
        local state = {
            modeId = sid,
            rounds = def.rounds,
            level = def.level,
            round = 0,
            coins = def.startCoins or 0,
            completed = false,
        }

        if opts.persist ~= false and type(Mod) == "table" and type(Mod.storage) == "table"
            and type(Mod.storage.open) == "function" then
            local s, serr = Mod.storage.open({
                name = "mode_" .. sid,
                version = 1,
                defaults = state,
            })
            if not s then
                for _, stop in ipairs(guards) do stop() end
                return nil, "cannot open isolated mode storage: " .. tostring(serr)
            end
            store = s
            if opts.reset then
                store:clear()
                for k, v in pairs(state) do store:set(k, v) end
            else
                local saved = store:all()
                if type(saved.level) == "number" then state.level = saved.level end
                if type(saved.round) == "number" then state.round = saved.round end
                if type(saved.coins) == "number" then state.coins = saved.coins end
                if type(saved.completed) == "boolean" then state.completed = saved.completed end
            end
        end

        local snapshot = nil
        if pp then
            snapshot = {
                coins = callMethod(pp, "GetCoin"),
                level = callMethod(pp, "GetCurrentGameLevel"),
                round = callMethod(pp, "GetCurrentRoundIndex"),
            }
            callMethod(pp, "SetCurrentGameLevel", state.level)
            callMethod(pp, "SetChallengeBGMGameLevel", state.level)
            callMethod(pp, "SetCurrentRoundIndex", state.round)
            if state.coins ~= nil then
                callMethod(pp, "SetCoin", state.coins)
            end
            if opts.transition == true then
                callMethod(pp, "PrepareChallengeNewGameFromTitle")
                callMethod(pp, "StartChallengeFromTitle")
            end
        end

        if type(def.rules) == "table" and #def.rules == 0
            and type(Mod) == "table" and type(Mod.game) == "table"
            and type(Mod.game.rules) == "table" and type(Mod.game.rules.set) == "function" then
            for k, v in pairs(def.rules) do
                pcall(Mod.game.rules.set, k, v)
            end
        end

        local isClosed = false
        local session = {
            id = sid,
            mode = copyDef(def),
            isolated = true,
        }

        local function syncFromLive()
            local curPp = findProgress(Mod)
            if curPp then
                local c = callMethod(curPp, "GetCoin")
                local lv = callMethod(curPp, "GetCurrentGameLevel")
                local rd = callMethod(curPp, "GetCurrentRoundIndex")
                if type(c) == "number" then state.coins = c end
                if type(lv) == "number" then state.level = lv end
                if type(rd) == "number" then state.round = rd end
            end
        end

        function session.isActive()
            return not isClosed and activeSession == session and m.enabled ~= false
        end

        function session.state()
            if not isClosed then syncFromLive() end
            return copy(state)
        end

        function session.setState(first, second)
            local patch = (first == session) and second or first
            if isClosed then return false, "mode session is closed" end
            if type(patch) ~= "table" then return false, "setState: table expected" end
            if type(patch.level) == "number" then state.level = patch.level end
            if type(patch.round) == "number" then state.round = patch.round end
            if type(patch.coins) == "number" then state.coins = patch.coins end
            if type(patch.completed) == "boolean" then state.completed = patch.completed end
            local curPp = findProgress(Mod)
            if curPp then
                if patch.level ~= nil then
                    callMethod(curPp, "SetCurrentGameLevel", state.level)
                    callMethod(curPp, "SetChallengeBGMGameLevel", state.level)
                end
                if patch.round ~= nil then callMethod(curPp, "SetCurrentRoundIndex", state.round) end
                if patch.coins ~= nil then callMethod(curPp, "SetCoin", state.coins) end
            end
            if store and store:isOpen() then
                for k, v in pairs(state) do store:set(k, v) end
            end
            return true
        end

        function session.save()
            if isClosed then return false, "mode session is closed" end
            syncFromLive()
            if store and store:isOpen() then
                for k, v in pairs(state) do store:set(k, v) end
                return store:save()
            end
            return true
        end

        function session.stop()
            if isClosed then return true end
            syncFromLive()
            if store and store:isOpen() then
                for k, v in pairs(state) do pcall(store.set, store, k, v) end
                pcall(store.close, store)
            end
            local curPp = findProgress(Mod)
            if curPp and snapshot then
                if type(snapshot.level) == "number" then callMethod(curPp, "SetCurrentGameLevel", snapshot.level) end
                if type(snapshot.round) == "number" then callMethod(curPp, "SetCurrentRoundIndex", snapshot.round) end
                if type(snapshot.coins) == "number" then callMethod(curPp, "SetCoin", snapshot.coins) end
            end
            for i = #guards, 1, -1 do
                pcall(guards[i])
            end
            isClosed = true
            if activeSession == session then activeSession = nil end
            return true
        end

        activeSession = session
        ownership.defer(m, "modes session " .. sid, function()
            if not isClosed then session.stop() end
        end)

        return session
    end

    t.start = t.launch

    return t
end

return M
