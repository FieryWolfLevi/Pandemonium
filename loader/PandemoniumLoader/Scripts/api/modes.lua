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

-- One process-wide active session. A session with a live progress subsystem is
-- keyed by that stable subsystem object identity; sessions launched without a
-- subsystem use a separate slot. Names, mod ids and mode ids are never keys.
local P = {
    active = nil,
    activeOwner = nil,
    activeModId = nil,
    bySubsystem = setmetatable({}, { __mode = "k" }),
    noSubsystem = nil,
}

local STATE_FIELDS = { "modeId", "rounds", "level", "round", "coins", "completed" }
local LIVE_FIELDS = {
    { field = "level", setter = "SetCurrentGameLevel", getter = "GetCurrentGameLevel" },
    { field = "bgm", setter = "SetChallengeBGMGameLevel", getter = "GetChallengeBGMGameLevel" },
    { field = "round", setter = "SetCurrentRoundIndex", getter = "GetCurrentRoundIndex" },
    { field = "coins", setter = "SetCoin", getter = "GetCoin" },
}
local GUARD_SPECS = {
    { path = "/Script/Bacchus.BCS_PlayerProgressSubsystem:AsyncSaveData", ret = true },
    { path = "/Script/Bacchus.BCS_PlayerProgressSubsystem:DeleteSaveData", ret = false },
    { path = "/Script/Engine.GameplayStatics:SaveGameToSlot", ret = true },
}
local REQUIRED_METHODS = {
    "GetCoin", "SetCoin", "GetCurrentGameLevel", "SetCurrentGameLevel",
    "GetChallengeBGMGameLevel", "SetChallengeBGMGameLevel",
    "GetCurrentRoundIndex", "SetCurrentRoundIndex",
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

local function isInt(v, min, max)
    if type(v) ~= "number" then return false end
    if v ~= v or v == math.huge or v == -math.huge then return false end
    if v ~= math.floor(v) then return false end
    if v < min or v > max then return false end
    return true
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

local function getMethod(obj, name)
    if obj == nil then return nil end
    local ok, fn = pcall(function() return obj[name] end)
    if ok and type(fn) == "function" then return fn end
    return nil
end

local function isValidObj(Mod, obj)
    if obj == nil then return false end
    if type(Mod) == "table" and type(Mod.isValid) == "function" then
        local ok, v = pcall(Mod.isValid, obj)
        return ok and v == true
    end
    if type(obj) == "table" or type(obj) == "userdata" then
        local check = getMethod(obj, "IsValid")
        if check == nil then return true end
        local ok, v = pcall(check, obj)
        if not ok then return false end
        return v == true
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

-- Calls a method and keeps thrown errors distinct from a nil/void return.
local function invoke(obj, name, ...)
    if obj == nil then return false, name .. " is unavailable" end
    local fn = getMethod(obj, name)
    if not fn then return false, name .. " is unavailable" end
    local res = table.pack(pcall(fn, obj, ...))
    if not res[1] then return false, name .. " threw: " .. tostring(res[2]) end
    return true, res[2], res[3]
end

local function readNumber(obj, name, label)
    local ok, v, d = invoke(obj, name)
    if not ok then return nil, label .. ": " .. tostring(v) end
    if v == nil then
        if d ~= nil then return nil, label .. ": " .. tostring(d) end
        return nil, label .. ": returned nil"
    end
    if v == false then return nil, label .. ": returned false" end
    if type(v) ~= "number" then return nil, label .. ": expected a number, got " .. type(v) end
    return v
end

local function callSetter(obj, name, ...)
    local ok, v, d = invoke(obj, name, ...)
    if not ok then return false, tostring(v) end
    if v == false then
        return false, name .. " returned false" .. (d ~= nil and (": " .. tostring(d)) or "")
    end
    if v == nil and d ~= nil then return false, name .. " rejected: " .. tostring(d) end
    return true
end

local function storeResult(ok, v, d, label)
    if not ok then return false, label .. ": " .. tostring(v) end
    if v == false then return false, label .. ": " .. tostring(d or "returned false") end
    if v == nil and d ~= nil then return false, label .. ": " .. tostring(d) end
    return true
end

local function closeStoreOnAbort(store)
    if not store then return true end
    local ok, v, d = invoke(store, "close")
    if not ok then return false, tostring(v) end
    if v == false then return false, tostring(d or "close failed") end
    if v == nil and d ~= nil then return false, tostring(d) end
    return true
end

local function ctxOf(...)
    local n = select("#", ...)
    return n > 0 and select(n, ...) or nil
end

local function setGuardReturn(ctx, retVal)
    if (type(ctx) == "table" or type(ctx) == "userdata") and type(ctx.setReturn) == "function" then
        pcall(ctx.setReturn, ctx, retVal)
    end
end

local function rawGuardCallback(retVal)
    return function(...)
        local ctx = ctxOf(...)
        setGuardReturn(ctx, retVal)
        if (type(ctx) == "table" or type(ctx) == "userdata") and type(ctx.skip) == "function" then
            pcall(ctx.skip, ctx)
        end
    end
end

local function modGuardPre(retVal)
    return function(...)
        setGuardReturn(ctxOf(...), retVal)
    end
end

local function removeGuard(g)
    if g.removed then return true end
    if g.mode == "raw" then
        local un = rawget(_G, "UnregisterHook")
        if type(un) ~= "function" then return false, "UnregisterHook unavailable" end
        local errs = {}
        for i = 1, #g.ids do
            local item = g.ids[i]
            if not item.removed then
                local ok, res, detail = pcall(un, item.id)
                if not ok then
                    errs[#errs + 1] = "UnregisterHook threw for " .. tostring(item.id) .. ": " .. tostring(res)
                elseif res == false then
                    errs[#errs + 1] = "UnregisterHook rejected " .. tostring(item.id)
                        .. (detail ~= nil and (": " .. tostring(detail)) or "")
                elseif res == nil and detail ~= nil then
                    errs[#errs + 1] = "UnregisterHook rejected " .. tostring(item.id) .. ": " .. tostring(detail)
                elseif res == 0 or res == "0" then
                    errs[#errs + 1] = "UnregisterHook returned 0 for " .. tostring(item.id)
                else
                    item.removed = true
                end
            end
        end
        if #errs > 0 then return false, table.concat(errs, "; ") end
        g.removed = true
        return true
    end
    local ok, res, detail = pcall(g.handle.unhook, g.handle)
    if not ok then return false, "unhook threw: " .. tostring(res) end
    if res == false then
        return false, "unhook rejected" .. (detail ~= nil and (": " .. tostring(detail)) or "")
    end
    if res == nil and detail ~= nil then return false, "unhook rejected: " .. tostring(detail) end
    if res == 0 or res == "0" then return false, "unhook returned 0" end
    g.removed = true
    return true
end

local function removeAllGuards(guards)
    local errs = {}
    for i = #guards, 1, -1 do
        local g = guards[i]
        if not g.removed then
            local ok, err = removeGuard(g)
            if ok then g.removed = true else errs[#errs + 1] = g.path .. ": " .. tostring(err) end
        end
    end
    if #errs > 0 then return false, table.concat(errs, "; ") end
    return true
end

local function validateSaved(saved, def, sid)
    if type(saved) ~= "table" then return nil, "saved state is not a table" end
    if saved.modeId ~= nil then
        local msid = normId(saved.modeId)
        if not msid or msid ~= sid then
            return nil, "saved modeId does not match mode '" .. sid .. "'"
        end
    end
    local out = {
        modeId = sid,
        rounds = def.rounds,
        level = def.level,
        round = 0,
        coins = def.startCoins or 0,
        completed = false,
    }
    if saved.level ~= nil then
        if not isInt(saved.level, 1, 5) then return nil, "saved level must be an integer in 1..5" end
        out.level = saved.level
    end
    if saved.round ~= nil then
        if not isInt(saved.round, 0, def.rounds) then
            return nil, "saved round must be an integer in 0.." .. tostring(def.rounds)
        end
        out.round = saved.round
    end
    if saved.coins ~= nil then
        if not isInt(saved.coins, 0, math.huge) then
            return nil, "saved coins must be a non-negative integer"
        end
        out.coins = saved.coins
    end
    if saved.completed ~= nil then
        if type(saved.completed) ~= "boolean" then return nil, "saved completed must be a boolean" end
        out.completed = saved.completed
    end
    return out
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
    local abandoned = {}

    local function logWarn(fmt, ...) log.modWarn(modId, "[modes] " .. fmt, ...) end

    local function snapshotCleanupSet()
        local before = {}
        if type(m) == "table" and type(m.cleanups) == "table" then
            for i = 1, #m.cleanups do before[m.cleanups[i]] = true end
        end
        return before
    end

    local function stripAddedCleanups(before)
        if type(m) == "table" and type(m.cleanups) == "table" then
            for i = #m.cleanups, 1, -1 do
                local fn = m.cleanups[i]
                if fn ~= nil and not before[fn] then ownership.removeCleanup(m, fn) end
            end
        end
    end

    local function installSaveGuard()
        local rawReg = rawget(_G, "RegisterHook")
        local rawUnreg = rawget(_G, "UnregisterHook")
        local modHook = (type(Mod) == "table" and type(Mod.hook) == "function") and Mod.hook or nil
        local mode
        if type(rawReg) == "function" then
            if type(rawUnreg) ~= "function" then
                return nil, "UnregisterHook unavailable"
            end
            mode = "raw"
        elseif type(modHook) == "function" then
            mode = "modhook"
        else
            return nil, "neither Mod.hook nor RegisterHook is available"
        end

        local guards = {}
        local seen = {}
        local function fail(message)
            local ok, err = removeAllGuards(guards)
            local text = tostring(message)
            if not ok then text = text .. "; cleanup failed: " .. tostring(err) end
            return nil, text
        end

        for _, spec in ipairs(GUARD_SPECS) do
            if mode == "raw" then
                local ok, a, b = pcall(rawReg, spec.path, rawGuardCallback(spec.ret))
                if not ok then return fail("RegisterHook threw for " .. spec.path .. ": " .. tostring(a)) end
                if a == nil or a == false or a == 0 or a == "0" or (type(a) == "number" and a ~= a) then
                    local detail = b ~= nil and (": " .. tostring(b)) or ""
                    return fail("RegisterHook rejected " .. spec.path .. ": " .. tostring(a) .. detail)
                end
                if seen[a] then
                    return fail("duplicate hook id " .. tostring(a) .. " for " .. spec.path)
                end
                seen[a] = true
                local guard = { path = spec.path, mode = "raw", ids = { { id = a, removed = false } }, removed = false }
                if b ~= nil and b ~= false and b ~= 0 and b ~= "0" and b ~= a then
                    if seen[b] then
                        guards[#guards + 1] = guard
                        return fail("duplicate hook id " .. tostring(b) .. " for " .. spec.path)
                    end
                    seen[b] = true
                    guard.ids[#guard.ids + 1] = { id = b, removed = false }
                end
                guards[#guards + 1] = guard
            else
                local before = snapshotCleanupSet()
                local ok, handle, herr = pcall(modHook, spec.path, { pre = modGuardPre(spec.ret), block = true })
                stripAddedCleanups(before)
                if not ok then return fail("Mod.hook threw for " .. spec.path .. ": " .. tostring(handle)) end
                if handle == nil or handle == false then
                    return fail("Mod.hook rejected " .. spec.path .. ": " .. tostring(herr))
                end
                if type(handle) ~= "table" and type(handle) ~= "userdata" then
                    return fail("Mod.hook returned an invalid handle for " .. spec.path)
                end
                if type(handle.unhook) ~= "function" then
                    return fail("Mod.hook handle has no unhook for " .. spec.path)
                end
                guards[#guards + 1] = { path = spec.path, mode = "modhook", handle = handle, removed = false }
            end
        end
        return guards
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
        if P.active ~= nil and P.activeOwner == t then return P.active end
        return nil
    end

    function t.stop()
        local active = P.active
        if not active then return true end
        if P.activeOwner ~= t then return true end
        return active:stop()
    end

    function t.launch(id, opts)
        if m.enabled == false then return nil, "mod is disabled" end
        local sid = normId(id)
        if not sid or not defs[sid] then return nil, "unknown mode '" .. tostring(id) .. "'" end
        if opts ~= nil and type(opts) ~= "table" then
            return nil, "launch: options must be a table"
        end
        opts = opts or {}

        local active = P.active
        if active then
            if P.activeOwner ~= t then
                return nil, "mode '" .. active.id .. "' is already active in mod '" .. tostring(P.activeModId) .. "'"
            end
            if not opts.replace then
                return nil, "mode '" .. active.id .. "' is already active"
            end
            local stopOk, stopErr = active:stop()
            if not stopOk then return nil, stopErr end
        end

        local def = defs[sid]
        local pp = findProgress(Mod)
        if opts.requireGame and not pp then
            return nil, "BCS_PlayerProgressSubsystem not available"
        end
        if pp then
            for _, name in ipairs(REQUIRED_METHODS) do
                if not getMethod(pp, name) then
                    return nil, "BCS_PlayerProgressSubsystem missing required method " .. name
                end
            end
            if opts.transition == true then
                for _, name in ipairs({ "PrepareChallengeNewGameFromTitle", "StartChallengeFromTitle" }) do
                    if not getMethod(pp, name) then
                        return nil, "BCS_PlayerProgressSubsystem missing required method " .. name
                    end
                end
            end
        end

        local snapshot = nil
        if pp then
            local coins, cerr = readNumber(pp, "GetCoin", "GetCoin")
            if not coins then return nil, "baseline: " .. cerr end
            local level, lerr = readNumber(pp, "GetCurrentGameLevel", "GetCurrentGameLevel")
            if not level then return nil, "baseline: " .. lerr end
            local round, rerr = readNumber(pp, "GetCurrentRoundIndex", "GetCurrentRoundIndex")
            if not round then return nil, "baseline: " .. rerr end
            local bgm, berr = readNumber(pp, "GetChallengeBGMGameLevel", "GetChallengeBGMGameLevel")
            if not bgm then return nil, "baseline: " .. berr end
            snapshot = { coins = coins, level = level, round = round, bgm = bgm }
        end

        local state = {
            modeId = sid,
            rounds = def.rounds,
            level = def.level,
            round = 0,
            coins = def.startCoins or 0,
            completed = false,
        }
        local store = nil
        local storeClosed = false
        local storeName = "mode_" .. sid
        local storageCleanupEntries = {}

        local function abortStore()
            if not store or storeClosed then return true end
            local ok, err = closeStoreOnAbort(store)
            if ok then storeClosed = true; return true end
            abandoned[storeName] = store
            return false, err
        end

        local function writeStoreState(targetState, allowDisabled)
            if not store or storeClosed then return true end
            local wasEnabled = m.enabled
            if wasEnabled == false and allowDisabled then m.enabled = true end
            local ok, err = true, nil
            for _, k in ipairs(STATE_FIELDS) do
                local sok, v, d = invoke(store, "set", k, targetState[k])
                local good, serr = storeResult(sok, v, d, "set " .. k)
                if not good then ok = false; err = serr; break end
            end
            if ok then
                local sok, v, d = invoke(store, "save")
                local good, serr = storeResult(sok, v, d, "save")
                if not good then ok = false; err = serr end
            end
            if wasEnabled == false and allowDisabled then m.enabled = wasEnabled end
            return ok, err
        end

        local function resetStore()
            if not store or storeClosed then return true end
            local ok, v, d = invoke(store, "clear")
            local good, err = storeResult(ok, v, d, "clear")
            if not good then return false, err end
            for _, k in ipairs(STATE_FIELDS) do
                local sok, sv, sd = invoke(store, "set", k, state[k])
                local sgood, serr = storeResult(sok, sv, sd, "set " .. k)
                if not sgood then return false, serr end
            end
            local sok, sv, sd = invoke(store, "save")
            local sgood, serr = storeResult(sok, sv, sd, "save")
            if not sgood then return false, serr end
            return true
        end

        if opts.persist ~= false and type(Mod) == "table" and type(Mod.storage) == "table"
            and type(Mod.storage.open) == "function" then
            local prevStore = abandoned[storeName]
            if prevStore then
                local ok, cerr = closeStoreOnAbort(prevStore)
                if not ok then
                    return nil, "previous mode storage has pending changes: " .. tostring(cerr)
                end
                abandoned[storeName] = nil
            end
            local cleanBefore = snapshotCleanupSet()
            local s, serr = Mod.storage.open({
                name = storeName,
                version = 1,
                defaults = state,
            })
            if not s then
                return nil, "cannot open isolated mode storage: " .. tostring(serr)
            end
            store = s
            -- The mode session owns persistence/close of this store while it
            -- is active, so disable drains the session first. Keep the
            -- storage cleanup entries in place only if launch aborts before
            -- publishing a session (H50 retry then remains intact).
            if type(m) == "table" and type(m.cleanups) == "table" then
                for i = 1, #m.cleanups do
                    local fn = m.cleanups[i]
                    if fn ~= nil and not cleanBefore[fn] then
                        storageCleanupEntries[#storageCleanupEntries + 1] = fn
                    end
                end
            end
            if not opts.reset then
                local saved = store:all()
                local valid, verr = validateSaved(saved, def, sid)
                if not valid then
                    local closeOk, closeErr = abortStore()
                    local msg = "invalid saved mode state: " .. tostring(verr)
                    if not closeOk then msg = msg .. "; close: " .. tostring(closeErr) end
                    return nil, msg
                end
                for k, v in pairs(valid) do state[k] = v end
            end
        end

        local guards, gerr = installSaveGuard()
        if not guards then
            local closeOk, closeErr = abortStore()
            local msg = "cannot install save isolation guard: " .. tostring(gerr)
            if not closeOk then msg = msg .. "; close: " .. tostring(closeErr) end
            return nil, msg
        end

        local applied = {}

        local function rollbackLive(targetPp, list, baseline)
            local errs = {}
            for i = #list, 1, -1 do
                local entry = list[i]
                local base = baseline and baseline[entry.field]
                if base ~= nil then
                    local ok, err = callSetter(targetPp, entry.setter, base)
                    if not ok then
                        errs[#errs + 1] = entry.field .. " rollback: " .. tostring(err)
                    else
                        local got, gerr2 = readNumber(targetPp, entry.getter, entry.getter)
                        if not got then
                            errs[#errs + 1] = entry.field .. " rollback read-back: " .. tostring(gerr2)
                        elseif got ~= base then
                            errs[#errs + 1] = entry.field .. " rollback mismatch: expected "
                                .. tostring(base) .. ", got " .. tostring(got)
                        end
                    end
                end
            end
            if #errs > 0 then return false, table.concat(errs, "; ") end
            return true
        end

        local function failLaunch(message)
            local msg = tostring(message)
            if pp then
                local ok, err = rollbackLive(pp, applied, snapshot)
                if not ok then msg = msg .. "; rollback failed: " .. tostring(err) end
            end
            local okG, errG = removeAllGuards(guards)
            if not okG then msg = msg .. "; guard cleanup failed: " .. tostring(errG) end
            local okS, errS = abortStore()
            if not okS then msg = msg .. "; close: " .. tostring(errS) end
            return nil, msg
        end

        -- reset is a store mutation applied only after all guards installed
        -- transactionally, so a guard fault never changes storage first.
        if store and not storeClosed and opts.reset then
            local ok, rerr = resetStore()
            if not ok then
                return failLaunch("cannot reset isolated mode storage: " .. tostring(rerr))
            end
        end

        if pp then
            local function applyField(field, setter, getter, value)
                local entry = { field = field, setter = setter, getter = getter }
                applied[#applied + 1] = entry
                local ok, err = callSetter(pp, setter, value)
                if not ok then return false, field .. ": " .. tostring(err) end
                local got, gerr2 = readNumber(pp, getter, getter)
                if not got then return false, field .. " read-back: " .. tostring(gerr2) end
                if got ~= value then
                    return false, field .. " read-back mismatch: expected " .. tostring(value)
                        .. ", got " .. tostring(got)
                end
                return true
            end
            local ok, err = applyField("level", "SetCurrentGameLevel", "GetCurrentGameLevel", state.level)
            if not ok then return failLaunch(err) end
            ok, err = applyField("bgm", "SetChallengeBGMGameLevel", "GetChallengeBGMGameLevel", state.level)
            if not ok then return failLaunch(err) end
            ok, err = applyField("round", "SetCurrentRoundIndex", "GetCurrentRoundIndex", state.round)
            if not ok then return failLaunch(err) end
            ok, err = applyField("coins", "SetCoin", "GetCoin", state.coins)
            if not ok then return failLaunch(err) end
            if opts.transition == true then
                local pok, perr = callSetter(pp, "PrepareChallengeNewGameFromTitle")
                if not pok then return failLaunch("PrepareChallengeNewGameFromTitle: " .. tostring(perr)) end
                local sok, serr = callSetter(pp, "StartChallengeFromTitle")
                if not sok then return failLaunch("StartChallengeFromTitle: " .. tostring(serr)) end
            end
        end

        if type(def.rules) == "table" and #def.rules == 0
            and type(Mod) == "table" and type(Mod.game) == "table"
            and type(Mod.game.rules) == "table" and type(Mod.game.rules.set) == "function" then
            for k, v in pairs(def.rules) do
                local ok, res, detail = pcall(Mod.game.rules.set, k, v)
                if not ok then
                    return failLaunch("rule '" .. tostring(k) .. "': threw: " .. tostring(res))
                elseif res == false then
                    return failLaunch("rule '" .. tostring(k) .. "': returned false"
                        .. (detail ~= nil and (": " .. tostring(detail)) or ""))
                elseif res == nil and detail ~= nil then
                    return failLaunch("rule '" .. tostring(k) .. "': rejected: " .. tostring(detail))
                end
            end
        end

        local isClosed = false
        local frozen = false
        local stopStarted = false
        local persistDone = false
        local restoreDone = {}
        local guardsDone = false
        local closeDone = false
        local cleanupEntry = nil

        local session = {
            id = sid,
            mode = copyDef(def),
            isolated = true,
        }

        local function syncFromLive(strict)
            if isClosed then return true end
            if frozen then return true end
            if pp == nil then return true end
            local curPp = findProgress(Mod)
            local failMsg = nil
            if curPp == nil then
                failMsg = "BCS_PlayerProgressSubsystem is unavailable"
            elseif not rawequal(curPp, pp) then
                failMsg = "BCS_PlayerProgressSubsystem was replaced"
            end
            if failMsg then
                if strict then return false, failMsg end
                return true
            end
            local coins, cerr = readNumber(curPp, "GetCoin", "GetCoin")
            if not coins then
                if strict then return false, cerr end
                return true
            end
            local level, lerr = readNumber(curPp, "GetCurrentGameLevel", "GetCurrentGameLevel")
            if not level then
                if strict then return false, lerr end
                return true
            end
            local round, rerr = readNumber(curPp, "GetCurrentRoundIndex", "GetCurrentRoundIndex")
            if not round then
                if strict then return false, rerr end
                return true
            end
            state.coins = coins
            state.level = level
            state.round = round
            return true
        end

        local function restoreFieldNow(entry)
            if not snapshot then return true end
            local base = snapshot[entry.field]
            local ok, err = callSetter(pp, entry.setter, base)
            if not ok then return false, err end
            local got, gerr2 = readNumber(pp, entry.getter, entry.getter)
            if not got then return false, "read-back: " .. tostring(gerr2) end
            if got ~= base then
                return false, "read-back mismatch: expected " .. tostring(base) .. ", got " .. tostring(got)
            end
            return true
        end

        function session.isActive()
            return not isClosed and P.active == session
        end

        function session.state()
            if not isClosed and not frozen then syncFromLive(false) end
            return copy(state)
        end

        function session.setState(first, second)
            local patch = (first == session) and second or first
            if isClosed then return false, "mode session is closed" end
            if stopStarted then return false, "mode session stop is pending" end
            if type(patch) ~= "table" then return false, "setState: table expected" end
            if patch.level ~= nil and not isInt(patch.level, 1, 5) then
                return false, "setState: level must be an integer in 1..5"
            end
            if patch.round ~= nil and not isInt(patch.round, 0, state.rounds) then
                return false, "setState: round must be an integer in 0.." .. tostring(state.rounds)
            end
            if patch.coins ~= nil and not isInt(patch.coins, 0, math.huge) then
                return false, "setState: coins must be a non-negative integer"
            end
            if patch.completed ~= nil and type(patch.completed) ~= "boolean" then
                return false, "setState: completed must be a boolean"
            end
            local newState = copy(state)
            if patch.level ~= nil then newState.level = patch.level end
            if patch.round ~= nil then newState.round = patch.round end
            if patch.coins ~= nil then newState.coins = patch.coins end
            if patch.completed ~= nil then newState.completed = patch.completed end
            local oldState = copy(state)

            local curPp = nil
            if pp ~= nil then
                curPp = findProgress(Mod)
                if curPp == nil then return false, "setState: BCS_PlayerProgressSubsystem is unavailable" end
                if not rawequal(curPp, pp) then return false, "setState: BCS_PlayerProgressSubsystem was replaced" end
            end

            local liveApplied = {}
            local function rollbackSetLive()
                if not curPp then return true end
                local errs = {}
                for i = #liveApplied, 1, -1 do
                    local e = liveApplied[i]
                    local ok, err = callSetter(curPp, e.setter, e.oldValue)
                    if not ok then
                        errs[#errs + 1] = e.field .. " rollback: " .. tostring(err)
                    else
                        local got, gerr2 = readNumber(curPp, e.getter, e.getter)
                        if not got then
                            errs[#errs + 1] = e.field .. " rollback read-back: " .. tostring(gerr2)
                        elseif got ~= e.oldValue then
                            errs[#errs + 1] = e.field .. " rollback mismatch: expected "
                                .. tostring(e.oldValue) .. ", got " .. tostring(got)
                        end
                    end
                end
                if #errs > 0 then return false, table.concat(errs, "; ") end
                return true
            end

            local function tryLive(field, setter, getter, value, oldValue)
                local ok, err = callSetter(curPp, setter, value)
                liveApplied[#liveApplied + 1] = {
                    field = field, setter = setter, getter = getter, oldValue = oldValue,
                }
                if not ok then return false, field .. ": " .. tostring(err) end
                local got, gerr2 = readNumber(curPp, getter, getter)
                if not got then return false, field .. " read-back: " .. tostring(gerr2) end
                if got ~= value then
                    return false, field .. " read-back mismatch: expected " .. tostring(value)
                        .. ", got " .. tostring(got)
                end
                return true
            end

            local function failSet(errText)
                local msg = "setState: " .. tostring(errText)
                local okR, errR = rollbackSetLive()
                if not okR then msg = msg .. "; live rollback failed: " .. tostring(errR) end
                return false, msg
            end

            if curPp and patch.level ~= nil then
                local oldLevel, lerr = readNumber(curPp, "GetCurrentGameLevel", "GetCurrentGameLevel")
                if not oldLevel then return false, "setState: " .. tostring(lerr) end
                local oldBgm, berr = readNumber(curPp, "GetChallengeBGMGameLevel", "GetChallengeBGMGameLevel")
                if not oldBgm then return false, "setState: " .. tostring(berr) end
                local ok, err = tryLive("level", "SetCurrentGameLevel", "GetCurrentGameLevel", newState.level, oldLevel)
                if not ok then return failSet(err) end
                ok, err = tryLive("bgm", "SetChallengeBGMGameLevel", "GetChallengeBGMGameLevel", newState.level, oldBgm)
                if not ok then return failSet(err) end
            end
            if curPp and patch.round ~= nil then
                local oldRound, rerr = readNumber(curPp, "GetCurrentRoundIndex", "GetCurrentRoundIndex")
                if not oldRound then return false, "setState: " .. tostring(rerr) end
                local ok, err = tryLive("round", "SetCurrentRoundIndex", "GetCurrentRoundIndex", newState.round, oldRound)
                if not ok then return failSet(err) end
            end
            if curPp and patch.coins ~= nil then
                local oldCoins, cerr = readNumber(curPp, "GetCoin", "GetCoin")
                if not oldCoins then return false, "setState: " .. tostring(cerr) end
                local ok, err = tryLive("coins", "SetCoin", "GetCoin", newState.coins, oldCoins)
                if not ok then return failSet(err) end
            end

            if store and not storeClosed then
                local wok, werr = writeStoreState(newState, true)
                if not wok then
                    local msg = "setState: " .. tostring(werr)
                    local wasEnabled = m.enabled
                    if wasEnabled == false then m.enabled = true end
                    local restoredStore = true
                    local storeErrs = {}
                    for _, k in ipairs(STATE_FIELDS) do
                        local sok, v, d = invoke(store, "set", k, oldState[k])
                        local good, serr = storeResult(sok, v, d, "set " .. k)
                        if not good then restoredStore = false; storeErrs[#storeErrs + 1] = serr end
                    end
                    if wasEnabled == false then m.enabled = wasEnabled end
                    if not restoredStore then
                        msg = msg .. "; store rollback failed: " .. table.concat(storeErrs, "; ")
                    end
                    local okR, errR = rollbackSetLive()
                    if not okR then msg = msg .. "; live rollback failed: " .. tostring(errR) end
                    return false, msg
                end
            end

            state.level = newState.level
            state.round = newState.round
            state.coins = newState.coins
            state.completed = newState.completed
            return true
        end

        function session.save()
            if isClosed then return false, "mode session is closed" end
            if not frozen then
                local ok, err = syncFromLive(true)
                if not ok then return false, "save: " .. tostring(err) end
            end
            if store and not storeClosed then
                local wasEnabled = m.enabled
                if wasEnabled == false then m.enabled = true end
                local lineOk, lineErr = true, nil
                for _, k in ipairs(STATE_FIELDS) do
                    local sok, v, d = invoke(store, "set", k, state[k])
                    local good, serr = storeResult(sok, v, d, "set " .. k)
                    if not good then lineOk = false; lineErr = serr; break end
                end
                if lineOk then
                    local sok, v, d = invoke(store, "save")
                    local good, serr = storeResult(sok, v, d, "save")
                    if not good then lineOk = false; lineErr = serr end
                end
                if wasEnabled == false then m.enabled = wasEnabled end
                if not lineOk then return false, "save: " .. tostring(lineErr) end
            end
            return true
        end

        function session.stop()
            if isClosed then return true end
            stopStarted = true
            if pp ~= nil then
                local curPp = findProgress(Mod)
                if curPp == nil then
                    return false, "subsystem: BCS_PlayerProgressSubsystem is unavailable"
                end
                if not rawequal(curPp, pp) then
                    return false, "subsystem: BCS_PlayerProgressSubsystem was replaced"
                end
            end
            if not frozen then
                if pp ~= nil then
                    local coins, cerr = readNumber(pp, "GetCoin", "GetCoin")
                    if not coins then return false, "freeze: " .. tostring(cerr) end
                    local level, lerr = readNumber(pp, "GetCurrentGameLevel", "GetCurrentGameLevel")
                    if not level then return false, "freeze: " .. tostring(lerr) end
                    local round, rerr = readNumber(pp, "GetCurrentRoundIndex", "GetCurrentRoundIndex")
                    if not round then return false, "freeze: " .. tostring(rerr) end
                    state.coins = coins
                    state.level = level
                    state.round = round
                end
                frozen = true
            end
            if not persistDone then
                if store and not storeClosed then
                    local wasEnabled = m.enabled
                    if wasEnabled == false then m.enabled = true end
                    local lineOk, lineErr = true, nil
                    for _, k in ipairs(STATE_FIELDS) do
                        local sok, v, d = invoke(store, "set", k, state[k])
                        local good, serr = storeResult(sok, v, d, "set " .. k)
                        if not good then lineOk = false; lineErr = serr; break end
                    end
                    if lineOk then
                        local sok, v, d = invoke(store, "save")
                        local good, serr = storeResult(sok, v, d, "save")
                        if not good then lineOk = false; lineErr = serr end
                    end
                    if wasEnabled == false then m.enabled = wasEnabled end
                    if not lineOk then return false, "persist: " .. tostring(lineErr) end
                end
                persistDone = true
            end
            if snapshot ~= nil and pp ~= nil then
                local errs = {}
                for _, entry in ipairs(LIVE_FIELDS) do
                    if not restoreDone[entry.field] then
                        local ok, err = restoreFieldNow(entry)
                        if ok then
                            restoreDone[entry.field] = true
                        else
                            errs[#errs + 1] = entry.field .. ": " .. tostring(err)
                        end
                    end
                end
                if #errs > 0 then return false, "restore: " .. table.concat(errs, "; ") end
            end
            if not guardsDone then
                local errs = {}
                for i = #guards, 1, -1 do
                    local g = guards[i]
                    if not g.removed then
                        local ok, err = removeGuard(g)
                        if ok then
                            g.removed = true
                        else
                            errs[#errs + 1] = g.path .. ": " .. tostring(err)
                        end
                    end
                end
                if #errs > 0 then return false, "guards: " .. table.concat(errs, "; ") end
                guardsDone = true
            end
            if not closeDone then
                if store and not storeClosed then
                    local ok, err = closeStoreOnAbort(store)
                    if not ok then return false, "close: " .. tostring(err) end
                    storeClosed = true
                end
                closeDone = true
            end
            isClosed = true
            if P.active == session then
                P.active = nil
                P.activeOwner = nil
                P.activeModId = nil
                if pp ~= nil then
                    if P.bySubsystem[pp] == session then P.bySubsystem[pp] = nil end
                elseif P.noSubsystem == session then
                    P.noSubsystem = nil
                end
            end
            if cleanupEntry ~= nil then ownership.removeCleanup(m, cleanupEntry); cleanupEntry = nil end
            return true
        end

        for _, entry in ipairs(storageCleanupEntries) do
            ownership.removeCleanup(m, entry)
        end
        P.active = session
        P.activeOwner = t
        P.activeModId = modId
        if pp ~= nil then P.bySubsystem[pp] = session else P.noSubsystem = session end
        cleanupEntry = ownership.defer(m, "modes session " .. sid, function()
            if isClosed then return true end
            return session.stop()
        end, { retryable = true })

        return session
    end

    t.start = t.launch

    return t
end

return M
