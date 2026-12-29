-- core.input_ownership: shared modal input ownership for Mod.ui panels/modals and the Mods panel.
--
-- One stack owns UMG input mode/focus/cursor/title navigation snapshots and one native
-- BCS_InputLockSubsystem lock per open modal.  The last lease to close restores the previous
-- state; overlapping leases keep input owned and unrelated native locks (game or other mods)
-- are never touched.  All engine access is fail-soft and never blocks the game thread.
local log = require("core.log")

local M = {}

local DEFAULT_LOCK_SECONDS = 86400
local WATCH_MS = 250
local RETRY_MS = 1000
local VIS_COLLAPSED, VIS_HIDDEN = 1, 2

local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function address(o)
    if not valid(o) then return nil end
    local ok, v = pcall(function() return o:GetAddress() end)
    if ok and type(v) == "number" then return v end
    return nil
end

local function fullName(o)
    if not valid(o) then return nil end
    local ok, v = pcall(function() return o:GetFullName() end)
    if ok and type(v) == "string" and v ~= "" then return v end
    return nil
end

local function sameObject(a, b)
    if a == b and a ~= nil then return true end
    local aa, bb = address(a), address(b)
    if aa ~= nil and bb ~= nil then return aa == bb end
    local af, bf = fullName(a), fullName(b)
    return af ~= nil and bf ~= nil and af == bf
end

local function engine(name)
    local v = rawget(_G, name)
    return type(v) == "function" and v or nil
end

local function findLive(className)
    local fao = engine("FindAllOf")
    if fao then
        local ok, list = pcall(fao, className)
        if ok and type(list) == "table" then
            local fallback
            for _, o in ipairs(list) do
                if valid(o) then
                    local okN, n = pcall(function() return o:GetName() end)
                    if not (okN and type(n) == "string" and n:match("^Default__")) then return o end
                    fallback = fallback or o
                end
            end
            if fallback then return fallback end
        end
    end
    local ffo = engine("FindFirstOf")
    if ffo then
        local ok, o = pcall(ffo, className)
        if ok and valid(o) then
            local okN, n = pcall(function() return o:GetName() end)
            if not (okN and type(n) == "string" and n:match("^Default__")) then return o end
        end
    end
    return nil
end

local function findObject(path)
    local sf = engine("StaticFindObject")
    if not sf then return nil end
    local ok, o = pcall(sf, path)
    if ok and valid(o) then return o end
    return nil
end

local function navComponent()
    local nav = findLive("UINavPCComponent")
    if valid(nav) then return nav end
    local pc = findLive("PlayerController")
    if valid(pc) then
        local ok, found = pcall(function() return pc.UINavPC end)
        if ok and valid(found) then return found end
    end
    return nil
end

local function currentFocus()
    local fao = engine("FindAllOf")
    if fao then
        local ok, list = pcall(fao, "UserWidget")
        if ok and type(list) == "table" then
            for _, w in ipairs(list) do
                if valid(w) then
                    local okH, has = pcall(function() return w:HasKeyboardFocus() end)
                    if okH and has == true then return w end
                end
            end
        end
    end
    local nav = navComponent()
    if valid(nav) then
        local active
        local okW, aw = pcall(function() return nav:GetActiveWidget() end)
        if okW and valid(aw) then active = aw end
        if not valid(active) then
            local okS, sw = pcall(function() return nav:GetActiveSubWidget() end)
            if okS and valid(sw) then active = sw end
        end
        if valid(active) then
            local okC, comp = pcall(function() return active.CurrentComponent end)
            if okC and valid(comp) then return comp end
            return active
        end
    end
    return nil
end

local function setMouseCursor(pc, show)
    if not valid(pc) then return false, "player controller is not available" end
    if type(pc.SetShowMouseCursor) == "function" then
        local ok, res, err = pcall(pc.SetShowMouseCursor, pc, show)
        if ok and res ~= false then return true end
        if ok and res == false then return false, err end
    end
    local ok, err = pcall(function() pc.bShowMouseCursor = show end)
    if not ok then return false, tostring(err) end
    return true
end

local function setInputModeGameAndUI(wbl, pc, host, mouseLock, hideCursor, flush, legacy)
    if not legacy and type(wbl.SetInputMode_GameAndUIEx) == "function" then
        return wbl:SetInputMode_GameAndUIEx(pc, host, mouseLock or 0, hideCursor == true, flush == true)
    end
    return wbl:SetInputModeGameAndUI(pc, host, mouseLock or 0, hideCursor == true)
end

local function setInputModeUIOnly(wbl, pc, host, mouseLock, flush, legacy)
    if not legacy and type(wbl.SetInputMode_UIOnlyEx) == "function" then
        return wbl:SetInputMode_UIOnlyEx(pc, host, mouseLock or 0, flush == true)
    end
    return wbl:SetInputModeUIOnly(pc, host, mouseLock or 0)
end

local function setInputModeGameOnly(wbl, pc, flush, legacy)
    if not legacy and type(wbl.SetInputMode_GameOnly) == "function" then
        return wbl:SetInputMode_GameOnly(pc, flush == true)
    end
    return wbl:SetInputModeGameOnly(pc)
end

local function copyMode(mode)
    if type(mode) == "string" then return { kind = mode } end
    if type(mode) ~= "table" then return nil end
    local kind = tostring(mode.kind or "")
    if kind == "gameAndUIEx" or kind == "gameAndUI" then kind = "gameAndUI"
    elseif kind == "uiOnlyEx" or kind == "uiOnly" then kind = "uiOnly"
    elseif kind == "gameOnly" then kind = "gameOnly"
    elseif kind ~= "" then return nil end
    if kind == "" then return nil end
    return {
        kind = kind,
        host = mode.host,
        mouseLock = tonumber(mode.mouseLock) or 0,
        hideCursor = mode.hideCursor == true,
        flushInput = mode.flushInput == true,
        legacy = mode.legacy == true,
    }
end

local KEY_ACTIONS = {
    ["Enter"] = "activate",
    ["SpaceBar"] = "activate",
    ["Gamepad_FaceButton_Bottom"] = "activate",
    ["Escape"] = "back",
    ["Gamepad_FaceButton_Right"] = "back",
    ["Left"] = "Left",
    ["Right"] = "Right",
    ["Up"] = "Up",
    ["Down"] = "Down",
    ["Gamepad_DPad_Left"] = "Left",
    ["Gamepad_DPad_Right"] = "Right",
    ["Gamepad_DPad_Up"] = "Up",
    ["Gamepad_DPad_Down"] = "Down",
}

local KEY_BINDINGS = {
    { key = "RETURN", claim = "Enter", action = "activate" },
    { key = "SPACE", claim = "SpaceBar", action = "activate" },
    { key = "LEFT_ARROW", claim = "Left", action = "move", direction = "Left" },
    { key = "RIGHT_ARROW", claim = "Right", action = "move", direction = "Right" },
    { key = "UP_ARROW", claim = "Up", action = "move", direction = "Up" },
    { key = "DOWN_ARROW", claim = "Down", action = "move", direction = "Down" },
}

local function hostFlag(name)
    local v = rawget(_G, name)
    if v ~= nil then return v end
    local hg = getmetatable(_G) and getmetatable(_G).__index
    if type(hg) == "table" then return rawget(hg, name) end
    return nil
end

local function unwrapParam(value)
    local v = value
    for _ = 1, 4 do
        if v == nil then return nil end
        local t = type(v)
        if t ~= "userdata" and t ~= "table" then return v end
        if t == "table" and rawget(v, "KeyName") ~= nil then return v end
        local okKF, kf = pcall(function() return v.KeyName end)
        if okKF and kf ~= nil then return v end
        local ok, get = pcall(function() return v.get end)
        if not ok or type(get) ~= "function" then return v end
        local okG, inner = pcall(function() return v:get() end)
        if not okG or inner == nil or rawequal(inner, v) then return v end
        v = inner
    end
    return v
end

local function currentManager(fallback)
    local s = rawget(_G, "__PNDM_INPUT_OWNERSHIP")
    if type(s) ~= "table" then
        local hg = getmetatable(_G) and getmetatable(_G).__index
        if type(hg) == "table" then s = rawget(hg, "__PNDM_INPUT_OWNERSHIP") end
    end
    if type(s) ~= "table" then s = fallback end
    return s
end

local function restoreViewportFocus()
    local wbl = findObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    if not valid(wbl) or type(wbl.SetFocusToGameViewport) ~= "function" then return false end
    local ok, err = pcall(function() return wbl:SetFocusToGameViewport() end)
    if not ok then return false, tostring(err) end
    return true
end

local function focusWidget(host, pc)
    if not valid(host) then return false, "widget is not a valid UObject" end
    pcall(function() host.bIsFocusable = true end)
    local errors = {}
    local function attempt(label, fn)
        local ok, res = pcall(fn)
        if not ok then errors[#errors + 1] = label .. ": " .. tostring(res) end
    end
    if valid(pc) and type(host.SetUserFocus) == "function" then
        attempt("SetUserFocus", function() return host:SetUserFocus(pc) end)
    end
    if type(host.SetKeyboardFocus) == "function" then
        attempt("SetKeyboardFocus", function() return host:SetKeyboardFocus() end)
    end
    if type(host.SetFocus) == "function" then
        attempt("SetFocus", function() return host:SetFocus() end)
    end
    if #errors > 0 then return false, table.concat(errors, "; ") end
    return true
end

local function normalizeDirection(value)
    value = unwrapParam(value)
    if type(value) == "number" then
        if value ~= value or value ~= math.floor(value) then return nil end
        if value == 0 then return "Left", 0 end
        if value == 1 then return "Right", 1 end
        if value == 2 then return "Up", 2 end
        if value == 3 then return "Down", 3 end
        if value == 4 then return "Next", 4 end
        if value == 5 then return "Previous", 5 end
        return nil
    end
    if type(value) ~= "string" or value == "" then return nil end
    local lower = value:lower()
    local names = {
        left = { "Left", 0 }, right = { "Right", 1 }, up = { "Up", 2 }, down = { "Down", 3 },
        next = { "Next", 4 }, previous = { "Previous", 5 },
    }
    local item = names[lower]
    if not item then return nil end
    return item[1], item[2]
end

local function normalizeReason(reason, kind, serial)
    local base = type(reason) == "string" and reason or ""
    base = base:match("^%s*(.-)%s*$")
    if base == "" then base = "modal" end
    base = base:gsub("[%c]", " ")
    if #base > 80 then base = base:sub(1, 80) end
    local text = string.format("PNDM_UI_%s_%d_%s", tostring(kind or "panel"), serial, base)
    if #text > 128 then text = text:sub(1, 128) end
    return text
end

local function newState(env)
    env = type(env) == "table" and env or {}
    local self = {
        env = env,
        leases = {},
        serial = 0,
        pendingLocks = {},
        pendingAcquires = {},
        retryGen = 0,
        acquireRetryGen = 0,
        watchGen = 0,
        warned = {},
        hooksInstalled = false,
        hookStates = {},
        hookRetryGen = 0,
        hookRetryDelay = RETRY_MS,
        capturedKeys = {},
        keyClaimed = {},
        claimGeneration = {},
        keyBindStates = {},
        emptyListeners = {},
        observedMode = nil,
        settingMode = false,
    }

    local function focusNow()
        if type(env.currentFocus) == "function" then return env.currentFocus() end
        return currentFocus()
    end

    local function findPC()
        if type(env.findPC) == "function" then return env.findPC() end
        local pc = findLive("PlayerController")
        return pc
    end

    local function findWBL()
        if type(env.findWBL) == "function" then return env.findWBL() end
        return findObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    end

    local function findLockSub()
        if type(env.findLock) == "function" then return env.findLock() end
        local sub = findLive("BCS_InputLockSubsystem")
        return sub
    end

    local function findTitleNav()
        if type(env.findTitleNav) == "function" then return env.findTitleNav() end
        local title = findLive("WB_Title_C")
        if valid(title) then
            local ok, nav = pcall(function() return title.UINavPC end)
            if ok and valid(nav) then return nav end
        end
        return nil
    end

    local function titleVisible()
        if type(env.titleVisible) == "function" then return env.titleVisible() == true end
        local title = findLive("WB_Title_C")
        if not valid(title) then return false end
        local ok, inVp = pcall(function() return title:IsInViewport() end)
        return ok and inVp == true
    end

    local function viewportFocus()
        local wbl = findWBL()
        if not valid(wbl) or type(wbl.SetFocusToGameViewport) ~= "function" then return false end
        local ok, err = pcall(function() return wbl:SetFocusToGameViewport() end)
        if not ok then return false, tostring(err) end
        return true
    end

    local function schedule(ms, fn)
        if type(env.schedule) == "function" then return env.schedule(ms, fn) ~= false end
        local delay = engine("ExecuteWithDelay")
        local thread = engine("ExecuteInGameThread")
        if not delay or not thread then return false end
        local ok = pcall(delay, ms, function() thread(fn) end)
        return ok
    end

    local function defer(fn)
        if type(env.defer) == "function" then
            local ok, res = pcall(env.defer, fn)
            if ok and res ~= false then return true end
        end
        local thread = engine("ExecuteInGameThread")
        if thread then
            local ok = pcall(thread, fn)
            if ok then return true end
        end
        fn()
        return true
    end

    local function claimKey(name)
        if type(name) ~= "string" or name == "" then return true end
        if self.keyClaimed[name] then return false end
        self.keyClaimed[name] = true
        local generation = (self.claimGeneration[name] or 0) + 1
        self.claimGeneration[name] = generation
        local function clear()
            if self.claimGeneration[name] == generation then
                self.keyClaimed[name] = nil
                self.claimGeneration[name] = nil
            end
        end
        schedule(0, clear)
        return true
    end

    local function releaseClaim(name)
        if type(name) ~= "string" then return end
        self.keyClaimed[name] = nil
        self.claimGeneration[name] = nil
    end

    function self:claimKey(name)
        return claimKey(name)
    end

    function self:releaseClaim(name)
        releaseClaim(name)
    end

    local function notifyEmpty()
        local list = {}
        for i, fn in ipairs(self.emptyListeners or {}) do list[i] = fn end
        for _, fn in ipairs(list) do pcall(fn) end
    end

    function self:addEmptyListener(fn)
        if type(fn) ~= "function" then return nil end
        self.emptyListeners = self.emptyListeners or {}
        self.emptyListeners[#self.emptyListeners + 1] = fn
        return fn
    end

    function self:removeEmptyListener(fn)
        for i = #(self.emptyListeners or {}), 1, -1 do
            if self.emptyListeners[i] == fn then
                table.remove(self.emptyListeners, i)
                return true
            end
        end
        return false
    end

    local function manager()
        return currentManager(self)
    end

    local function warnOnce(key, fmt, ...)
        if self.warned[key] then return end
        self.warned[key] = true
        if type(env.warn) == "function" then
            pcall(env.warn, fmt, ...)
        else
            pcall(log.warn, "[input] " .. fmt, ...)
        end
    end

    local function acquireOn(sub, serial, kind, reason, maxSeconds)
        local seconds = tonumber(maxSeconds)
        if seconds == nil or seconds ~= seconds or seconds == math.huge or seconds == -math.huge or seconds <= 0 then
            seconds = DEFAULT_LOCK_SECONDS
        end
        if seconds > DEFAULT_LOCK_SECONDS then seconds = DEFAULT_LOCK_SECONDS end
        local text = normalizeReason(reason, kind, serial)
        local fname = engine("FName")
        local okN, reasonName = pcall(function()
            if fname then return fname(text) end
            return text
        end)
        if not okN or reasonName == nil then
            return nil, nil, "could not create lock reason: " .. tostring(reasonName)
        end
        local ok, handle = pcall(function() return sub:AcquireLock(sub, reasonName, seconds) end)
        if not ok or handle == nil then
            return nil, nil, tostring(handle)
        end
        local id
        local okId, value = pcall(function() return handle.ID end)
        if okId and type(value) == "number" then id = value end
        return handle, id, nil
    end

    local function acquireNative(serial, kind, reason, maxSeconds)
        local sub = findLockSub()
        if not valid(sub) then
            warnOnce("nosub", "BCS_InputLockSubsystem is unavailable; modal input uses the UI fallback only")
            return nil, nil, nil, "input lock subsystem is not available"
        end
        local handle, id, err = acquireOn(sub, serial, kind, reason, maxSeconds)
        if handle == nil then
            warnOnce("acquire", "could not acquire the native modal input lock: %s", tostring(err))
            return nil, nil, sub, err
        end
        return handle, id, sub, nil
    end

    local function backoff(attempts, base)
        local delay = base or RETRY_MS
        if attempts > 0 then
            local shift = math.min(attempts, 4)
            delay = delay * (2 ^ shift)
        end
        if delay > 15000 then delay = 15000 end
        return delay
    end

    local scheduleRetry

    local function findPendingLock(lease)
        for i, item in ipairs(self.pendingLocks) do
            if item.lease == lease then return item, i end
        end
        return nil
    end

    local function retainPendingLock(lease, err, origin)
        local item = findPendingLock(lease)
        if not item then
            item = {
                handle = lease.lockHandle, originSub = lease.lockSub or origin, lease = lease,
                owner = lease.owner, reason = lease.reason, serial = lease.serial,
                attempts = 0, nextDelay = RETRY_MS, lastError = tostring(err or ""),
            }
            self.pendingLocks[#self.pendingLocks + 1] = item
        else
            item.lastError = tostring(err or item.lastError)
        end
        scheduleRetry()
        return item
    end

    scheduleRetry = function()
        if #self.pendingLocks == 0 or self.retryGen ~= 0 then return end
        local delay
        for _, item in ipairs(self.pendingLocks) do
            local d = tonumber(item.nextDelay) or RETRY_MS
            if delay == nil or d < delay then delay = d end
        end
        if delay == nil then return end
        local generation = (self.retryGeneration or 0) + 1
        self.retryGeneration = generation
        self.retryGen = generation
        local function retry()
            if self.retryGen ~= generation then return end
            self.retryGen = 0
            if #self.pendingLocks == 0 then return end
            local current = findLockSub()
            local remaining = {}
            for _, item in ipairs(self.pendingLocks) do
                local keep = true
                local origin = item.originSub
                if current ~= nil and origin ~= nil and not sameObject(current, origin) then
                    item.attempts = (item.attempts or 0) + 1
                    item.lastError = "input lock subsystem was replaced; retained handle not released on foreign subsystem"
                    item.nextDelay = backoff(item.attempts, RETRY_MS)
                    keep = true
                elseif current == nil then
                    item.attempts = (item.attempts or 0) + 1
                    item.lastError = "input lock subsystem is unavailable; lock retained"
                    item.nextDelay = backoff(item.attempts, RETRY_MS)
                    keep = true
                elseif not valid(origin) then
                    item.attempts = (item.attempts or 0) + 1
                    item.lastError = "original input lock subsystem is unavailable; handle retained"
                    item.nextDelay = backoff(item.attempts, RETRY_MS)
                    keep = true
                else
                    local ok, released = pcall(function() return origin:ReleaseLock(item.handle) end)
                    if ok and released ~= false then
                        if item.lease then
                            item.lease.lockHeld = false
                            item.lease.lockHandle = nil
                        end
                        keep = false
                    else
                        item.attempts = (item.attempts or 0) + 1
                        item.lastError = ok and tostring(released or "ReleaseLock failed") or tostring(released)
                        item.nextDelay = backoff(item.attempts, RETRY_MS)
                        keep = true
                    end
                end
                if keep then remaining[#remaining + 1] = item end
            end
            self.pendingLocks = remaining
            if #remaining > 0 then scheduleRetry() end
        end
        if not schedule(delay, retry) then
            self.retryGen = 0
        end
    end

    local function releaseNative(lease)
        if not lease.lockHeld then return true end
        local handle = lease.lockHandle
        local origin = lease.lockSub
        local current = findLockSub()
        if current ~= nil and origin ~= nil and not sameObject(current, origin) then
            local err = "input lock subsystem was replaced; retained handle not released on foreign subsystem"
            retainPendingLock(lease, err, origin)
            return false, err
        end
        if current == nil then
            local err = "input lock subsystem is unavailable; lock retained"
            retainPendingLock(lease, err, origin)
            return false, err
        end
        local target = origin
        if target == nil then target = current end
        if not valid(target) then
            local err = "original input lock subsystem is unavailable; handle retained"
            retainPendingLock(lease, err, origin)
            return false, err
        end
        local ok, released = pcall(function() return target:ReleaseLock(handle) end)
        if ok and released ~= false then
            lease.lockHeld = false
            lease.lockHandle = nil
            local item = findPendingLock(lease)
            if item then
                for i, existing in ipairs(self.pendingLocks) do
                    if existing == item then table.remove(self.pendingLocks, i); break end
                end
            end
            return true
        end
        local err = ok and tostring(released or "ReleaseLock failed") or tostring(released)
        retainPendingLock(lease, err, origin)
        return false, err
    end

    local function removePendingAcquire(lease)
        local removed = false
        for i = #self.pendingAcquires, 1, -1 do
            if self.pendingAcquires[i].lease == lease then
                table.remove(self.pendingAcquires, i)
                removed = true
            end
        end
        return removed
    end

    local function scheduleAcquireRetry()
        if #self.pendingAcquires == 0 or self.acquireRetryGen ~= 0 then return end
        local delay
        for _, item in ipairs(self.pendingAcquires) do
            local d = tonumber(item.nextDelay) or RETRY_MS
            if delay == nil or d < delay then delay = d end
        end
        if delay == nil then return end
        local generation = (self.acquireRetryGeneration or 0) + 1
        self.acquireRetryGeneration = generation
        self.acquireRetryGen = generation
        local function retry()
            if self.acquireRetryGen ~= generation then return end
            self.acquireRetryGen = 0
            if #self.pendingAcquires == 0 then return end
            local sub = findLockSub()
            local remaining = {}
            for _, item in ipairs(self.pendingAcquires) do
                local lease = item.lease
                if not lease or not lease.active then
                    -- closed before recovery: do not acquire a lock for a closed panel
                elseif not valid(sub) then
                    item.attempts = (item.attempts or 0) + 1
                    item.lastError = "input lock subsystem is unavailable"
                    item.nextDelay = backoff(item.attempts, RETRY_MS)
                    remaining[#remaining + 1] = item
                else
                    local handle, id, err = acquireOn(sub, item.serial, item.kind, item.reason, item.maxSeconds)
                    if handle ~= nil then
                        lease.lockHandle = handle
                        lease.lockId = id
                        lease.lockSub = sub
                        lease.lockHeld = true
                        lease.lockError = nil
                    else
                        item.attempts = (item.attempts or 0) + 1
                        item.lastError = tostring(err or "AcquireLock failed")
                        item.nextDelay = backoff(item.attempts, RETRY_MS)
                        remaining[#remaining + 1] = item
                    end
                end
            end
            self.pendingAcquires = remaining
            if #remaining > 0 then scheduleAcquireRetry() end
        end
        if not schedule(delay, retry) then
            self.acquireRetryGen = 0
        end
    end

    local function retainPendingAcquire(lease, err)
        lease.lockError = tostring(err or lease.lockError or "")
        for _, item in ipairs(self.pendingAcquires) do
            if item.lease == lease then
                item.lastError = lease.lockError
                return item
            end
        end
        local item = {
            lease = lease, serial = lease.serial, kind = lease.kind, reason = lease.reason,
            maxSeconds = lease.maxSeconds, attempts = 0, nextDelay = RETRY_MS,
            lastError = lease.lockError,
        }
        self.pendingAcquires[#self.pendingAcquires + 1] = item
        scheduleAcquireRetry()
        return item
    end

    function self:observeMode(mode)
        if self.settingMode then return end
        local copy = copyMode(mode)
        if copy then self.observedMode = copy end
        return copy ~= nil
    end

    function self:restorePriorMode(pc)
        local prior = self.priorMode
        if prior == nil then return true end
        local wbl = findWBL()
        if not valid(wbl) then return false, "input mode library is unavailable" end
        local kind = prior.kind
        local legacy = prior.legacy == true
        self.settingMode = true
        local ok, res, err
        if kind == "gameAndUI" then
            ok, res, err = pcall(function()
                return setInputModeGameAndUI(wbl, pc, prior.host, prior.mouseLock, prior.hideCursor, prior.flushInput, legacy)
            end)
        elseif kind == "uiOnly" then
            ok, res, err = pcall(function()
                return setInputModeUIOnly(wbl, pc, prior.host, prior.mouseLock, prior.flushInput, legacy)
            end)
        elseif kind == "gameOnly" then
            ok, res, err = pcall(function()
                return setInputModeGameOnly(wbl, pc, prior.flushInput, legacy)
            end)
        else
            ok, res = true, true
        end
        self.settingMode = false
        if not ok then return false, "input mode restore failed: " .. tostring(res) end
        if res == false then return false, "input mode restore failed: " .. tostring(err or "rejected") end
        return true
    end

    function self:top()
        local list = self.leases
        return list[#list]
    end

    function self:count()
        return #self.leases
    end

    function self:lockCount()
        local n = #self.pendingLocks
        for _, lease in ipairs(self.leases) do
            if lease.active and lease.lockHeld then n = n + 1 end
        end
        return n
    end

    function self:list()
        local out = {}
        for _, lease in ipairs(self.leases) do
            if lease.active then out[#out + 1] = lease end
        end
        return out
    end

    function self:getFocusables(lease)
        if type(lease.getFocusables) ~= "function" then return {} end
        local ok, list = pcall(lease.getFocusables)
        if not ok or type(list) ~= "table" then return {} end
        local out = {}
        for _, w in ipairs(list) do
            if valid(w) then
                local duplicate = false
                for _, existing in ipairs(out) do
                    if sameObject(existing, w) then duplicate = true; break end
                end
                if not duplicate then out[#out + 1] = w end
            end
        end
        return out
    end

    local function currentIndex(lease, list)
        local current = lease.currentFocus
        if valid(current) then
            for i, w in ipairs(list) do
                if sameObject(w, current) then return i end
            end
        end
        local focused = focusNow()
        if valid(focused) then
            for i, w in ipairs(list) do
                if sameObject(w, focused) then return i end
            end
        end
        return nil
    end

    function self:refresh(lease)
        if type(lease) ~= "table" or not lease.active then return true end
        if self:top() ~= lease then return true end
        local pc = valid(self.pc) and self.pc or findPC()
        if not valid(pc) then return false, "player controller is not available" end
        local list = self:getFocusables(lease)
        if #list == 0 then
            lease.focusIndex = 0
        else
            local index = tonumber(lease.focusIndex) or 1
            if index < 1 then index = 1 end
            if index > #list then index = #list end
            lease.focusIndex = index
        end
        -- Injected nav buttons are not viewport-focusable in the live game; the panel host
        -- stays the focused widget and the focus ring tracks the selected panel control.
        local ok, err = focusWidget(lease.host, pc)
        if ok then lease.currentFocus = lease.host end
        return ok, err
    end

    function self:moveFocus(direction)
        local lease = self:top()
        if not lease or not lease.active then return false end
        local name = normalizeDirection(direction)
        if not name then return nil, "unknown navigation direction" end
        local pc = valid(self.pc) and self.pc or findPC()
        if not valid(pc) then return true end
        local list = self:getFocusables(lease)
        if #list == 0 then
            lease.focusIndex = 0
            local ok, err = focusWidget(lease.host, pc)
            if ok then lease.currentFocus = lease.host end
            return ok, err
        end
        local rawIndex = tonumber(lease.focusIndex)
        -- focusIndex 0 is the "no usable target when acquired" sentinel.  Once targets exist,
        -- the first forward navigation must select the first target (not skip it), and reverse
        -- navigation selects the last one.
        local hadTarget = rawIndex ~= nil and rawIndex >= 1
        local index = rawIndex or 1
        if index < 1 then index = 1 end
        if index > #list then index = #list end
        local forward = name == "Down" or name == "Right" or name == "Next"
        local backward = name == "Up" or name == "Left" or name == "Previous"
        local targetIndex
        if forward then targetIndex = (not hadTarget and 1) or ((index % #list) + 1)
        elseif backward then targetIndex = (not hadTarget and #list) or (((index - 2) % #list) + 1)
        else targetIndex = index end
        lease.focusIndex = targetIndex
        local ok, err = focusWidget(lease.host, pc)
        if ok then lease.currentFocus = lease.host end
        return ok, err
    end

    function self:activateCurrent()
        local lease = self:top()
        if not lease or not lease.active then return false end
        if type(lease.activate) ~= "function" then return true end
        local list = self:getFocusables(lease)
        local index = tonumber(lease.focusIndex) or 1
        if index < 1 then index = 1 end
        if #list > 0 and index > #list then index = #list end
        local target = (#list > 0 and list[index]) or list[1] or lease.currentFocus
        if not valid(target) then return true end
        local ok, err = pcall(lease.activate, target)
        if not ok then
            warnOnce("activate", "modal panel activation failed: %s", tostring(err))
        end
        return true
    end

    function self:back()
        local lease = self:top()
        if not lease or not lease.active then return false end
        if type(lease.onBack) == "function" then
            local ok, err = pcall(lease.onBack)
            if not ok then warnOnce("back", "modal panel Back failed: %s", tostring(err)) end
        end
        return true
    end

    function self:backFromKey(name)
        local lease = self:top()
        if not lease or not lease.active then return false end
        local key = type(name) == "string" and name or "Escape"
        if not claimKey(key) then return true end
        if self.capturedKeys then self.capturedKeys[key] = true end
        self:back()
        return true
    end

    function self:routeNavigate(direction)
        if #self.leases == 0 then return false end
        local name = normalizeDirection(direction)
        if not name then return nil, "unknown navigation direction" end
        return self:moveFocus(name)
    end

    function self:routeSelect()
        if #self.leases == 0 then return false end
        if type(self.env.defer) == "function" then
            defer(function() self:activateCurrent() end)
        else
            local thread = engine("ExecuteInGameThread")
            if thread then
                pcall(thread, function() self:activateCurrent() end)
            else
                self:activateCurrent()
            end
        end
        return true
    end

    function self:routeBack()
        if #self.leases == 0 then return false end
        if type(self.env.defer) == "function" then
            defer(function() self:back() end)
        else
            local thread = engine("ExecuteInGameThread")
            if thread then
                pcall(thread, function() self:back() end)
            else
                self:back()
            end
        end
        return true
    end

    function self:acquire(opts)
        if type(opts) ~= "table" then return nil, "modal input options must be a table" end
        if opts.owner == nil then return nil, "modal input owner is required" end
        self.serial = self.serial + 1
        local serial = self.serial
        local kind = type(opts.kind) == "string" and opts.kind or "panel"
        local host = opts.host
        local first = #self.leases == 0
        local pc = findPC()
        local previousFocus = nil
        if first then
            self.pc = valid(pc) and pc or nil
            self.previousFocus = focusNow()
            self.cursorKnown = false
            self.cursor = nil
            self.cursorChanged = false
            if valid(pc) then
                local okC, cursor = pcall(function() return pc.bShowMouseCursor end)
                self.cursorKnown = okC and type(cursor) == "boolean"
                if self.cursorKnown then self.cursor = cursor else self.cursor = nil end
                if self.cursorKnown and cursor ~= true then
                    local ok, res, err = pcall(function() return setMouseCursor(pc, true) end)
                    self.cursorChanged = ok and res ~= false
                    if not self.cursorChanged and ok then
                        warnOnce("cursor", "could not show the mouse cursor: %s", tostring(err or res))
                    end
                end
            end
            self.modeSet = false
            self.priorMode = nil
            if type(env.readInputMode) == "function" then
                local okM, mode = pcall(env.readInputMode)
                if okM then self.priorMode = copyMode(mode) end
            end
            if self.priorMode == nil and type(self.observedMode) == "table" then
                self.priorMode = copyMode(self.observedMode)
            end
            -- The title menu stays enabled while a modal is open: focus must move to the panel
            -- host, and UINav input is consumed/routed by the hooks in ensureHooks.
            self.titleNav = nil
            self.titleAllowedKnown = false
            self.titleAllowed = nil
            self.titleChanged = false
        elseif valid(pc) then
            self.pc = pc
        end
        if not valid(self.pc) then self.pc = valid(pc) and pc or nil end

        local handle, lockId, lockSub, acquireErr = acquireNative(serial, kind, opts.reason, opts.maxSeconds)

        if not titleVisible() then
            local wbl = findWBL()
            if valid(wbl) then
                self.settingMode = true
                local ok, res = pcall(function()
                    if valid(pc) then
                        return setInputModeGameAndUI(wbl, pc, host, 0, false, false, false)
                    end
                    return false, "player controller is not available"
                end)
                self.settingMode = false
                if ok and res ~= false then self.modeSet = true end
            end
        end

        local lease = {
            serial = serial,
            owner = opts.owner,
            reason = type(opts.reason) == "string" and opts.reason or "modal",
            kind = kind,
            host = host,
            getFocusables = opts.getFocusables,
            activate = opts.activate,
            onBack = opts.onBack,
            onLost = opts.onLost,
            isAlive = opts.isAlive,
            trackViewport = opts.trackViewport ~= false,
            lockHandle = handle,
            lockId = lockId,
            lockSub = lockSub,
            lockHeld = handle ~= nil,
            lockError = acquireErr,
            maxSeconds = opts.maxSeconds,
            active = true,
            currentFocus = host,
            focusIndex = 1,
            focusFirst = opts.focusFirst == true,
        }
        self.leases[#self.leases + 1] = lease
        if not lease.lockHeld then retainPendingAcquire(lease, acquireErr) end
        if valid(self.pc) then
            local okF, ferr = focusWidget(host, self.pc)
            if not okF then warnOnce("focus", "could not focus the modal panel: %s", tostring(ferr)) end
        end
        if lease.focusFirst then self:refresh(lease) end
        if valid(self.pc) then
            if not self:ensureHooks() and #self.leases > 0 then self:scheduleHookRetry() end
            self:ensureWatchdog()
        end
        return lease
    end

    function self:release(lease)
        if type(lease) ~= "table" or not lease.active then return true end
        lease.active = false
        local list = self.leases
        local index
        for i = #list, 1, -1 do
            if list[i] == lease then index = i; break end
        end
        local wasTop = index ~= nil and index == #list
        if index then table.remove(list, index) end

        local errors = {}
        if not lease.lockHeld then
            removePendingAcquire(lease)
        else
            local lockOk, lockErr = releaseNative(lease)
            if not lockOk then errors[#errors + 1] = "native input lock: " .. tostring(lockErr) end
        end

        local remaining = #list > 0
        if remaining then
            if wasTop then
                local nextLease = list[#list]
                local target = nextLease.currentFocus
                if not valid(target) then target = nextLease.host end
                local pc = valid(self.pc) and self.pc or findPC()
                if valid(target) and valid(pc) then
                    if self.modeSet then
                        local wbl = findWBL()
                        if valid(wbl) then
                            self.settingMode = true
                            local okM, resM, errM = pcall(function()
                                return setInputModeGameAndUI(wbl, pc, target, 0, false, false, false)
                            end)
                            self.settingMode = false
                            if not okM then
                                errors[#errors + 1] = "input mode restore failed: " .. tostring(resM)
                            elseif resM == false then
                                errors[#errors + 1] = "input mode restore failed: " .. tostring(errM or "rejected")
                            end
                        end
                    end
                    local okF, ferr = focusWidget(target, pc)
                    if okF then nextLease.currentFocus = target end
                end
            end
            return #errors == 0 and true or nil, table.concat(errors, "; ")
        end

        -- Last modal closed: restore the UMG input mode, cursor and focus.
        self.titleNav, self.titleAllowedKnown, self.titleAllowed, self.titleChanged = nil, false, nil, false

        local pc = valid(self.pc) and self.pc or nil
        if valid(pc) then
            if self.modeSet then
                local okMode, modeErr = self:restorePriorMode(pc)
                if not okMode then
                    errors[#errors + 1] = tostring(modeErr or "input mode restore failed")
                end
            end
            if self.cursorChanged then
                if not self.cursorKnown then
                    errors[#errors + 1] = "original mouse cursor visibility is unknown"
                else
                    local okC, resC, errC = pcall(function() return setMouseCursor(pc, self.cursor) end)
                    if not okC then
                        errors[#errors + 1] = "mouse cursor restore failed: " .. tostring(resC)
                    elseif resC == false then
                        errors[#errors + 1] = "mouse cursor restore failed: " .. tostring(errC or "rejected")
                    end
                end
            end
            if valid(self.previousFocus) then
                focusWidget(self.previousFocus, pc)
            else
                viewportFocus()
            end
        elseif self.modeSet or self.cursorChanged then
            errors[#errors + 1] = "player controller is not available"
        end
        self.pc, self.previousFocus, self.modeSet, self.priorMode, self.cursorKnown, self.cursor, self.cursorChanged =
            nil, nil, false, nil, false, nil, false
        if #self.leases == 0 then notifyEmpty() end
        if #errors > 0 then return nil, table.concat(errors, "; ") end
        return true
    end

    function self:releaseOwner(owner)
        local errors = {}
        for i = #self.leases, 1, -1 do
            local lease = self.leases[i]
            if lease.owner == owner then
                local ok, err = self:release(lease)
                if not ok then errors[#errors + 1] = tostring(err) end
            end
        end
        if #errors > 0 then return nil, table.concat(errors, "; ") end
        return true
    end

    function self:releaseAll()
        local errors = {}
        for i = #self.leases, 1, -1 do
            local lease = self.leases[i]
            if lease.active then
                local ok, err = self:release(lease)
                if not ok then errors[#errors + 1] = tostring(err) end
            end
        end
        self.keyClaimed = {}
        self.claimGeneration = {}
        if #errors > 0 then return nil, table.concat(errors, "; ") end
        return true
    end

    function self:ensureWatchdog()
        if self.watchGen ~= 0 or #self.leases == 0 then return end
        self.watchGeneration = (self.watchGeneration or 0) + 1
        local generation = self.watchGeneration
        self.watchGen = generation
        local function check()
            if self.watchGen ~= generation then return end
            local lost = {}
            for _, lease in ipairs(self.leases) do
                if lease.active and lease.host ~= nil then
                    local ok = valid(lease.host)
                    if ok and type(lease.isAlive) == "function" then
                        local okA, alive = pcall(lease.isAlive)
                        ok = okA and alive == true
                    elseif ok and lease.trackViewport then
                        local okV, inVp = pcall(function() return lease.host:IsInViewport() end)
                        if okV and inVp == false then ok = false end
                    end
                    if not ok then lost[#lost + 1] = lease end
                end
            end
            for _, lease in ipairs(lost) do
                if lease.active then
                    local lostCb = lease.onLost
                    self:release(lease)
                    if type(lostCb) == "function" then pcall(lostCb) end
                end
            end
            self.watchGen = 0
            if #self.leases > 0 then self:ensureWatchdog() end
        end
        if not schedule(WATCH_MS, check) then self.watchGen = 0 end
    end

    local function preNavigate(obj, direction, userIndex, ctx)
        local s = manager()
        local lease = s and s:top()
        if not lease or not lease.active then return end
        local ok, err = pcall(function() s:moveFocus(direction) end)
        if not ok then s:warnHook("hook_nav", "modal navigation failed: %s", tostring(err)) end
        if ctx and type(ctx.skip) == "function" then pcall(function() ctx:skip() end) end
    end
    local function preSelect(obj, ctx)
        local s = manager()
        local lease = s and s:top()
        if not lease or not lease.active then return end
        local ok, err = pcall(function() s:activateCurrent() end)
        if not ok then s:warnHook("hook_select", "modal select failed: %s", tostring(err)) end
        if ctx and type(ctx.skip) == "function" then pcall(function() ctx:skip() end) end
    end
    local function preReturn(obj, ctx)
        local s = manager()
        local lease = s and s:top()
        if not lease or not lease.active then return end
        local ok, err = pcall(function() s:back() end)
        if not ok then s:warnHook("hook_back", "modal back failed: %s", tostring(err)) end
        if ctx and type(ctx.skip) == "function" then pcall(function() ctx:skip() end) end
    end
    local function keyName(key)
        local v = unwrapParam(key)
        if v == nil then return nil end
        local ok, name = pcall(function() return v.KeyName end)
        if ok and name ~= nil then v = unwrapParam(name) end
        if type(v) == "string" then return v end
        if v ~= nil then
            local okS, text = pcall(function() return v:ToString() end)
            if okS and type(text) == "string" then return text end
        end
        return nil
    end
    local function keyEvent(event)
        if event == nil then return "press" end
        local v = unwrapParam(event)
        local n = tonumber(v)
        if n == nil and type(v) == "string" then n = tonumber(v) end
        if n == 0 then return "press" end
        if n == 1 then return "release" end
        if n == 2 then return "repeat" end
        if n == 3 then return "double" end
        if n == 4 then return "axis" end
        return "other"
    end
    local function preInputKey(obj, key, event, delta, ctx)
        local s = manager()
        local name = keyName(key)
        local kind = keyEvent(event)
        local lease = s and s:top()
        local active = lease ~= nil and lease.active == true
        local captured = s and s.capturedKeys or nil
        local editing = hostFlag("__PNDM_UI_TEXT") == true
        local held = name ~= nil and captured ~= nil and captured[name] == true
        local consume = false
        if kind == "axis" then
            consume = active
        elseif kind == "release" then
            if name ~= nil and captured then captured[name] = nil end
            if s and name ~= nil then s:releaseClaim(name) end
            consume = held or active
        elseif kind == "repeat" then
            if name ~= nil and (held or active) and captured then
                captured[name] = true
                consume = true
            else
                consume = active
            end
        elseif kind == "press" or kind == "double" then
            if active then
                local claimed = true
                if s and name ~= nil then claimed = s:claimKey(name) end
                if name ~= nil and captured then captured[name] = true end
                consume = true
                if claimed and not editing then
                    local action = name ~= nil and KEY_ACTIONS[name] or nil
                    if action == "activate" then
                        pcall(function() s:activateCurrent() end)
                    elseif action == "back" then
                        pcall(function() s:back() end)
                    elseif action == "Left" or action == "Right" or action == "Up" or action == "Down" then
                        pcall(function() s:moveFocus(action) end)
                    end
                end
            else
                if s and name ~= nil then s:releaseClaim(name) end
                consume = false
            end
        else
            consume = active
        end
        if consume and ctx and type(ctx.skip) == "function" then pcall(function() ctx:skip() end) end
    end
    local function preModeGameAndUIEx(obj, pc, host, mouseLock, hideCursor, flushInput)
        local s = manager()
        if s then s:observeMode({ kind = "gameAndUI", host = host, mouseLock = mouseLock,
            hideCursor = hideCursor, flushInput = flushInput, legacy = false }) end
    end
    local function preModeUIOnlyEx(obj, pc, host, mouseLock, flushInput)
        local s = manager()
        if s then s:observeMode({ kind = "uiOnly", host = host, mouseLock = mouseLock,
            flushInput = flushInput, legacy = false }) end
    end
    local function preModeGameOnly(obj, pc, flushInput)
        local s = manager()
        if s then s:observeMode({ kind = "gameOnly", flushInput = flushInput, legacy = false }) end
    end

    function self:ensureHooks(fromRetry)
        rawset(_G, "__PNDM_INPUT_OWNERSHIP", self)
        if self.hooksInstalled then return true end
        if type(env.registerHook) == "function" then
            -- Unit-test environment: no global hook registration.
            self.hooksInstalled = true
            return true
        end
        local reg = engine("RegisterHook")
        if not reg then return false end
        local complete = hostFlag("__PNDM_INPUT_OWNERSHIP_HOOKS") == true
        local mods = {}
        mods = {
            { "/Script/UINavigation.UINavPCComponent:NavigateInDirection", preNavigate },
            { "/Script/UINavigation.UINavPCComponent:SimulateSelect", preSelect },
            { "/Script/UINavigation.UINavPCComponent:SimulateReturn", preReturn },
            { "/Script/UINavigation.UINavPCComponent:InputKey", preInputKey },
            { "/Script/UMG.WidgetBlueprintLibrary:SetInputMode_GameAndUIEx", preModeGameAndUIEx },
            { "/Script/UMG.WidgetBlueprintLibrary:SetInputMode_UIOnlyEx", preModeUIOnlyEx },
            { "/Script/UMG.WidgetBlueprintLibrary:SetInputMode_GameOnly", preModeGameOnly },
        }
        local all = true
        local failed = 0
        for _, spec in ipairs(mods) do
            local path, fn = spec[1], spec[2]
            local state = self.hookStates[path]
            if complete then
                if not state then
                    state = { registered = true, attempts = 0, lastError = nil, fn = fn }
                    self.hookStates[path] = state
                else
                    state.registered = true
                    state.fn = fn
                end
            elseif not (state and state.registered) then
                if not state then state = { registered = false, attempts = 0, fn = fn }; self.hookStates[path] = state end
                state.fn = fn
                state.attempts = (state.attempts or 0) + 1
                local ok, a, b = pcall(reg, path, fn)
                local success = ok and a ~= false and a ~= nil
                if success then
                    state.registered = true
                    state.lastError = nil
                else
                    state.registered = false
                    state.lastError = ok and (b ~= nil and tostring(b) or ("RegisterHook rejected: " .. tostring(a))) or tostring(a)
                    failed = failed + 1
                    self:warnHook("hook:" .. path, "could not register modal input hook %s: %s", path, state.lastError)
                end
            end
            if not (self.hookStates[path] and self.hookStates[path].registered) then all = false end
        end

        local regKey = engine("RegisterKeyBind")
        if regKey then
            local keys = rawget(_G, "Key")
            local function keyValue(name)
                if type(keys) == "table" and keys[name] ~= nil then return keys[name] end
                return name
            end
            for _, item in ipairs(KEY_BINDINGS) do
                local state = self.keyBindStates[item.key]
                if complete then
                    if not state then
                        state = { registered = true, attempts = 0, lastError = nil }
                        self.keyBindStates[item.key] = state
                    else
                        state.registered = true
                    end
                elseif not (state and state.registered) then
                    if not state then
                        state = { registered = false, attempts = 0, lastError = nil }
                        self.keyBindStates[item.key] = state
                    end
                    if type(state.fn) ~= "function" then
                        state.fn = function()
                            local s = currentManager(self)
                            if not s then return end
                            if hostFlag("__PNDM_UI_TEXT") == true then return end
                            if hostFlag("__PNDM_UI_CAPTURE") ~= nil then return end
                            local lease = s:top()
                            if not lease or not lease.active then return end
                            if not s:claimKey(item.claim) then return end
                            if s.capturedKeys then s.capturedKeys[item.claim] = true end
                            if item.action == "activate" then
                                pcall(function() s:activateCurrent() end)
                            elseif item.action == "move" then
                                pcall(function() s:moveFocus(item.direction) end)
                            end
                        end
                    end
                    state.attempts = (state.attempts or 0) + 1
                    local ok, bindId, err = pcall(regKey, keyValue(item.key), state.fn)
                    local success = ok and bindId ~= nil and bindId ~= false
                    if success then
                        state.registered = true
                        state.bindId = bindId
                        state.lastError = nil
                    else
                        state.registered = false
                        state.lastError = ok and tostring(bindId) or tostring(bindId)
                        failed = failed + 1
                        self:warnHook("key:" .. item.key, "could not register modal input key bind %s: %s", item.key, state.lastError)
                    end
                end
                if not (self.keyBindStates[item.key] and self.keyBindStates[item.key].registered) then all = false end
            end
        end

        self.hooksInstalled = all
        if all then
            rawset(_G, "__PNDM_INPUT_OWNERSHIP_HOOKS", true)
            local hg = getmetatable(_G) and getmetatable(_G).__index
            if type(hg) == "table" then pcall(function() hg.__PNDM_INPUT_OWNERSHIP_HOOKS = true end) end
            self.hookRetryGen = 0
            self.hookRetryDelay = RETRY_MS
        elseif failed > 0 and not fromRetry then
            -- acquire/retry schedules the nonblocking backoff; ensureHooks stays pure
        end
        return all
    end

    function self:warnHook(key, fmt, ...)
        return warnOnce(key, fmt, ...)
    end

    function self:scheduleHookRetry()
        if self.hookRetryGen ~= 0 or #self.leases == 0 then return end
        local delay = tonumber(self.hookRetryDelay) or RETRY_MS
        local generation = (self.hookRetryGeneration or 0) + 1
        self.hookRetryGeneration = generation
        self.hookRetryGen = generation
        local function retry()
            if self.hookRetryGen ~= generation then return end
            self.hookRetryGen = 0
            if #self.leases == 0 then return end
            self:ensureHooks(true)
            if not self.hooksInstalled then
                self.hookAttempts = (self.hookAttempts or 0) + 1
                self.hookRetryDelay = backoff(self.hookAttempts, RETRY_MS)
                self:scheduleHookRetry()
            else
                self.hookRetryDelay = RETRY_MS
                self.hookAttempts = 0
            end
        end
        if not schedule(delay, retry) then
            self.hookRetryGen = 0
        end
    end

    function self:diagnostics()
        local locks = {}
        for _, item in ipairs(self.pendingLocks) do
            locks[#locks + 1] = {
                serial = item.serial, attempts = item.attempts, nextDelay = item.nextDelay,
                lastError = item.lastError, originValid = valid(item.originSub),
                owner = item.owner,
            }
        end
        local acquires = {}
        for _, item in ipairs(self.pendingAcquires) do
            acquires[#acquires + 1] = {
                serial = item.serial, attempts = item.attempts, nextDelay = item.nextDelay,
                lastError = item.lastError, active = item.lease ~= nil and item.lease.active == true,
            }
        end
        local hooks = {}
        for path, state in pairs(self.hookStates) do
            hooks[path] = { registered = state.registered == true, attempts = state.attempts or 0,
                lastError = state.lastError }
        end
        local keyBinds = {}
        for key, state in pairs(self.keyBindStates or {}) do
            keyBinds[key] = { registered = state.registered == true, attempts = state.attempts or 0,
                lastError = state.lastError }
        end
        return { pendingLocks = locks, pendingAcquires = acquires, hooks = hooks, keyBinds = keyBinds }
    end

    function self:watchState()
        return { leases = #self.leases, pending = #self.pendingLocks,
            pendingAcquires = #self.pendingAcquires }
    end

    return self
end

M.new = newState
M.DEFAULT_LOCK_SECONDS = DEFAULT_LOCK_SECONDS
M.shared = newState()

function M.resetShared()
    if M.shared then M.shared:releaseAll() end
    M.shared = newState()
    rawset(_G, "__PNDM_INPUT_OWNERSHIP", M.shared)
end

return M
