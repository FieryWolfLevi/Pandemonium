-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.input: Mod.input, controller and Steam Deck awareness.
--
-- Reads the game's own CommonInput subsystem (the same one the UI uses to switch between keyboard and gamepad
-- prompts), so the answer matches what the player sees. Key binds stay keyboard-based: on Steam Deck the default Steam
-- Input layout turns controller buttons into keyboard keys, and `bindAction` lets a mod offer a second key for that.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}

M.TYPES = { "keyboard", "gamepad", "touch" }
M.POLL_MS = 500

-- ECommonInputType: MouseAndKeyboard = 0, Gamepad = 1, Touch = 2
local BY_INDEX = { [0] = "keyboard", [1] = "gamepad", [2] = "touch" }

-- Normalizes whatever GetCurrentInputType returned (number or enum name) to "keyboard"|"gamepad"|"touch"|nil.
function M.normalizeType(v)
    if type(v) == "number" then return BY_INDEX[math.floor(v)] end
    if type(v) == "string" then
        local s = v:lower()
        if s:find("gamepad", 1, true) then return "gamepad" end
        if s:find("touch", 1, true) then return "touch" end
        if s:find("mouse", 1, true) or s:find("keyboard", 1, true) then return "keyboard" end
    end
    return nil
end

local function valid(o)
    if o == nil then return false end
    local ok, alive = pcall(function() return o:IsValid() end)
    return ok and alive == true
end

-- True when the process looks like it runs on a Steam Deck (SteamOS / gaming mode environment).
-- env(name) -> string|nil is injectable for tests.
function M.detectSteamDeck(env, gamepadName)
    env = env or os.getenv
    local evidence = {}
    if env("SteamDeck") == "1" then evidence[#evidence + 1] = "SteamDeck=1" end
    if env("SteamGameId") and env("SteamOS") == "1" then evidence[#evidence + 1] = "SteamOS=1" end
    local gp = type(gamepadName) == "string" and gamepadName:lower() or ""
    if gp:find("steam deck", 1, true) or gp:find("neptune", 1, true) or gp:find("jupiter", 1, true) then
        evidence[#evidence + 1] = "gamepad=" .. gamepadName
    end
    return #evidence > 0, evidence
end

-- opts: find(className) -> UObject|nil, env(name), schedule(ms, fn) for the change poller.
function M.forMod(m, api, Mod, opts)
    opts = opts or {}
    local I = {}
    local subsystem
    local actions, actionOrder = {}, {}
    local listeners = {}
    local lastType
    local polling = false

    local function find()
        if opts.find then return opts.find("CommonInputSubsystem") end
        local f = rawget(_G, "FindAllOf")
        if type(f) ~= "function" then return nil end
        local ok, list = pcall(f, "CommonInputSubsystem")
        if not ok or type(list) ~= "table" then return nil end
        for _, o in ipairs(list) do
            local okN, name = pcall(function() return o:GetName() end)
            if valid(o) and not (okN and type(name) == "string" and name:match("^Default__")) then return o end
        end
        return nil
    end

    local function sub()
        if subsystem ~= nil and valid(subsystem) then return subsystem end
        subsystem = find()
        return subsystem
    end

    -- "keyboard" | "gamepad" | "touch", or nil + reason when the game has no input subsystem yet (title not loaded).
    function I.type()
        local s = sub()
        if not s then return nil, "input subsystem is not available yet" end
        local ok, v = pcall(function() return s:GetCurrentInputType() end)
        if not ok then return nil, tostring(v) end
        local t = M.normalizeType(v)
        if not t then return nil, "unknown input type " .. tostring(v) end
        return t
    end

    function I.isGamepad() return I.type() == "gamepad" end

    -- Name of the connected gamepad family as reported by the game (e.g. "XInput", "PS5"), or nil.
    function I.gamepadName()
        local s = sub()
        if not s then return nil end
        local ok, v = pcall(function() return s:GetCurrentGamepadName() end)
        if not ok or v == nil then return nil end
        if type(v) ~= "string" then
            local okS, str = pcall(function() return v:ToString() end)
            if okS and type(str) == "string" then v = str else v = tostring(v) end
        end
        if v == "" or v == "None" then return nil end
        return v
    end

    -- true + evidence list when the game runs on a Steam Deck.
    function I.isSteamDeck()
        return M.detectSteamDeck(opts.env, I.gamepadName())
    end

    -- { type, gamepad, steamDeck, evidence } in one call.
    function I.info()
        local t, err = I.type()
        local gp = I.gamepadName()
        local deck, evidence = M.detectSteamDeck(opts.env, gp)
        return { type = t, error = err, gamepad = gp, steamDeck = deck, evidence = evidence }
    end

    local function schedule(ms, fn)
        if opts.schedule then return opts.schedule(ms, fn) end
        if type(Mod.timer) == "table" and type(Mod.timer.after) == "function" then return Mod.timer.after(ms, fn) end
        return nil
    end

    local function poll()
        if #listeners == 0 then polling = false; return end
        local t = I.type()
        if t and t ~= lastType then
            local old = lastType
            lastType = t
            for _, fn in ipairs({ table.unpack(listeners) }) do
                local ok, err = pcall(fn, t, old)
                if not ok then log.modError(m.id, "[input] change handler failed: %s", tostring(err)) end
            end
        end
        schedule(M.POLL_MS, poll)
    end

    -- onChange(fn(newType, oldType)) -> unsubscribe. Polls every 500 ms only while a handler is registered.
    function I.onChange(fn)
        if type(fn) ~= "function" then error("Mod.input.onChange: callback must be a function", 2) end
        listeners[#listeners + 1] = fn
        if not polling then
            polling = true
            lastType = I.type()
            schedule(M.POLL_MS, poll)
        end
        local function off()
            for i, f in ipairs(listeners) do if f == fn then table.remove(listeners, i); return end end
        end
        ownership.defer(m, "input change handler", function() off() end)
        return off
    end

    -- bindAction(name, spec, fn) -> handle { unbind = fn, keys = {...} } | nil, err
    -- spec = { key = "F6", alt? = "F7", ctrl?, shift?, alt?, label? = {keyboard = "F6", gamepad = "Y"} }
    -- `altKey` is the second key; with Steam Input it is the key a controller button is mapped to. Both keys run fn.
    function I.bindAction(name, spec, fn)
        if type(name) ~= "string" or name == "" then error("Mod.input.bindAction: name must be a non-empty string", 2) end
        if type(spec) ~= "table" then error("Mod.input.bindAction: spec must be a table", 2) end
        if type(fn) ~= "function" then error("Mod.input.bindAction: callback must be a function", 2) end
        if actions[name] then return nil, "action '" .. name .. "' is already bound" end
        if type(Mod.keys) ~= "table" or type(Mod.keys.bind) ~= "function" then return nil, "Mod.keys is unavailable" end
        local mods = { ctrl = spec.ctrl, shift = spec.shift, alt = spec.alt }
        local handles, keys = {}, {}
        for _, key in ipairs({ spec.key, spec.altKey }) do
            if type(key) == "string" then
                local h, err = Mod.keys.bind(key, fn, mods)
                if not h then
                    for _, x in ipairs(handles) do pcall(x.unbind) end
                    return nil, tostring(err)
                end
                handles[#handles + 1] = h
                keys[#keys + 1] = key
            end
        end
        if #handles == 0 then return nil, "spec.key is required" end
        local entry = { name = name, keys = keys, label = type(spec.label) == "table" and spec.label or nil }
        actions[name] = entry
        actionOrder[#actionOrder + 1] = name
        local function unbind()
            if actions[name] ~= entry then return false end
            actions[name] = nil
            for i = #actionOrder, 1, -1 do if actionOrder[i] == name then table.remove(actionOrder, i) end end
            for _, h in ipairs(handles) do pcall(h.unbind) end
            return true
        end
        ownership.defer(m, "input action " .. name, function() unbind() end)
        return { unbind = unbind, keys = keys }
    end

    -- The prompt to show for an action right now: label[currentInputType] or the first key.
    function I.hint(name)
        local a = actions[name]
        if not a then return nil, "unknown action '" .. tostring(name) .. "'" end
        local t = I.type() or "keyboard"
        if a.label and type(a.label[t]) == "string" then return a.label[t] end
        return a.keys[1]
    end

    function I.actions()
        local out = {}
        for _, name in ipairs(actionOrder) do
            local a = actions[name]
            out[#out + 1] = { name = name, keys = { table.unpack(a.keys) } }
        end
        return out
    end

    -----------------------------------------------------------------------------------------------
    -- Native input locks (BCS_InputLockSubsystem). Each push acquires one native lock owned by this
    -- mod; popLock(reason) releases that mod's most recent lock with that reason (LIFO per reason),
    -- and A5 cleanup releases every lock the mod still holds.
    -----------------------------------------------------------------------------------------------
    local function nameOf(o)
        local ok, n = pcall(function() return o:GetName() end)
        return ok and type(n) == "string" and n or nil
    end

    local function isDefault(o)
        local n = nameOf(o)
        if n and n:match("^Default__") then return true end
        local ok, f = pcall(function() return o:GetFullName() end)
        return ok and type(f) == "string" and f:find("Default__", 1, true) ~= nil
    end

    local function addressOf(o)
        if not valid(o) then return nil end
        local ok, v = pcall(function() return o:GetAddress() end)
        if ok and type(v) == "number" then return v end
        return nil
    end

    local function sameObject(a, b)
        if a == b and a ~= nil then return true end
        if a == nil or b == nil then return false end
        local aa, bb = addressOf(a), addressOf(b)
        if aa ~= nil or bb ~= nil then
            return aa ~= nil and bb ~= nil and aa == bb
        end
        -- Without a usable address, equal full names are not proof of identity: a stale
        -- wrapper whose IsValid/GetAddress throws and a same-name replacement are distinct.
        return false
    end

    local function findLockSubsystem()
        local fao = rawget(_G, "FindAllOf")
        if type(fao) == "function" then
            local ok, list = pcall(fao, "BCS_InputLockSubsystem")
            if ok and type(list) == "table" then
                local fallback
                for _, o in ipairs(list) do
                    if valid(o) then
                        if not isDefault(o) then return o end
                        if fallback == nil then fallback = o end
                    end
                end
                if fallback then return fallback end
            end
        end
        local ffo = rawget(_G, "FindFirstOf")
        if type(ffo) == "function" then
            local ok, o = pcall(ffo, "BCS_InputLockSubsystem")
            if ok and valid(o) then return o end
        end
        return nil
    end

    local lockEntries = {}
    local lockSerial = 0
    -- The engine lock deadline is wall-clock time. PNDM.monotonicSeconds is the loader's
    -- QueryPerformanceCounter clock, which keeps running through world pause and time dilation
    -- like the native subsystem deadline. Timestamps are taken after AcquireLock returns and
    -- add a small grace margin so a still-live handle can never be released early.
    local EXPIRY_GRACE_SECONDS = 0.05

    local function lockReason(reason, label)
        if type(reason) ~= "string" then
            return nil, label .. ": reason must be a non-empty string"
        end
        local trimmed = reason:match("^%s*(.-)%s*$")
        if trimmed == "" or #trimmed > 128 then
            return nil, label .. ": reason must be 1..128 characters"
        end
        if trimmed:find("[%c]") then
            return nil, label .. ": reason must not contain control characters"
        end
        return trimmed
    end

    local function wallClockNow()
        local pndm = rawget(_G, "PNDM")
        local source = type(pndm) == "table" and pndm.monotonicSeconds or nil
        if type(source) ~= "function" then return nil end
        local ok, v = pcall(source)
        if ok and type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge and v >= 0 then
            return v
        end
        return nil
    end

    local function nativeUnlocked(sub)
        local ok, locked = pcall(function() return sub:IsInputLocked() end)
        return ok and locked == false
    end

    local function entryExpired(entry, sub, nowVal)
        if not entry.active then return true end
        if entry.sub ~= nil and not sameObject(sub, entry.sub) then return false end
        -- Confirmed aggregate native absence means every handle is gone, including this one.
        if nativeUnlocked(sub) then return true end
        -- A timed handle is retired only after its conservative post-acquire wall deadline.
        if entry.expiresAt ~= nil and nowVal ~= nil and nowVal >= entry.expiresAt then return true end
        return false
    end

    local function ensureCleanupRegistered(entry)
        if not entry.active or entry.cleanup == nil then return end
        if type(m.cleanups) ~= "table" then m.cleanups = {} end
        for i = 1, #m.cleanups do
            if m.cleanups[i] == entry.cleanup then return end
        end
        if type(m.failedCleanups) == "table" then
            for _, item in ipairs(m.failedCleanups) do
                local fn = type(item) == "table" and item.fn or item
                if fn == entry.cleanup then return end
            end
        end
        m.cleanups[#m.cleanups + 1] = entry.cleanup
    end

    local function releaseLockEntry(entry)
        if not entry.active then return true end
        local sub = findLockSubsystem()
        if not sub then
            ensureCleanupRegistered(entry)
            return false, "input lock subsystem is not available"
        end
        local origin = entry.sub
        if origin ~= nil and not sameObject(sub, origin) then
            ensureCleanupRegistered(entry)
            return false, "input lock subsystem was replaced; retained handle not released on foreign subsystem"
        end
        local target = origin
        if target == nil then target = sub end
        if not valid(target) then
            ensureCleanupRegistered(entry)
            return false, "original input lock subsystem is unavailable; handle retained"
        end
        local ok, released, detail = pcall(function() return target:ReleaseLock(entry.handle) end)
        if not ok then
            ensureCleanupRegistered(entry)
            return false, tostring(released)
        end
        -- Measured native ReleaseLock is void: Lua sees one nil and no detail. An explicit true
        -- without detail is also accepted for compatibility. False, nil-with-detail and any other
        -- return are failures, even after the predicted deadline.
        if not ((released == nil or released == true) and detail == nil) then
            ensureCleanupRegistered(entry)
            if released == false then
                local message = detail ~= nil and detail ~= false and tostring(detail) or ""
                if message == "" then message = "ReleaseLock failed" end
                return false, message
            end
            if released == nil then
                return false, (detail ~= nil and tostring(detail)) or "ReleaseLock returned nil with detail"
            end
            return false, "ReleaseLock returned " .. type(released) .. ": " .. tostring(released)
                .. (detail ~= nil and (" / " .. tostring(detail)) or "")
        end
        entry.active = false
        for i = #lockEntries, 1, -1 do
            if lockEntries[i] == entry then table.remove(lockEntries, i); break end
        end
        if entry.cleanup then
            pcall(ownership.removeCleanup, m, entry.cleanup)
            entry.cleanup = nil
        end
        return true
    end

    local function pruneExpiredEntries()
        local sub = findLockSubsystem()
        if not sub then return true, nil, {} end
        local nowVal = wallClockNow()
        local snapshot = {}
        for i = 1, #lockEntries do snapshot[i] = lockEntries[i] end
        local errors, attempted = {}, {}
        for _, entry in ipairs(snapshot) do
            if entry.active then
                if entry.sub ~= nil and not sameObject(sub, entry.sub) then
                    -- Replacement: do not infer expiry or submit the old handle to a foreign subsystem.
                elseif entryExpired(entry, sub, nowVal) then
                    attempted[entry] = true
                    local ok, err = releaseLockEntry(entry)
                    if not ok then errors[#errors + 1] = entry.reason .. ": " .. tostring(err) end
                end
            end
        end
        if #errors > 0 then return false, table.concat(errors, "; "), attempted end
        return true, nil, attempted
    end

    -- pushLock(reason, maxSeconds?) -> true, or nil, err.  The engine expires a 0-second lock
    -- almost immediately, so omitted/0 means the 24h default (no practical timeout for a modal).
    local DEFAULT_LOCK_SECONDS = 86400
    function I.pushLock(reason, maxSeconds)
        if m.enabled == false then return nil, "mod is disabled" end
        local text, err = lockReason(reason, "Mod.input.pushLock")
        if not text then return nil, err end
        local seconds = maxSeconds
        if seconds == nil then seconds = DEFAULT_LOCK_SECONDS end
        if type(seconds) ~= "number" or seconds ~= seconds or seconds == math.huge or seconds == -math.huge
            or seconds < 0 then
            return nil, "Mod.input.pushLock: maxSeconds must be a finite number >= 0"
        end
        if seconds == 0 then seconds = DEFAULT_LOCK_SECONDS end
        if seconds > DEFAULT_LOCK_SECONDS then seconds = DEFAULT_LOCK_SECONDS end
        local sub = findLockSubsystem()
        if not sub then return nil, "input lock subsystem is not available" end
        local fname = rawget(_G, "FName")
        local okN, reasonName = pcall(function()
            if type(fname) == "function" then return fname(text) end
            return text
        end)
        if not okN or reasonName == nil then
            return nil, "Mod.input.pushLock: could not create lock reason: " .. tostring(reasonName)
        end
        local ok, handle = pcall(function() return sub:AcquireLock(sub, reasonName, seconds) end)
        if not ok or handle == nil then
            return nil, "Mod.input.pushLock: " .. tostring(handle)
        end
        -- Read the wall clock after AcquireLock returns so the local deadline is never earlier
        -- than the native lock deadline (acquisition latency is included conservatively).
        local acquiredAt = wallClockNow()
        local id
        local okId, value = pcall(function() return handle.ID end)
        if okId and type(value) == "number" then id = value end
        lockSerial = lockSerial + 1
        local entry = {
            reason = text, handle = handle, id = id, maxSeconds = seconds,
            active = true, serial = lockSerial, sub = sub,
            expiresAt = acquiredAt and (acquiredAt + seconds + EXPIRY_GRACE_SECONDS) or nil,
        }
        entry.cleanup = ownership.defer(m, "input lock " .. text, function()
            return releaseLockEntry(entry)
        end, { retryable = true })
        lockEntries[#lockEntries + 1] = entry
        return true
    end

    -- popLock(reason) -> true, or nil, err. Releases this mod's most recent lock with `reason`.
    function I.popLock(reason)
        local text, err = lockReason(reason, "Mod.input.popLock")
        if not text then return nil, err end
        local pruned, pruneErr, attempted = pruneExpiredEntries()
        local entry
        for i = #lockEntries, 1, -1 do
            local candidate = lockEntries[i]
            -- Do not submit an entry twice in one popLock call: prune already attempted
            -- an expired handle in this pass, even when its release failed.
            if candidate.active and candidate.reason == text and not attempted[candidate] then
                entry = candidate; break
            end
        end
        if not entry then
            if not pruned then return nil, "Mod.input.popLock: " .. tostring(pruneErr) end
            return nil, "no outstanding lock with reason '" .. text .. "'"
        end
        local ok, releaseErr = releaseLockEntry(entry)
        if not ok then
            if not pruned then
                return nil, "Mod.input.popLock: " .. tostring(pruneErr) .. "; " .. tostring(releaseErr)
            end
            return nil, "Mod.input.popLock: " .. tostring(releaseErr)
        end
        if not pruned then return nil, "Mod.input.popLock: " .. tostring(pruneErr) end
        return true
    end

    -- isLocked() -> boolean|nil, err. Reads BCS_InputLockSubsystem:IsInputLocked().
    function I.isLocked()
        local sub = findLockSubsystem()
        if not sub then return nil, "input lock subsystem is not available" end
        local ok, locked = pcall(function() return sub:IsInputLocked() end)
        if not ok then return nil, "IsInputLocked failed: " .. tostring(locked) end
        if type(locked) ~= "boolean" then
            return nil, "IsInputLocked returned " .. type(locked)
        end
        return locked
    end

    -- locks() -> { { reason, id?, maxSeconds, serial }, ... } outstanding locks of this mod.
    function I.locks()
        local pruned, pruneErr = pruneExpiredEntries()
        if not pruned then return nil, "Mod.input.locks: " .. tostring(pruneErr) end
        local out = {}
        for _, entry in ipairs(lockEntries) do
            if entry.active then
                out[#out + 1] = {
                    reason = entry.reason, id = entry.id, maxSeconds = entry.maxSeconds,
                    serial = entry.serial,
                }
            end
        end
        return out
    end

    return I
end

return M
