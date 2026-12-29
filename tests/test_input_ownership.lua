-- Tests for core/input_ownership.lua: shared modal input ownership, native lock ordering,
-- focus ring, watchdog/retry and UINav input hooks (unit, no game access).
local ownershipMod = require("core.input_ownership")
local test, eq, truthy, falsy, contains = T.test, T.eq, T.truthy, T.falsy, T.contains

local function newWorld(opts)
    opts = opts or {}
    local w = {
        locks = {}, lockOrder = {}, nextId = 0, failAcquire = false, failRelease = false,
        warn = {}, modeCalls = {}, cursorCalls = {}, titleSet = {}, scheduled = {},
        deferred = {}, focused = nil, viewportFocus = 0, titleAllowed = true,
        inputMode = { kind = "gameOnly" },
        titleVisible = opts.titleVisible == true, noLock = opts.noLock == true,
        noTitleNav = opts.noTitleNav == true, modeFail = false, titleFail = false,
        widgets = {}, byName = {}, hooks = {},
    }
    local sub = { IsValid = function() return true end }
    function sub:AcquireLock(owner, reason, seconds)
        if w.failAcquire then error("AcquireLock failed") end
        w.nextId = w.nextId + 1
        local id = w.nextId
        w.locks[id] = { owner = owner, reason = tostring(reason), seconds = seconds }
        return { ID = id }
    end
    function sub:ReleaseLock(handle)
        if w.failRelease then return false, "ReleaseLock failed" end
        local id = type(handle) == "table" and handle.ID or handle
        if w.locks[id] == nil then return false end
        w.locks[id] = nil
        w.lockOrder[#w.lockOrder + 1] = id
        return nil
    end
    function sub:IsInputLocked() return next(w.locks) ~= nil end
    local pc = { IsValid = function() return true end, bShowMouseCursor = opts.cursor == true }
    function pc:SetShowMouseCursor(value)
        self.bShowMouseCursor = value
        w.cursorCalls[#w.cursorCalls + 1] = value
    end
    local wbl = { IsValid = function() return true end }
    function wbl:SetInputMode_GameAndUIEx(_, host, mouseLock, hideCursor, flushInput)
        w.modeCalls[#w.modeCalls + 1] = { kind = "gameAndUIEx", host = host, mouseLock = mouseLock,
            hideCursor = hideCursor, flushInput = flushInput }
        w.focused = host
        return true
    end
    function wbl:SetInputMode_UIOnlyEx(_, host, mouseLock, flushInput)
        w.modeCalls[#w.modeCalls + 1] = { kind = "uiOnlyEx", host = host, mouseLock = mouseLock,
            flushInput = flushInput }
        w.focused = host
        return true
    end
    function wbl:SetInputMode_GameOnly(_, flushInput)
        w.modeCalls[#w.modeCalls + 1] = { kind = "gameOnly", flushInput = flushInput }
        if w.modeFail then return false, "input mode rejected" end
        w.focused = nil
        return true
    end
    function wbl:SetInputModeGameAndUI(_, host, mouseLock, hideCursor)
        w.modeCalls[#w.modeCalls + 1] = { kind = "legacyGameAndUI", host = host }
        w.focused = host
        return true
    end
    function wbl:SetInputModeUIOnly(_, host, mouseLock)
        w.modeCalls[#w.modeCalls + 1] = { kind = "legacyUIOnly", host = host }
        w.focused = host
        return true
    end
    function wbl:SetInputModeGameOnly()
        w.modeCalls[#w.modeCalls + 1] = { kind = "legacyGameOnly" }
        w.focused = nil
        return true
    end
    function wbl:SetFocusToGameViewport()
        w.modeCalls[#w.modeCalls + 1] = { kind = "viewport" }
        w.viewportFocus = w.viewportFocus + 1
        w.focused = nil
        return true
    end
    local nav = { IsValid = function() return true end }
    function nav:AllowsAllMenuInput() return w.titleAllowed end
    function nav:SetAllowAllMenuInput(value)
        w.titleSet[#w.titleSet + 1] = value
        if w.titleFail then return false, "menu input rejected" end
        w.titleAllowed = value
        return true
    end
    w.sub, w.pc, w.wbl, w.nav = sub, pc, wbl, nav
    local nextAddress = 1000
    function w.widget(name, o)
        o = o or {}
        nextAddress = nextAddress + 1
        local item = { _name = name, _valid = o.valid ~= false, _inViewport = o.inViewport ~= false,
            _address = nextAddress, _visibility = o.visibility or 0, _enabled = o.enabled ~= false }
        function item:IsValid() return self._valid end
        function item:IsInViewport() return self._inViewport end
        function item:GetAddress() return self._address end
        function item:GetFullName() return "/Game/Test." .. self._name end
        function item:GetName() return self._name end
        function item:GetVisibility() return self._visibility end
        function item:GetIsEnabled() return self._enabled end
        function item:SetUserFocus(pcArg)
            if o.failFocus then error("SetUserFocus denied") end
            w.focused = self
        end
        function item:SetKeyboardFocus()
            if o.failFocus then error("SetKeyboardFocus denied") end
            w.focused = self
        end
        function item:SetFocus()
            if o.failFocus then error("SetFocus denied") end
            w.focused = self
        end
        function item:HasKeyboardFocus() return w.focused == self end
        function item:HasAnyUserFocus() return w.focused == self end
        w.widgets[#w.widgets + 1] = item
        w.byName[name] = item
        return item
    end
    w.env = {
        findPC = function() if w.noPC then return nil end return pc end,
        findWBL = function()
            if w.noWBL then return nil end
            if w.useWBL then return w.customWBL end
            return wbl
        end,
        findLock = function() if w.noLock then return nil end return sub end,
        findTitleNav = function() if w.noTitleNav then return nil end return nav end,
        titleVisible = function() return w.titleVisible == true end,
        readInputMode = function() return w.inputMode end,
        currentFocus = function() return w.focused end,
        schedule = function(ms, fn)
            w.scheduled[#w.scheduled + 1] = { ms = ms, fn = fn }
            return true
        end,
        defer = function(fn)
            w.deferred[#w.deferred + 1] = fn
            return true
        end,
        warn = function(fmt, ...) w.warn[#w.warn + 1] = string.format(fmt, ...) end,
    }
    function w.flushDeferred()
        while #w.deferred > 0 do
            local fn = table.remove(w.deferred, 1)
            fn()
        end
    end
    function w.runScheduled(ms)
        local ran = 0
        for i = #w.scheduled, 1, -1 do
            if ms == nil or w.scheduled[i].ms == ms then
                local item = table.remove(w.scheduled, i)
                item.fn()
                ran = ran + 1
            end
        end
        return ran
    end
    function w.manager()
        return ownershipMod.new(w.env)
    end
    return w
end

local function countLocks(locks)
    local n = 0
    for _ in pairs(locks) do n = n + 1 end
    return n
end

local function withGlobals(values, fn)
    local saved = {}
    for k in pairs(values) do saved[k] = rawget(_G, k) end
    for k, v in pairs(values) do _G[k] = v end
    local ok, err = pcall(fn)
    for k, v in pairs(saved) do _G[k] = v end
    if not ok then error(err, 0) end
end

test("input ownership: 0/1/2/3+ leases keep one lock each and close out of order", function()
    local w = newWorld()
    local m = w.manager()
    local a, b, c = w.widget("PanelA"), w.widget("PanelB"), w.widget("PanelC")
    eq(#m.leases, 0)
    truthy(m:releaseAll())
    local la = assert(m:acquire({ owner = "modA", host = a, reason = "A" }))
    eq(#m.leases, 1); eq(m:lockCount(), 1); eq(m:top(), la)
    eq(w.pc.bShowMouseCursor, true); eq(w.titleAllowed, true)
    eq(w.focused, a); eq(#w.titleSet, 0, "title menu input stays enabled for panel focus")
    eq(w.modeCalls[1].kind, "gameAndUIEx"); eq(w.modeCalls[1].host, a)
    local lb = assert(m:acquire({ owner = "modB", host = b, reason = "B" }))
    local lc = assert(m:acquire({ owner = "modC", host = c, reason = "C" }))
    eq(#m.leases, 3); eq(m:lockCount(), 3); eq(m:top(), lc)
    eq(lb.lockId, 2); eq(lc.lockId, 3); eq(la.lockId, 1)
    eq(w.focused, c); eq(#w.titleSet, 0, "nested leases do not toggle title input")
    -- middle lease closes first: its own lock is released, focus stays on the newest lease
    truthy(m:release(lb))
    eq(m:lockCount(), 2); eq(w.locks[1] ~= nil, true); eq(w.locks[2], nil); eq(w.locks[3] ~= nil, true)
    eq(w.lockOrder[1], 2); eq(w.focused, c); eq(w.titleAllowed, true)
    truthy(m:release(lb)); eq(#w.lockOrder, 1, "repeated release is a no-op")
    -- older lease closes while the newest is still active
    truthy(m:release(la))
    eq(m:lockCount(), 1); eq(w.focused, c); eq(w.titleAllowed, true)
    truthy(m:release(lc))
    eq(m:lockCount(), 0); eq(#m.leases, 0)
    eq(w.lockOrder[2], 1); eq(w.lockOrder[3], 3)
    eq(w.titleAllowed, true); eq(#w.titleSet, 0)
    eq(w.modeCalls[#w.modeCalls - 1].kind, "gameOnly")
    eq(w.pc.bShowMouseCursor, false); eq(w.cursorCalls[1], true); eq(w.cursorCalls[2], false)
    eq(w.focused, nil); eq(w.viewportFocus, 1)
    truthy(m:release(lc)); eq(#w.lockOrder, 3)
end)

test("input ownership: owners release independently and unrelated game/mod locks survive", function()
    local w = newWorld()
    local m = w.manager()
    assert(w.sub:AcquireLock("gameOwner", "game owns input", 60))
    local a, b = w.widget("OwnerA"), w.widget("OwnerB")
    local la = assert(m:acquire({ owner = "modA", host = a }))
    local lb = assert(m:acquire({ owner = "modB", host = b }))
    eq(m:lockCount(), 2); eq(la.lockId, 2); eq(lb.lockId, 3)
    truthy(m:releaseOwner("modA"))
    eq(#m.leases, 1); eq(m:lockCount(), 1); eq(m:top(), lb); eq(w.focused, b)
    eq(w.locks[1] ~= nil, true, "game lock survives an unrelated mod release")
    eq(w.locks[2], nil)
    truthy(m:releaseOwner("modA"))
    truthy(m:releaseOwner("modB"))
    eq(m:lockCount(), 0); eq(w.locks[1] ~= nil, true)
    eq(w.titleAllowed, true, "UMG state restores even while the game lock remains")
    eq(w.sub:IsInputLocked(), true)
    truthy(m:releaseAll())
    w.sub:ReleaseLock({ ID = 1 })
    eq(w.sub:IsInputLocked(), false)
    eq(#w.warn, 0, "no warning in this path")
end)

test("input ownership: focus ring navigation, select, Back and zero/one control panels", function()
    local w = newWorld()
    local m = w.manager()
    local hostA, a1, a2, a3 = w.widget("HostA"), w.widget("A1"), w.widget("A2"), w.widget("A3")
    local activated, backs = {}, 0
    local la = assert(m:acquire({
        owner = "A", host = hostA, focusFirst = true,
        getFocusables = function() return { a1, a2, a3 } end,
        activate = function(widget) activated[#activated + 1] = widget._name end,
        onBack = function() backs = backs + 1 end,
    }))
    eq(w.focused, hostA); eq(la.focusIndex, 1)
    truthy(m:routeNavigate("Down")); eq(w.focused, hostA); eq(la.focusIndex, 2)
    truthy(m:routeNavigate("Right")); eq(la.focusIndex, 3)
    truthy(m:routeNavigate("Down")); eq(la.focusIndex, 1, "navigation wraps")
    truthy(m:routeNavigate("Up")); eq(la.focusIndex, 3, "reverse navigation wraps")
    truthy(m:routeNavigate(0)); eq(la.focusIndex, 2, "EUINavigation Left = 0")
    truthy(m:routeNavigate(5)); eq(la.focusIndex, 1, "EUINavigation Previous = 5")
    local v, err = m:routeNavigate("Sideways")
    eq(v, nil); contains(err, "unknown navigation direction")
    truthy(m:routeSelect()); w.flushDeferred()
    eq(activated[1], "A1")
    truthy(m:routeBack()); w.flushDeferred(); eq(backs, 1)
    truthy(m:routeNavigate(5)); eq(la.focusIndex, 3)
    truthy(m:routeSelect()); w.flushDeferred(); eq(activated[2], "A3")
    truthy(m:routeNavigate("Down")); eq(la.focusIndex, 1)
    -- a second overlapping panel takes focus; closing it restores the first panel's host
    local hostB, b1, b2 = w.widget("HostB"), w.widget("B1"), w.widget("B2")
    local lb = assert(m:acquire({
        owner = "B", host = hostB, focusFirst = true,
        getFocusables = function() return { b1, b2 } end,
        activate = function() end,
    }))
    eq(w.focused, hostB); eq(lb.focusIndex, 1); eq(m:top(), lb)
    truthy(m:release(lb))
    eq(w.focused, hostA, "closing the newer panel restores the older panel host")
    eq(la.focusIndex, 1, "the older panel keeps its focus ring position")
    -- a panel without controls keeps focus on its host; select/back stay safe
    local hostC = w.widget("HostC")
    local lc = assert(m:acquire({ owner = "C", host = hostC, focusFirst = true }))
    eq(w.focused, hostC); eq(lc.focusIndex, 0)
    truthy(m:routeNavigate("Down")); eq(w.focused, hostC); eq(lc.focusIndex, 0)
    truthy(m:routeNavigate("Up")); eq(w.focused, hostC)
    truthy(m:routeSelect()); w.flushDeferred()
    truthy(m:release(lc))
    eq(w.focused, hostA, "closing an empty panel returns focus to the remaining panel host")
    -- a throwing focusables callback falls back to the host and never throws
    local badHost = w.widget("BadHost")
    local lbad = assert(m:acquire({
        owner = "Bad", host = badHost,
        getFocusables = function() error("focusables boom") end,
    }))
    eq(w.focused, badHost); truthy(m:routeNavigate("Down")); eq(w.focused, badHost)
    truthy(m:release(lbad))
    truthy(m:release(la))
    eq(w.focused, nil)
end)

test("input ownership: fail-soft for missing lock, acquire/release errors and retry", function()
    local w = newWorld({ noLock = true })
    local m = w.manager()
    local host = w.widget("Host")
    local lease = assert(m:acquire({ owner = "A", host = host }))
    eq(lease.lockHeld, false); eq(#w.warn, 1); contains(w.warn[1], "BCS_InputLockSubsystem")
    assert(m:acquire({ owner = "B", host = host }))
    eq(#w.warn, 1, "missing lock subsystem warning is logged once")
    truthy(m:releaseAll()); eq(m:lockCount(), 0)

    local wf = newWorld()
    wf.failAcquire = true
    local mf = wf.manager()
    local lf = assert(mf:acquire({ owner = "A", host = wf.widget("H") }))
    eq(lf.lockHeld, false); eq(#wf.warn, 1); contains(wf.warn[1], "could not acquire")
    truthy(mf:release(lf))

    local wr = newWorld()
    local mr = wr.manager()
    local hr = wr.widget("HR")
    local lr = assert(mr:acquire({ owner = "A", host = hr }))
    wr.failRelease = true
    local ok, err = mr:release(lr)
    falsy(ok); contains(err, "ReleaseLock failed")
    eq(#mr.pendingLocks, 1); eq(mr:lockCount(), 1)
    eq(wr.modeCalls[#wr.modeCalls - 1].kind, "gameOnly", "UMG restore still runs after a lock release error")
    eq(wr.pc.bShowMouseCursor, false)
    local retry
    for _, item in ipairs(wr.scheduled) do if item.ms == 1000 then retry = item end end
    truthy(retry, "a failed lock release schedules a 1 s retry")
    wr.failRelease = false
    wr.runScheduled(1000)
    eq(#mr.pendingLocks, 0); eq(next(wr.locks), nil); eq(wr.lockOrder[1], lr.lockId)

    -- repeated release failures retain ownership with nonblocking backoff and diagnostics
    local we = newWorld()
    local me = we.manager()
    local le = assert(me:acquire({ owner = "A", host = we.widget("HE") }))
    we.failRelease = true
    falsy(me:release(le))
    eq(#me.pendingLocks, 1); eq(me:lockCount(), 1)
    local delays = {}
    for _ = 1, 7 do
        local nextTimer
        for i = 1, #we.scheduled do
            if we.scheduled[i].ms ~= 250 then nextTimer = table.remove(we.scheduled, i); break end
        end
        if not nextTimer then break end
        delays[#delays + 1] = nextTimer.ms
        nextTimer.fn()
    end
    truthy(#delays >= 7)
    eq(delays[1], 1000); eq(delays[2], 2000); eq(delays[3], 4000)
    eq(delays[7], 15000, "backoff caps at 15 seconds")
    eq(#me.pendingLocks, 1, "lock ownership is retained past five failures")
    eq(me:lockCount(), 1)
    local diag = me:diagnostics()
    eq(#diag.pendingLocks, 1); truthy(diag.pendingLocks[1].attempts >= 7)
    contains(tostring(diag.pendingLocks[1].lastError), "ReleaseLock failed")
    we.failRelease = false
    local lastTimer
    for i = 1, #we.scheduled do
        if we.scheduled[i].ms ~= 250 then lastTimer = table.remove(we.scheduled, i); break end
    end
    truthy(lastTimer)
    lastTimer.fn()
    eq(#me.pendingLocks, 0); eq(me:lockCount(), 0); eq(next(we.locks), nil)
end)

test("input ownership: missing widget/title APIs restore what is available and report errors", function()
    local w = newWorld()
    local m = w.manager()
    local host = w.widget("Host")
    local lease = assert(m:acquire({ owner = "A", host = host }))
    local savedWBL = w.wbl
    w.noWBL = true
    local ok, err = m:release(lease)
    falsy(ok); contains(err, "input mode library is unavailable")
    eq(w.pc.bShowMouseCursor, false, "cursor still restores when the input-mode library is missing")
    eq(w.titleAllowed, true)
    eq(m.modeSet, false)
    truthy(m:release(lease), "repeated release after an error succeeds")

    local wt = newWorld({ noTitleNav = true })
    local mt = wt.manager()
    local lt = assert(mt:acquire({ owner = "A", host = wt.widget("HT") }))
    eq(wt.titleAllowed, true)
    truthy(mt:release(lt))

    local wm = newWorld()
    local mm = wm.manager()
    local lm = assert(mm:acquire({ owner = "A", host = wm.widget("HM") }))
    wm.modeFail = true
    local mok, merr = mm:release(lm)
    falsy(mok); contains(merr, "input mode restore failed")
    eq(wm.pc.bShowMouseCursor, false)

    local wp = newWorld({ cursor = false })
    local mp = wp.manager()
    wp.customWBL = { IsValid = function() return true end, SetInputModeGameAndUI = function(_, _, h) wp.focused = h end,
        SetInputModeGameOnly = function() return true end, SetFocusToGameViewport = function() return true end }
    wp.useWBL = true
    local lp = assert(mp:acquire({ owner = "A", host = wp.widget("HP") }))
    truthy(mp:release(lp))

    local wtf = newWorld()
    wtf.titleFail = true
    local mtf = wtf.manager()
    local ltf = assert(mtf:acquire({ owner = "A", host = wtf.widget("HTF") }))
    truthy(mtf:release(ltf))
    eq(wtf.titleAllowed, true)

    local wtp = newWorld()
    wtp.titleAllowed = false
    local mtp = wtp.manager()
    local ltp = assert(mtp:acquire({ owner = "A", host = wtp.widget("HTP") }))
    truthy(mtp:release(ltp))
    eq(wtp.titleAllowed, false, "the manager does not change title menu input")
    eq(#wtp.titleSet, 0)
end)

test("input ownership: watchdog releases orphaned hosts on map transitions", function()
    local w = newWorld()
    local m = w.manager()
    local a, b = w.widget("MapHostA"), w.widget("MapHostB")
    local lost = {}
    local la = assert(m:acquire({ owner = "A", host = a, onLost = function() lost[#lost + 1] = "A" end }))
    local lb = assert(m:acquire({ owner = "B", host = b, onLost = function() lost[#lost + 1] = "B" end }))
    eq(m:lockCount(), 2); eq(w.scheduled[1].ms, 250)
    a._valid = false
    w.runScheduled(250)
    eq(#m.leases, 1); eq(m:top(), lb); eq(m:lockCount(), 1)
    eq(lost[1], "A"); eq(w.locks[la.lockId], nil); eq(w.locks[lb.lockId] ~= nil, true)
    b._inViewport = false
    w.runScheduled(250)
    eq(#m.leases, 0); eq(m:lockCount(), 0); eq(lost[2], "B")
    eq(w.modeCalls[#w.modeCalls - 1].kind, "gameOnly")
    w.runScheduled(250)
    eq(#w.scheduled, 0, "watchdog stops when no leases remain")
    assert(w.pc.bShowMouseCursor == false)
end)

test("input ownership: activate/back errors stay contained and keep the lock until close", function()
    local w = newWorld()
    local m = w.manager()
    local host, btn = w.widget("Host"), w.widget("Btn")
    local la = assert(m:acquire({
        owner = "A", host = host, focusFirst = true,
        getFocusables = function() return { btn } end,
        activate = function() error("callback boom") end,
        onBack = function() error("back boom") end,
    }))
    truthy(m:routeSelect()); w.flushDeferred()
    eq(#m.leases, 1); eq(la.lockHeld, true); eq(m:lockCount(), 1)
    truthy(m:routeBack()); w.flushDeferred()
    eq(#m.leases, 1); eq(la.lockHeld, true)
    contains(table.concat(w.warn, "\n"), "callback boom")
    contains(table.concat(w.warn, "\n"), "back boom")
    truthy(m:release(la)); eq(m:lockCount(), 0); eq(w.titleAllowed, true)
end)

test("input ownership: UINav hooks skip and route only while a modal lease is active", function()
    local saved = {}
    local names = { "RegisterHook", "FindAllOf", "FindFirstOf", "StaticFindObject", "FName", "FText",
        "ExecuteInGameThread", "ExecuteWithDelay", "__PNDM_INPUT_OWNERSHIP", "__PNDM_INPUT_OWNERSHIP_HOOKS" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    local hooks = {}
    _G.RegisterHook = function(path, pre)
        hooks[path] = pre
        return #hooks, #hooks
    end
    _G.FindAllOf = function() return {} end
    _G.FindFirstOf = function() return nil end
    _G.StaticFindObject = function() return nil end
    _G.FName = function(s) return s end
    _G.ExecuteInGameThread = function(fn) fn() end
    _G.ExecuteWithDelay = function(_, fn) fn() end
    _G.__PNDM_INPUT_OWNERSHIP = nil
    _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
    local ok, err = pcall(function()
        local w = newWorld()
        local m = w.manager()
        local host, b1, b2 = w.widget("Host"), w.widget("B1"), w.widget("B2")
        local activated, backs = 0, 0
        local lease = assert(m:acquire({
            owner = "A", host = host, focusFirst = true,
            getFocusables = function() return { b1, b2 } end,
            activate = function() activated = activated + 1 end,
            onBack = function() backs = backs + 1 end,
        }))
        eq(type(hooks["/Script/UINavigation.UINavPCComponent:NavigateInDirection"]), "function")
        eq(type(hooks["/Script/UINavigation.UINavPCComponent:SimulateSelect"]), "function")
        eq(type(hooks["/Script/UINavigation.UINavPCComponent:SimulateReturn"]), "function")
        eq(type(hooks["/Script/UINavigation.UINavPCComponent:InputKey"]), "function")
        local function ctx()
            local c = { skipped = false }
            function c:skip() self.skipped = true end
            return c
        end
        local c1 = ctx()
        hooks["/Script/UINavigation.UINavPCComponent:NavigateInDirection"]({}, 1, 0, c1)
        truthy(c1.skipped); eq(w.focused, host); eq(lease.focusIndex, 2)
        local c2 = ctx()
        hooks["/Script/UINavigation.UINavPCComponent:SimulateSelect"]({}, c2)
        truthy(c2.skipped); eq(activated, 1)
        local c3 = ctx()
        hooks["/Script/UINavigation.UINavPCComponent:SimulateReturn"]({}, c3)
        truthy(c3.skipped); eq(backs, 1)
        local c4 = ctx()
        hooks["/Script/UINavigation.UINavPCComponent:InputKey"]({}, { KeyName = { ToString = function() return "Gamepad_DPad_Left" end } }, 0, 0, c4)
        truthy(c4.skipped); eq(w.focused, host); eq(lease.focusIndex, 1)
        local c5 = ctx()
        hooks["/Script/UINavigation.UINavPCComponent:InputKey"]({}, { KeyName = { ToString = function() return "Enter" end } }, 1, 0, c5)
        truthy(c5.skipped, "released keys are still swallowed; they do not activate twice")
        eq(activated, 1)
        local c6 = ctx()
        hooks["/Script/UINavigation.UINavPCComponent:InputKey"]({}, { KeyName = "Escape" }, 0, 0, c6)
        truthy(c6.skipped); eq(backs, 2)
        truthy(m:release(lease))
        local c7 = ctx()
        hooks["/Script/UINavigation.UINavPCComponent:NavigateInDirection"]({}, 1, 0, c7)
        falsy(c7.skipped, "hooks do nothing once the last panel closes")
        hooks["/Script/UINavigation.UINavPCComponent:SimulateSelect"]({}, c7)
        falsy(c7.skipped); eq(activated, 1)
        truthy(_G.__PNDM_INPUT_OWNERSHIP_HOOKS)
    end)
    for _, n in ipairs(names) do _G[n] = saved[n] end
    assert(ok, err)
end)

-- Integration with api.ui_widgets and api.ui_focus using a mock UMG host.
do
    local function umgWorld()
        local world = { focused = nil, widgets = {}, locks = {}, lockOrder = {}, nextId = 0, nextAddress = 5000,
            modeCalls = {}, cursorCalls = {}, titleSet = {}, titleAllowed = true, created = 0, callbacks = {},
            warns = {} }
        local function classObj(name)
            return { __name = name, IsValid = function() return true end,
                GetName = function() return name end,
                GetFName = function() return { ToString = function() return name end } end }
        end
        local function newSlot()
            local s = { Padding = { Left = 0, Top = 0, Right = 0, Bottom = 0 }, VerticalAlignment = 2, HorizontalAlignment = 2 }
            function s:SetPadding(v) self.Padding = v end
            function s:SetSize(v) self.Size = v end
            function s:SetHorizontalAlignment(v) self.HorizontalAlignment = v end
            function s:SetVerticalAlignment(v) self.VerticalAlignment = v end
            function s:SetAnchors(v) self.Anchors = v end
            function s:SetAlignment(v) self.Alignment = v end
            function s:SetPosition(v) self.Position = v end
            function s:SetAutoSize(v) self.AutoSize = v end
            function s:SetOffsets(v) self.Offsets = v end
            function s:SetZOrder(v) self.ZOrder = v end
            function s:SetPadding(v) self.Padding = v end
            return s
        end
        local function newWidget(clsName)
            world.created = world.created + 1
            world.nextAddress = world.nextAddress + 1
            local w = { _cls = clsName or "Widget", _address = world.nextAddress, _children = {},
                _visibility = 0, _enabled = true, _text = "", bShowMouseCursor = nil, bIsFocusable = false,
                Font = { Size = 20 }, _id = world.created }
            local props = {}
            setmetatable(w, {
                __index = function(t, k)
                    if props[k] ~= nil then return props[k] end
                    if k == "IsValid" then return function() return true end end
                    if k == "IsInViewport" then return function() return true end end
                    if k == "GetAddress" then return function() return t._address end end
                    if k == "GetFullName" then return function() return "/Game/Test." .. t._cls .. "_" .. t._id end end
                    if k == "GetName" then return function() return t._cls .. "_" .. t._id end end
                    if k == "GetClass" then return function() return classObj(t._cls) end end
                    if k == "GetChildrenCount" then return function() return #t._children end end
                    if k == "GetChildAt" then return function(_, i) return t._children[i + 1] end end
                    if k == "GetVisibility" then return function() return t._visibility end end
                    if k == "GetIsEnabled" then return function() return t._enabled end end
                    if k == "HasKeyboardFocus" then return function() return world.focused == t end end
                    if k == "HasAnyUserFocus" then return function() return world.focused == t end end
                    if k == "HasFocusedDescendants" then return function() return false end end
                    if k == "GetText" then return function() return { ToString = function() return t._text end } end end
                    if k == "ClearChildren" then return function() t._children = {} end end
                    if k == "AddToViewport" then return function() t._inVp = true end end
                    if k == "RemoveFromViewport" then return function() t._inVp = false end end
                    if k == "RemoveFromParent" then return function() end end
                    if k == "SetUserFocus" or k == "SetKeyboardFocus" or k == "SetFocus" then
                        return function(self) world.focused = self end
                    end
                    if k:match("^AddChild") or k == "AddChild" then
                        return function(_, child) t._children[#t._children + 1] = child; return newSlot() end
                    end
                    if k == "OnClicked" or k == "OnValueChanged" then return { Remove = function() return true end } end
                    return function(self, ...)
                        for i = 1, select("#", ...) do
                            local v = select(i, ...)
                            if k == "SetText" then t._text = type(v) == "table" and (v.text or "") or tostring(v or "") end
                            if k == "SetVisibility" then t._visibility = v end
                            if k == "SetIsEnabled" then t._enabled = v end
                            if k == "SetContent" then t.content = v end
                        end
                        return newSlot()
                    end
                end,
                __newindex = function(t, k, v) props[k] = v end,
            })
            world.widgets[#world.widgets + 1] = w
            return w
        end
        world.newWidget = newWidget
        world.classObj = classObj
        local pc = { IsValid = function() return true end, bShowMouseCursor = false }
        function pc:SetShowMouseCursor(v) self.bShowMouseCursor = v; world.cursorCalls[#world.cursorCalls + 1] = v end
        local lockSub = { IsValid = function() return true end }
        function lockSub:AcquireLock(owner, reason, seconds)
            world.nextId = world.nextId + 1
            local id = world.nextId
            world.locks[id] = { reason = tostring(reason), seconds = seconds }
            return { ID = id }
        end
        function lockSub:ReleaseLock(handle)
            local id = type(handle) == "table" and handle.ID or handle
            if world.locks[id] == nil then return false end
            world.locks[id] = nil
            world.lockOrder[#world.lockOrder + 1] = id
            return nil
        end
        function lockSub:IsInputLocked() return next(world.locks) ~= nil end
        world.lockSub = lockSub
        local nav = { IsValid = function() return true end }
        function nav:AllowsAllMenuInput() return world.titleAllowed end
        function nav:SetAllowAllMenuInput(v)
            world.titleSet[#world.titleSet + 1] = v
            world.titleAllowed = v
            return true
        end
        world.nav = nav
        local library = { IsValid = function() return true end }
        function library:Create(host, cls, ownerPc)
            if ownerPc ~= nil then return newWidget("UserWidget") end
            return newWidget("WB_UINavButton_Text_C")
        end
        function library:SetInputModeGameAndUI(p, host) world.modeCalls[#world.modeCalls + 1] = { kind = "gameAndUI", host = host }; world.focused = host; return true end
        function library:SetInputModeGameOnly()
            world.modeCalls[#world.modeCalls + 1] = { kind = "gameOnly" }
            world.focused = nil
            return true
        end
        function library:SetFocusToGameViewport() world.focused = nil; return true end
        world.library = library
        world.pc = pc
        local titleWidget = { IsValid = function() return true end, UINavPC = nav }
        function titleWidget:GetName() return "WB_Title_C_Test" end
        function titleWidget:IsInViewport() return world.titleVisible == true end
        world.titleWidget = titleWidget
        world.globals = {
            StaticFindObject = function(path)
                if path:find("WidgetBlueprintLibrary", 1, true) then return library end
                if path == "/Game/Bacchus/Art/UI/UINav/WB_UINavButton_Text.WB_UINavButton_Text_C" then
                    return classObj("WB_UINavButton_Text_C")
                end
                return newWidget(path:match("%.([%w_]+)$") or path)
            end,
            StaticConstructObject = function(cls, outer, fname)
                local name = type(cls) == "table" and cls.__name or (type(cls) == "string" and cls or "Widget")
                return newWidget(name)
            end,
            FindFirstOf = function(cls)
                if cls == "PlayerController" then return pc end
                if cls == "WB_Title_C" then return titleWidget end
                return nil
            end,
            FindAllOf = function(cls)
                if cls == "BCS_InputLockSubsystem" then return { lockSub } end
                if cls == "WB_Title_C" then return {} end
                return {}
            end,
            FName = function(s) return s end,
            FText = function(s) return { text = tostring(s or ""), ToString = function() return tostring(s or "") end } end,
            RegisterHook = function() return true end,
            NotifyOnNewObject = function() return true end,
            ExecuteWithDelay = function() return true end,
            ExecuteInGameThread = function(fn) fn() end,
            LoopAsync = function() return 1 end,
            RegisterKeyBind = function() return 1 end,
            Key = { ESCAPE = 9, F8 = 10, F9 = 11 },
        }
        for k, v in pairs(world.globals) do rawset(_G, k, v) end
        return world
    end

    test("input ownership: panels/modals overlap, callback errors, disable and Back restore input", function()
        local savedGlobals = {}
        local names = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf", "FName", "FText",
            "RegisterHook", "NotifyOnNewObject", "ExecuteWithDelay", "ExecuteInGameThread", "LoopAsync",
            "RegisterKeyBind", "Key", "__PNDM_UI_WIDGET_BUTTONS", "__PNDM_INPUT_OWNERSHIP", "__PNDM_INPUT_OWNERSHIP_HOOKS" }
        for _, n in ipairs(names) do savedGlobals[n] = rawget(_G, n) end
        ownershipMod.resetShared()
        local world = umgWorld()
        local W = require("api.ui_widgets")
        local UI = require("api.ui_focus")
        local ok, err = pcall(function()
            local modA = { id = "H28PanelA", enabled = true, cleanups = {} }
            local modB = { id = "H28PanelB", enabled = true, cleanups = {} }
            local modC = { id = "H28PanelC", enabled = true, cleanups = {} }
            local ua, ub, uc = W.forMod(modA, {}, nil), W.forMod(modB, {}, nil), W.forMod(modC, {}, nil)
            local fa, fb, fc = UI.forMod(modA, {}, {}).focus, UI.forMod(modB, {}, {}).focus, UI.forMod(modC, {}, {}).focus
            local clicks, errors = 0, 0
            local sharedMgr = ownershipMod.shared
            sharedMgr:observeMode({ kind = "gameOnly" })
            local pa = ua.panel({ title = "Panel A", input = true, pause = false })
            pa:text("Body")
            pa:button("A Button", function() clicks = clicks + 1 end)
            pa:button("A Error", function() errors = errors + 1; error("h28 button boom") end)
            pa:checkbox("A Check", false, function() end)
            pa:slider("A Slider", 0, 10, 5, function() end, 1)
            eq(sharedMgr:lockCount(), 1); eq(#sharedMgr.leases, 1)
            eq(world.pc.bShowMouseCursor, true); eq(world.titleAllowed, true)
            -- drive the panel controls through the real focus API (no title navigation leak)
            eq(world.focused, pa._host, "panel focuses its host")
            eq(sharedMgr:top().focusIndex, 1)
            truthy(fa.navigate("Down")); eq(sharedMgr:top().focusIndex, 2)
            eq(world.focused, pa._host)
            truthy(fa.navigate("Up")); eq(sharedMgr:top().focusIndex, 1)
            truthy(fa.select()); eq(clicks, 1)
            local pb = ub.panel({ title = "Panel B", input = true, pause = false })
            pb:button("B Button", function() clicks = clicks + 10 end)
            eq(sharedMgr:lockCount(), 2); eq(#sharedMgr.leases, 2)
            eq(sharedMgr:top().host, pb._host); eq(world.focused, pb._host)
            truthy(fb.select()); eq(clicks, 11)
            -- closing the older panel out of order keeps the newer panel's lock and focus
            pa:destroy()
            eq(sharedMgr:lockCount(), 1); eq(#sharedMgr.leases, 1)
            eq(sharedMgr:top().host, pb._host); eq(world.focused, pb._host)
            eq(world.titleAllowed, true)
            -- Back closes the top panel and only then restores input
            truthy(fb.back())
            eq(#sharedMgr.leases, 0); eq(sharedMgr:lockCount(), 0)
            eq(world.titleAllowed, true); eq(world.pc.bShowMouseCursor, false)
            eq(world.modeCalls[#world.modeCalls].kind, "gameOnly")
            -- a callback error keeps the panel and lock until it is closed explicitly
            pa = ua.panel({ title = "Panel A2", input = true, pause = false })
            pa:button("Good", function() clicks = clicks + 1 end)
            pa:button("Boom", function() error("h28 callback boom") end)
            eq(sharedMgr:lockCount(), 1); eq(world.titleAllowed, true)
            eq(world.focused, pa._host); eq(sharedMgr:top().focusIndex, 1)
            truthy(fa.navigate("Down")); eq(sharedMgr:top().focusIndex, 2)
            truthy(fa.select()); eq(errors, 0)
            eq(sharedMgr:lockCount(), 1); eq(world.titleAllowed, true)
            eq(world.focused, pa._host)
            truthy(#modA.cleanups > 0, "cleanups are registered")
            -- Back hides the panel, releases its lock and restores game input
            truthy(fa.back())
            eq(sharedMgr:lockCount(), 0); eq(world.titleAllowed, true)
            eq(world.pc.bShowMouseCursor, false)
            -- two overlapping panels and an automatic mod-disable release preserve unrelated locks
            local h = world.lockSub:AcquireLock("gameOwner", "game modal", 60)
            local unrelatedId = h.ID
            local pC = uc.panel({ title = "Panel C", input = true, pause = false })
            pC:button("C Button", function() clicks = clicks + 100 end)
            pa = ua.panel({ title = "Panel A3", input = true, pause = false })
            pa:button("A3 Button", function() clicks = clicks + 1000 end)
            eq(sharedMgr:lockCount(), 2); eq(countLocks(world.locks), 3)
            eq(world.locks[unrelatedId] ~= nil, true)
            modC.enabled = false
            truthy(require("core.ownership").drain(modC.cleanups))
            eq(sharedMgr:lockCount(), 1); eq(countLocks(world.locks), 2)
            eq(world.locks[unrelatedId] ~= nil, true, "unrelated game lock survives mod disable")
            eq(#sharedMgr.leases, 1)
            eq(world.titleAllowed, true)
            eq(sharedMgr:top().host, pa._host); eq(world.focused, pa._host)
            -- explicit removal of the last panel still leaves the unrelated game lock
            pa:destroy()
            eq(sharedMgr:lockCount(), 0); eq(countLocks(world.locks), 1)
            eq(world.locks[unrelatedId] ~= nil, true)
            eq(world.titleAllowed, true); eq(world.pc.bShowMouseCursor, false)
            world.lockSub:ReleaseLock(h)
            eq(world.lockSub:IsInputLocked(), false)
            -- title-visible panel still owns a native lock and routes/activates its control
            world.titleVisible = true
            local titlePanel = ua.panel({ title = "Title Panel", input = true, pause = false })
            titlePanel:button("Title Button", function() clicks = clicks + 1 end)
            eq(sharedMgr:lockCount(), 1); eq(world.titleAllowed, true)
            eq(world.focused, titlePanel._host)
            local beforeTitleClick = clicks
            truthy(fa.select()); eq(clicks, beforeTitleClick + 1)
            truthy(fa.back())
            eq(sharedMgr:lockCount(), 0); eq(world.titleAllowed, true)
            world.titleVisible = false
            -- lock API unavailable fails soft: panel still opens and closes without throwing
            local savedFindAll = _G.FindAllOf
            itemSave = world.lockSub
            _G.FindAllOf = function(cls)
                if cls == "BCS_InputLockSubsystem" then return {} end
                if cls == "WB_Title_C" then return {} end
                return {}
            end
            local missingSub = false
            local savedFindFirst = _G.FindFirstOf
            _G.FindFirstOf = function(cls)
                if cls == "PlayerController" then return world.pc end
                if cls == "WB_Title_C" then return world.titleWidget end
                return nil
            end
            local pMissing = ua.panel({ title = "No Lock API", input = true, pause = false })
            pMissing:button("Still Works", function() clicks = clicks + 1 end)
            truthy(pMissing:isVisible())
            pMissing:destroy()
            eq(sharedMgr:lockCount(), 0); eq(world.titleAllowed, true)
            _G.FindAllOf = savedFindAll
            _G.FindFirstOf = savedFindFirst
            -- Back on a modal message closes it and restores input
            local modal = ua.confirm({ title = "Confirm", text = "Body", pause = false })
            eq(sharedMgr:lockCount(), 1)
            truthy(fa.back())
            falsy(modal:isOpen()); eq(sharedMgr:lockCount(), 0); eq(world.titleAllowed, true)
            -- merged callbacks: returning from title uses the real cleanup path
            modA.enabled = false
            truthy(require("core.ownership").drain(modA.cleanups))
            eq(sharedMgr:lockCount(), 0)
        end)
        ownershipMod.resetShared()
        for _, n in ipairs(names) do rawset(_G, n, savedGlobals[n]) end
        assert(ok, err)
    end)
end

test("input ownership: exact key mapping, press/repeat/release and text editing", function()
    local saved = {}
    local names = { "RegisterHook", "FindAllOf", "FindFirstOf", "StaticFindObject", "FName", "FText",
        "ExecuteInGameThread", "ExecuteWithDelay", "__PNDM_INPUT_OWNERSHIP", "__PNDM_INPUT_OWNERSHIP_HOOKS",
        "__PNDM_UI_TEXT" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    local hooks = {}
    local ok, err = pcall(function()
        _G.RegisterHook = function(path, pre) hooks[path] = pre; return #hooks, #hooks end
        _G.FindAllOf = function() return {} end
        _G.FindFirstOf = function() return nil end
        _G.StaticFindObject = function() return nil end
        _G.FName = function(s) return s end
        _G.ExecuteInGameThread = function(fn) fn() end
        _G.ExecuteWithDelay = function(_, fn) fn() end
        _G.__PNDM_INPUT_OWNERSHIP = nil
        _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
        _G.__PNDM_UI_TEXT = nil
        local w = newWorld()
        local m = w.manager()
        local host, b1, b2 = w.widget("Host"), w.widget("B1"), w.widget("B2")
        local activated, backs, moves = 0, 0, {}
        local lease
        lease = assert(m:acquire({
            owner = "A", host = host, focusFirst = true,
            getFocusables = function() return { b1, b2 } end,
            activate = function() activated = activated + 1 end,
            onBack = function() backs = backs + 1 end,
        }))
        local keyHook = assert(hooks["/Script/UINavigation.UINavPCComponent:InputKey"])
        local function ctx() local c = { skipped = false }; function c:skip() self.skipped = true end; return c end
        local function key(name, event)
            local c = ctx()
            keyHook({}, { KeyName = name }, event, 0, c)
            return c.skipped
        end
        -- exact mapping: SpaceBar press once, held repeat/release do not activate again
        truthy(key("SpaceBar", 0)); eq(activated, 1)
        truthy(key("SpaceBar", 2)); eq(activated, 1)
        truthy(key("SpaceBar", 1)); eq(activated, 1)
        -- fresh press after release activates once again
        truthy(key("SpaceBar", 0)); eq(activated, 2)
        truthy(key("SpaceBar", 1))
        -- shoulders, triggers, special/other faces, BackSpace must not activate/navigate/close
        local beforeIndex = lease.focusIndex
        for _, name in ipairs({ "Gamepad_LeftShoulder", "Gamepad_RightShoulder", "Gamepad_LeftTrigger",
            "Gamepad_RightTrigger", "Gamepad_Special_Left", "Gamepad_Special_Right", "Gamepad_FaceButton_Top",
            "Gamepad_FaceButton_Left", "BackSpace", "BrowserBack", "A", "B", "D", "Space" }) do
            truthy(key(name, 0))
            truthy(key(name, 2))
            truthy(key(name, 1))
        end
        eq(activated, 2); eq(backs, 0); eq(lease.focusIndex, beforeIndex)
        -- exact arrows navigate only the ring
        truthy(key("Right", 0)); truthy(key("Right", 1)); eq(lease.focusIndex == beforeIndex + 1 or (beforeIndex == #m:getFocusables(lease) and lease.focusIndex == 1), true)
        -- text editing: Enter/BackSpace are swallowed but do not activate/close
        _G.__PNDM_UI_TEXT = true
        local activatedBefore, backsBefore = activated, backs
        truthy(key("Enter", 0)); truthy(key("Enter", 1))
        truthy(key("BackSpace", 0)); truthy(key("BackSpace", 1))
        truthy(key("Escape", 0)); truthy(key("Escape", 1))
        eq(activated, activatedBefore); eq(backs, backsBefore)
        _G.__PNDM_UI_TEXT = nil
        -- after editing, Enter activates again; Escape closes once
        truthy(key("Enter", 0)); truthy(key("Enter", 1)); eq(activated, activatedBefore + 1)
        truthy(key("Escape", 0)); truthy(key("Escape", 1)); eq(backs, backsBefore + 1)
        truthy(m:release(lease))
    end)
    for _, n in ipairs(names) do _G[n] = saved[n] end
    assert(ok, err)
end)

test("input ownership: held key and release after close do not leak or close the next layer", function()
    local saved = {}
    local names = { "RegisterHook", "FindAllOf", "FindFirstOf", "StaticFindObject", "FName", "FText",
        "ExecuteInGameThread", "ExecuteWithDelay", "__PNDM_INPUT_OWNERSHIP", "__PNDM_INPUT_OWNERSHIP_HOOKS",
        "__PNDM_UI_TEXT" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    local hooks = {}
    local ok, err = pcall(function()
        _G.RegisterHook = function(path, pre) hooks[path] = pre; return #hooks, #hooks end
        _G.FindAllOf = function() return {} end
        _G.FindFirstOf = function() return nil end
        _G.StaticFindObject = function() return nil end
        _G.FName = function(s) return s end
        _G.ExecuteInGameThread = function(fn) fn() end
        _G.ExecuteWithDelay = function(_, fn) fn() end
        _G.__PNDM_INPUT_OWNERSHIP = nil
        _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
        _G.__PNDM_UI_TEXT = nil
        local w = newWorld()
        local m = w.manager()
        local backs = 0
        local function open(name)
            local lease
            local host, button = w.widget("Host" .. name), w.widget("Btn" .. name)
            lease = assert(m:acquire({
                owner = name, host = host, focusFirst = true,
                getFocusables = function() return { button } end,
                activate = function() end,
                onBack = function() backs = backs + 1; m:release(lease) end,
            }))
            return lease
        end
        local first, second = open("One"), open("Two")
        local keyHook = assert(hooks["/Script/UINavigation.UINavPCComponent:InputKey"])
        local function key(name, event)
            local c = { skipped = false }
            function c:skip() self.skipped = true end
            keyHook({}, { KeyName = name }, event, 0, c)
            return c.skipped
        end
        -- first B press closes only the top panel; repeat/release are consumed and keep the second panel
        truthy(key("Gamepad_FaceButton_Right", 0)); eq(backs, 1); eq(#m.leases, 1)
        truthy(key("Gamepad_FaceButton_Right", 2)); eq(backs, 1)
        truthy(key("Gamepad_FaceButton_Right", 1)); eq(backs, 1); eq(#m.leases, 1)
        -- a fresh press after the release closes the remaining layer once
        truthy(key("Gamepad_FaceButton_Right", 0)); eq(backs, 2); eq(#m.leases, 0)
        -- release after the last close is still swallowed (no leak); a fresh press now reaches the game
        truthy(key("Gamepad_FaceButton_Right", 1))
        falsy(key("Gamepad_FaceButton_Right", 2)); eq(backs, 2)
        falsy(key("Gamepad_FaceButton_Right", 0))
        -- release of a key pressed before open is swallowed without closing anything
        local third = open("Three")
        local c = { skipped = false }
        function c:skip() self.skipped = true end
        keyHook({}, { KeyName = "Gamepad_FaceButton_Right" }, 1, 0, c)
        truthy(c.skipped); eq(#m.leases, 1); eq(backs, 2)
        truthy(m:release(third))
    end)
    for _, n in ipairs(names) do _G[n] = saved[n] end
    assert(ok, err)
end)

test("input ownership: input mode restores prior UIOnly/GameAndUI and preserves unknown mode", function()
    local priorHost = { IsValid = function() return true end }
    local w = newWorld()
    w.inputMode = { kind = "uiOnly", host = priorHost, mouseLock = 1, flushInput = true }
    local m = w.manager()
    local host = w.widget("HostUI")
    local lease = assert(m:acquire({ owner = "A", host = host }))
    eq(w.modeCalls[#w.modeCalls].kind, "gameAndUIEx")
    truthy(m:release(lease))
    local last
    for i = #w.modeCalls, 1, -1 do if w.modeCalls[i].kind ~= "viewport" then last = w.modeCalls[i]; break end end
    eq(last.kind, "uiOnlyEx"); eq(last.host, priorHost); eq(last.mouseLock, 1); eq(last.flushInput, true)

    local w2 = newWorld()
    w2.inputMode = { kind = "gameAndUI", host = priorHost, mouseLock = 2, hideCursor = true, flushInput = true }
    local m2 = w2.manager()
    local l2 = assert(m2:acquire({ owner = "A", host = w2.widget("HostG") }))
    truthy(m2:release(l2))
    local last2
    for i = #w2.modeCalls, 1, -1 do if w2.modeCalls[i].kind ~= "viewport" then last2 = w2.modeCalls[i]; break end end
    eq(last2.kind, "gameAndUIEx"); eq(last2.host, priorHost); eq(last2.mouseLock, 2)
    eq(last2.hideCursor, true); eq(last2.flushInput, true)

    local w3 = newWorld()
    w3.inputMode = nil
    local m3 = w3.manager()
    local l3 = assert(m3:acquire({ owner = "A", host = w3.widget("HostU") }))
    truthy(m3:release(l3))
    local modeCalls = 0
    for _, call in ipairs(w3.modeCalls) do if call.kind ~= "viewport" then modeCalls = modeCalls + 1 end end
    eq(modeCalls, 1, "unknown prior mode is not forced back to GameOnly")
end)

test("input ownership: mode hooks observe game changes and restore UIOnly without self-overwrite", function()
    local saved = {}
    local names = { "RegisterHook", "FindAllOf", "FindFirstOf", "StaticFindObject", "FName", "FText",
        "ExecuteInGameThread", "ExecuteWithDelay", "__PNDM_INPUT_OWNERSHIP", "__PNDM_INPUT_OWNERSHIP_HOOKS" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    local hooks = {}
    local ok, err = pcall(function()
        _G.RegisterHook = function(path, pre) hooks[path] = pre; return #hooks, #hooks end
        _G.FindAllOf = function() return {} end
        _G.FindFirstOf = function() return nil end
        _G.StaticFindObject = function() return nil end
        _G.FName = function(s) return s end
        _G.ExecuteInGameThread = function(fn) fn() end
        _G.ExecuteWithDelay = function(_, fn) fn() end
        _G.__PNDM_INPUT_OWNERSHIP = nil
        _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
        local w = newWorld()
        w.inputMode = nil
        local m = w.manager()
        local l0 = assert(m:acquire({ owner = "Init", host = w.widget("InitHost") }))
        truthy(m:release(l0))
        local modeHook = assert(hooks["/Script/UMG.WidgetBlueprintLibrary:SetInputMode_UIOnlyEx"])
        local priorHost = { IsValid = function() return true end }
        modeHook(w.wbl, w.pc, priorHost, 1, true)
        eq(m.observedMode.kind, "uiOnly"); eq(m.observedMode.host, priorHost)
        local lease = assert(m:acquire({ owner = "A", host = w.widget("Host") }))
        eq(w.modeCalls[#w.modeCalls].kind, "gameAndUIEx")
        eq(m.observedMode.kind, "uiOnly", "manager's own setter must not overwrite observed prior mode")
        truthy(m:release(lease))
        local last
        for i = #w.modeCalls, 1, -1 do if w.modeCalls[i].kind ~= "viewport" then last = w.modeCalls[i]; break end end
        eq(last.kind, "uiOnlyEx"); eq(last.host, priorHost); eq(last.mouseLock, 1); eq(last.flushInput, true)
    end)
    for _, n in ipairs(names) do _G[n] = saved[n] end
    assert(ok, err)
end)

test("input ownership: temporary subsystem loss and replacement retain locks without foreign release", function()
    local w = newWorld()
    local m = w.manager()
    local lease = assert(m:acquire({ owner = "A", host = w.widget("HostLoss") }))
    w.noLock = true
    local ok, err = m:release(lease)
    falsy(ok); contains(err, "input lock subsystem is unavailable")
    eq(#m.pendingLocks, 1); eq(m:lockCount(), 1); eq(w.locks[lease.lockId] ~= nil, true)
    local diag = m:diagnostics()
    eq(#diag.pendingLocks, 1); truthy(diag.pendingLocks[1].nextDelay >= 1000)
    w.noLock = false
    local timer
    for i = 1, #w.scheduled do if w.scheduled[i].ms ~= 250 then timer = table.remove(w.scheduled, i); break end end
    truthy(timer); timer.fn()
    eq(#m.pendingLocks, 0); eq(m:lockCount(), 0); eq(next(w.locks), nil)
    eq(w.lockOrder[1], lease.lockId)

    -- a replaced subsystem with a foreign lock using the same handle id is never released
    local w2 = newWorld()
    local m2 = w2.manager()
    local l2 = assert(m2:acquire({ owner = "B", host = w2.widget("HostReplace") }))
    w2.failRelease = true
    falsy(m2:release(l2))
    eq(#m2.pendingLocks, 1)
    local releaseCalls = 0
    local replacement = { IsValid = function() return true end,
        AcquireLock = function() return { ID = 99 } end }
    function replacement:ReleaseLock(handle)
        releaseCalls = releaseCalls + 1
        return false, "foreign handle must not be released"
    end
    w2.env.findLock = function() return replacement end
    local retry
    for i = 1, #w2.scheduled do if w2.scheduled[i].ms ~= 250 then retry = table.remove(w2.scheduled, i); break end end
    truthy(retry); retry.fn()
    eq(releaseCalls, 0, "no ReleaseLock on the replacement subsystem")
    eq(#m2.pendingLocks, 1, "retained lock survives subsystem replacement")
    eq(m2:lockCount(), 1)
    truthy(w2.locks[l2.lockId] ~= nil)
    local d2 = m2:diagnostics()
    eq(d2.pendingLocks[1].originValid, true)
    contains(tostring(d2.pendingLocks[1].lastError), "replaced")
    truthy(d2.pendingLocks[1].attempts >= 1)
end)

test("input ownership: acquisition failure is reported and recovered when the subsystem returns", function()
    local w = newWorld()
    w.failAcquire = true
    local m = w.manager()
    local lease = assert(m:acquire({ owner = "A", host = w.widget("AcquireHost") }))
    eq(lease.lockHeld, false); eq(#m.pendingAcquires, 1); eq(m:lockCount(), 0)
    truthy(#w.warn >= 1); contains(w.warn[1], "could not acquire")
    local diag = m:diagnostics()
    eq(#diag.pendingAcquires, 1); eq(diag.pendingAcquires[1].active, true)
    local timer
    for i = 1, #w.scheduled do if w.scheduled[i].ms ~= 250 then timer = table.remove(w.scheduled, i); break end end
    truthy(timer, "failed acquisition schedules a retry")
    w.failAcquire = false
    timer.fn()
    eq(#m.pendingAcquires, 0); eq(lease.lockHeld, true); eq(m:lockCount(), 1)
    truthy(w.locks[lease.lockId] ~= nil)
    truthy(m:release(lease)); eq(m:lockCount(), 0); eq(next(w.locks), nil)

    -- closing before recovery cancels the pending acquisition without leaking a later lock
    local w2 = newWorld()
    w2.noLock = true
    local m2 = w2.manager()
    local l2 = assert(m2:acquire({ owner = "B", host = w2.widget("NoLockHost") }))
    eq(#m2.pendingAcquires, 1)
    truthy(m2:release(l2))
    eq(#m2.pendingAcquires, 0)
    w2.noLock = false
    local timer2
    for i = 1, #w2.scheduled do if w2.scheduled[i].ms ~= 250 then timer2 = table.remove(w2.scheduled, i); break end end
    if timer2 then timer2.fn() end
    eq(#m2.pendingAcquires, 0); eq(next(w2.locks), nil); eq(m2:lockCount(), 0)
end)

test("input ownership: partial hook registration retries only missing hooks without duplicates", function()
    local saved = {}
    local names = { "RegisterHook", "FindAllOf", "FindFirstOf", "StaticFindObject", "FName", "FText",
        "ExecuteInGameThread", "ExecuteWithDelay", "__PNDM_INPUT_OWNERSHIP", "__PNDM_INPUT_OWNERSHIP_HOOKS" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    local calls = {}
    local failPath = "/Script/UINavigation.UINavPCComponent:SimulateReturn"
    local failOnce = true
    local registered = 0
    local ok, err = pcall(function()
        _G.RegisterHook = function(path, pre)
            calls[path] = (calls[path] or 0) + 1
            if path == failPath and failOnce then
                failOnce = false
                return nil, "hook rejected"
            end
            registered = registered + 1
            return registered, registered
        end
        _G.FindAllOf = function() return {} end
        _G.FindFirstOf = function() return nil end
        _G.StaticFindObject = function() return nil end
        _G.FName = function(s) return s end
        _G.ExecuteInGameThread = function(fn) fn() end
        _G.ExecuteWithDelay = function(_, fn) fn() end
        _G.__PNDM_INPUT_OWNERSHIP = nil
        _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
        local w = newWorld()
        local m = w.manager()
        local lease = assert(m:acquire({ owner = "A", host = w.widget("HookHost") }))
        eq(m.hooksInstalled, false)
        eq(calls[failPath], 1)
        eq(calls["/Script/UINavigation.UINavPCComponent:InputKey"], 1)
        eq(calls["/Script/UMG.WidgetBlueprintLibrary:SetInputMode_GameOnly"], 1)
        truthy(#w.warn >= 1); contains(w.warn[1], "could not register")
        local diag = m:diagnostics()
        eq(diag.hooks[failPath].registered, false)
        eq(diag.hooks[failPath].attempts, 1)
        contains(tostring(diag.hooks[failPath].lastError), "hook rejected")
        eq(diag.hooks["/Script/UINavigation.UINavPCComponent:InputKey"].registered, true)
        -- retry registers only the failed hook; successful hooks keep one registration
        local timer
        for i = 1, #w.scheduled do if w.scheduled[i].ms ~= 250 then timer = table.remove(w.scheduled, i); break end end
        truthy(timer)
        timer.fn()
        eq(m.hooksInstalled, true)
        eq(calls[failPath], 2)
        for path, count in pairs(calls) do
            if path ~= failPath then eq(count, 1, "duplicate hook registered: " .. path) end
        end
        eq(_G.__PNDM_INPUT_OWNERSHIP_HOOKS, true)
        truthy(m:release(lease))
    end)
    for _, n in ipairs(names) do _G[n] = saved[n] end
    assert(ok, err)
end)


test("input ownership: live RemoteUnrealParam wrappers unwrap InputKey and event values", function()
    local saved = {}
    local names = { "RegisterHook", "FindAllOf", "FindFirstOf", "StaticFindObject", "FName", "FText",
        "ExecuteInGameThread", "ExecuteWithDelay", "__PNDM_INPUT_OWNERSHIP", "__PNDM_INPUT_OWNERSHIP_HOOKS",
        "__PNDM_UI_TEXT" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    local hooks = {}
    local ok, err = pcall(function()
        _G.RegisterHook = function(path, pre) hooks[path] = pre; return #hooks, #hooks end
        _G.FindAllOf = function() return {} end
        _G.FindFirstOf = function() return nil end
        _G.StaticFindObject = function() return nil end
        _G.FName = function(s) return s end
        _G.ExecuteInGameThread = function(fn) fn() end
        _G.ExecuteWithDelay = function(_, fn) fn() end
        _G.__PNDM_INPUT_OWNERSHIP = nil
        _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
        _G.__PNDM_UI_TEXT = nil
        local function wrap(v) return { get = function() return v end } end
        local function keyParam(name)
            -- RemoteUnrealParam(Struct<Key>) -> TStruct.get() -> TStruct.KeyName
            return wrap(wrap({ KeyName = name, get = function() return { KeyName = name } end }))
        end
        local function evParam(ev)
            -- RemoteUnrealParam(Int(ev)) -> integer
            return wrap({ get = function() return ev end })
        end
        local w = newWorld()
        local m = w.manager()
        local activated, backs = 0, 0
        local host, b1, b2 = w.widget("LiveHost"), w.widget("LiveB1"), w.widget("LiveB2")
        local lease
        lease = assert(m:acquire({
            owner = "A", host = host, focusFirst = true,
            getFocusables = function() return { b1, b2 } end,
            activate = function() activated = activated + 1 end,
            onBack = function() backs = backs + 1; if lease then m:release(lease) end end,
        }))
        local keyHook = assert(hooks["/Script/UINavigation.UINavPCComponent:InputKey"])
        local function key(name, ev)
            local c = { skipped = false }
            function c:skip() self.skipped = true end
            keyHook({}, keyParam(name), evParam(ev), wrap(0), c)
            return c.skipped
        end
        -- live-style wrappers reach exact action mapping
        truthy(key("Gamepad_FaceButton_Bottom", 0)); eq(activated, 1)
        truthy(key("Gamepad_FaceButton_Bottom", 2)); eq(activated, 1)
        truthy(key("Gamepad_FaceButton_Bottom", 1)); eq(activated, 1)
        truthy(key("BackSpace", 0)); truthy(key("BackSpace", 1)); eq(activated, 1); eq(backs, 0)
        truthy(key("Gamepad_LeftShoulder", 0)); truthy(key("Gamepad_LeftShoulder", 1)); eq(backs, 0)
        truthy(key("Gamepad_FaceButton_Right", 0)); eq(backs, 1); eq(#m.leases, 0)
        truthy(key("Gamepad_FaceButton_Right", 2)); eq(backs, 1)
        truthy(key("Gamepad_FaceButton_Right", 1)); eq(backs, 1)
        falsy(key("Gamepad_FaceButton_Right", 0)); eq(backs, 1)
        -- text editing preserves BackSpace/Enter/Escape as panel no-ops with wrapped values
        local l2 = assert(m:acquire({ owner = "B", host = w.widget("LiveEditHost"),
            activate = function() activated = activated + 1 end,
            onBack = function() backs = backs + 1 end }))
        _G.__PNDM_UI_TEXT = true
        local a0, b0 = activated, backs
        truthy(key("Enter", 0)); truthy(key("Enter", 1))
        truthy(key("BackSpace", 0)); truthy(key("Escape", 0))
        eq(activated, a0); eq(backs, b0)
        _G.__PNDM_UI_TEXT = nil
        truthy(key("Enter", 0)); eq(activated, a0 + 1)
        truthy(m:release(l2))
    end)
    for _, n in ipairs(names) do _G[n] = saved[n] end
    assert(ok, err)
end)

test("input ownership: nondefault focus index returns to the remaining panel and initial focus", function()
    local w = newWorld()
    local m = w.manager()
    local initial = w.widget("InitialFocus")
    w.focused = initial
    local hostA, a1, a2, a3 = w.widget("HostA"), w.widget("A1"), w.widget("A2"), w.widget("A3")
    local la = assert(m:acquire({
        owner = "A", host = hostA, focusFirst = true,
        getFocusables = function() return { a1, a2, a3 } end,
        activate = function() end,
    }))
    local hostB, b1, b2, b3 = w.widget("HostB"), w.widget("B1"), w.widget("B2"), w.widget("B3")
    local lb = assert(m:acquire({
        owner = "B", host = hostB, focusFirst = true,
        getFocusables = function() return { b1, b2, b3 } end,
        activate = function() end,
    }))
    truthy(m:routeNavigate("Down")); eq(lb.focusIndex, 2)
    truthy(m:release(la))
    eq(m:top(), lb); eq(w.focused, hostB); eq(lb.focusIndex, 2, "returning to the remaining panel keeps its nondefault ring index")
    w.focused = initial
    truthy(m:release(lb))
    eq(w.focused, initial, "closing the last panel restores the original focus")
    eq(lb.focusIndex, 2)
end)

test("input ownership: stale captured keys after lost lease consume repeats/release and allow fresh presses", function()
    local saved = {}
    local names = { "RegisterHook", "RegisterKeyBind", "FindAllOf", "FindFirstOf", "StaticFindObject", "FName",
        "FText", "ExecuteInGameThread", "ExecuteWithDelay", "__PNDM_INPUT_OWNERSHIP", "__PNDM_INPUT_OWNERSHIP_HOOKS",
        "__PNDM_UI_TEXT" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    local hooks = {}
    local ok, err = pcall(function()
        _G.RegisterHook = function(path, pre) hooks[path] = pre; return #hooks, #hooks end
        _G.RegisterKeyBind = nil
        _G.FindAllOf = function() return {} end
        _G.FindFirstOf = function() return nil end
        _G.StaticFindObject = function() return nil end
        _G.FName = function(s) return s end
        _G.ExecuteInGameThread = function(fn) fn() end
        _G.ExecuteWithDelay = function(_, fn) fn() end
        _G.__PNDM_INPUT_OWNERSHIP = nil
        _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
        _G.__PNDM_UI_TEXT = nil
        local w = newWorld()
        local m = w.manager()
        local activated = 0
        local function open(name)
            local host = w.widget("Host" .. name)
            return assert(m:acquire({
                owner = name, host = host, focusFirst = true,
                getFocusables = function() return { w.widget("Btn" .. name) } end,
                activate = function() activated = activated + 1 end,
            })), host
        end
        local function key(name, event)
            local keyHook = hooks["/Script/UINavigation.UINavPCComponent:InputKey"]
            local c = { skipped = false }
            function c:skip() self.skipped = true end
            assert(keyHook, "InputKey hook missing")
            keyHook({}, { KeyName = name }, event, 0, c)
            return c.skipped
        end
        -- lease lost while the key is still held: repeats and the late release are consumed
        local first, firstHost = open("One")
        truthy(key("Gamepad_FaceButton_Bottom", 0)); eq(activated, 1)
        firstHost._valid = false
        w.runScheduled(250)
        eq(#m.leases, 0)
        truthy(key("Gamepad_FaceButton_Bottom", 2)); eq(activated, 1, "still-held repeat does not leak to the game")
        truthy(key("Gamepad_FaceButton_Bottom", 1)); eq(activated, 1, "release after lease loss does not leak")
        falsy(key("Gamepad_FaceButton_Bottom", 0), "a fresh press after release reaches the game")
        eq(activated, 1)
        -- the lost release leaves captured state stale; a fresh press on a new lease must still act
        local second = open("Two")
        truthy(key("Gamepad_FaceButton_Bottom", 0)); eq(activated, 2, "fresh press after a lost release activates")
        truthy(m:release(second))
        w.runScheduled(0) -- next tick clears the per-press route claim, capturedKeys stays stale
        local third = open("Three")
        truthy(key("Gamepad_FaceButton_Bottom", 0)); eq(activated, 3)
        truthy(m:release(third))
        w.runScheduled(0)
        -- release never arrives: release the lease, then a fresh press on the next lease is not swallowed
        local fourth = open("Four")
        truthy(key("Gamepad_FaceButton_Bottom", 0)); eq(activated, 4)
        truthy(m:release(fourth))
        w.runScheduled(0)
        truthy(key("Gamepad_FaceButton_Bottom", 2)); eq(activated, 4, "repeat after a lost release is consumed")
        local fifth = open("Five")
        truthy(key("Gamepad_FaceButton_Bottom", 0)); eq(activated, 5, "fresh press works while the stale release is missing")
        truthy(key("Gamepad_FaceButton_Bottom", 1)); truthy(m:release(fifth))
    end)
    for _, n in ipairs(names) do _G[n] = saved[n] end
    assert(ok, err)
end)

test("input ownership: missing RegisterHook on first acquire retries during the active lease once available", function()
    local saved = {}
    local names = { "RegisterHook", "RegisterKeyBind", "FindAllOf", "FindFirstOf", "StaticFindObject", "FName",
        "FText", "ExecuteInGameThread", "ExecuteWithDelay", "__PNDM_INPUT_OWNERSHIP", "__PNDM_INPUT_OWNERSHIP_HOOKS",
        "__PNDM_UI_TEXT" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    local hookCalls, keyCalls = {}, {}
    local ok, err = pcall(function()
        _G.RegisterHook = nil
        _G.RegisterKeyBind = nil
        _G.FindAllOf = function() return {} end
        _G.FindFirstOf = function() return nil end
        _G.StaticFindObject = function() return nil end
        _G.FName = function(s) return s end
        _G.ExecuteInGameThread = function(fn) fn() end
        _G.ExecuteWithDelay = function(_, fn) fn() end
        _G.__PNDM_INPUT_OWNERSHIP = nil
        _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
        _G.__PNDM_UI_TEXT = nil
        local w = newWorld()
        local m = w.manager()
        local lease = assert(m:acquire({ owner = "A", host = w.widget("MissingRegHost") }))
        eq(m.hooksInstalled, false, "missing RegisterHook keeps hooks pending")
        local timer
        for i, item in ipairs(w.scheduled) do if item.ms == 1000 then timer = item; break end end
        truthy(timer, "missing RegisterHook schedules a nonblocking retry")
        -- while still unavailable, the retry stays pending with backoff and never blocks the game thread
        _G.ExecuteWithDelay = function(ms, fn) w.scheduled[#w.scheduled + 1] = { ms = ms, fn = fn } end
        w.runScheduled(1000)
        eq(m.hooksInstalled, false)
        local retry
        for i = #w.scheduled, 1, -1 do if w.scheduled[i].ms == 2000 then retry = table.remove(w.scheduled, i); break end end
        truthy(retry, "second retry uses exponential backoff")
        local hooks = {}
        _G.RegisterHook = function(path, pre) hookCalls[path] = (hookCalls[path] or 0) + 1; hooks[path] = pre; return #hookCalls, #hookCalls end
        _G.RegisterKeyBind = function(key, fn) keyCalls[key] = (keyCalls[key] or 0) + 1; return keyCalls[key] end
        retry.fn()
        eq(m.hooksInstalled, true)
        eq(_G.__PNDM_INPUT_OWNERSHIP_HOOKS, true)
        local hookCount, keyCount = 0, 0
        for _, n in pairs(hookCalls) do hookCount = hookCount + 1; eq(n, 1, "no duplicate hook registration") end
        for _, n in pairs(keyCalls) do keyCount = keyCount + 1; eq(n, 1, "no duplicate key-bind registration") end
        eq(hookCount, 7); truthy(keyCount >= 6)
        eq(m.hookStates["/Script/UINavigation.UINavPCComponent:InputKey"].attempts, 1)
        -- acquiring again while hooks are installed registers nothing again
        local other = assert(m:acquire({ owner = "B", host = w.widget("OtherHost") }))
        for _, n in pairs(hookCalls) do eq(n, 1) end
        for _, n in pairs(keyCalls) do eq(n, 1) end
        truthy(m:release(other)); truthy(m:release(lease))
    end)
    for _, n in ipairs(names) do _G[n] = saved[n] end
    assert(ok, err)
end)

test("input ownership: targets that appear after a zero-target acquire make the first button reachable", function()
    local w = newWorld()
    local m = w.manager()
    local host = w.widget("Host")
    local a1, a2, a3 = w.widget("A1"), w.widget("A2"), w.widget("A3")
    local targets = {}
    local activated = {}
    local lease = assert(m:acquire({
        owner = "A", host = host, focusFirst = true,
        getFocusables = function() return targets end,
        activate = function(widget) activated[#activated + 1] = widget._name end,
    }))
    eq(lease.focusIndex, 0, "zero-target acquire records the empty sentinel")
    eq(w.focused, host)
    -- The footer/list controls become available later; refresh and navigation must agree.
    targets = { a1, a2, a3 }
    truthy(m:refresh(lease))
    eq(lease.focusIndex, 1, "refresh selects the first newly available target")
    eq(w.focused, host)
    -- A fresh zero-target panel moving forward for the first time reaches target 1, not target 2.
    local host2 = w.widget("Host2")
    local late = {}
    local lease2 = assert(m:acquire({
        owner = "Late", host = host2, focusFirst = true,
        getFocusables = function() return late end,
        activate = function(widget) activated[#activated + 1] = widget._name end,
    }))
    eq(lease2.focusIndex, 0)
    late = { a1, a2, a3 }
    truthy(m:routeNavigate("Down"))
    eq(lease2.focusIndex, 1, "first navigation from zero must land on the first target")
    eq(w.focused, host2)
    truthy(m:routeSelect()); w.flushDeferred()
    eq(activated[1], "A1", "activation agrees with the first target")
    truthy(m:routeNavigate("Down")); eq(lease2.focusIndex, 2)
    truthy(m:routeSelect()); w.flushDeferred()
    eq(activated[2], "A2")
    truthy(m:routeNavigate("Down")); eq(lease2.focusIndex, 3)
    truthy(m:release(lease2))
    -- Starting from zero with reverse navigation selects the last target.
    local lease3 = assert(m:acquire({
        owner = "Reverse", host = w.widget("Host3"), focusFirst = true,
        getFocusables = function() return late end,
        activate = function(widget) activated[#activated + 1] = widget._name end,
    }))
    truthy(m:release(lease3))
    local host4 = w.widget("Host4")
    local late4 = {}
    local lease4 = assert(m:acquire({
        owner = "ReverseDelayed", host = host4, focusFirst = true,
        getFocusables = function() return late4 end,
    }))
    eq(lease4.focusIndex, 0)
    late4 = { a1, a2, a3 }
    truthy(m:routeNavigate("Up"))
    eq(lease4.focusIndex, 3, "first reverse navigation from zero lands on the last target")
    truthy(m:release(lease4))
    eq(w.focused, host, "closing newer panels restores the first panel host")
    truthy(m:release(lease))
    eq(w.focused, nil)
end)
