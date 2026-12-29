-- Mods panel: pre-build after injection, show-only opening, incremental rebuilds (mock UMG host).
local test, eq = T.test, T.eq
local truthy, falsy = T.truthy, T.falsy

local function newHost()
    local H = { widgets = {}, jobs = {}, delays = {}, printed = {}, hooks = {}, notifies = {}, created = 0, counter = 0 }
    local classObj = function(name)
        return setmetatable({ __name = name }, { __index = function(t, k)
            if k == "IsValid" then return function() return true end end
            if k == "GetFName" then return function() return { ToString = function() return name end } end end
            if k == "GetFullName" then return function() return "Class " .. name end end
        end })
    end
    local methods = {}
    local function newWidget(cname, fname)
        H.counter = H.counter + 1
        local id = H.counter
        local w = { __class = cname, __id = id, __fname = fname, __kids = {}, __calls = {} }
        local props = {}
        setmetatable(w, {
            __index = function(t, k)
                if props[k] ~= nil then return props[k] end
                if k == "IsValid" then return function() return true end end
                if k == "GetIsEnabled" then return function() return t.enabled ~= false end end
                if k == "GetAddress" then return function() return id end end
                if k == "GetFullName" then return function() return "W_" .. id end end
                if k == "GetClass" then return function() return classObj(cname) end end
                if k == "GetFName" then return function() return { ToString = function() return fname or ("w" .. id) end } end end
                if k == "GetName" then return function() return fname or ("w" .. id) end end
                if k == "GetChildrenCount" then return function() return #t.__kids end end
                if k == "GetChildAt" then return function(_, i) return t.__kids[i + 1] end end
                if k == "GetVisibility" then return function() return t.visibility end end
                if k == "RemoveFromParent" then return function()
                    local parent = t.__parent
                    if parent and parent.__kids then
                        for i = #parent.__kids, 1, -1 do
                            if parent.__kids[i] == t then table.remove(parent.__kids, i) end
                        end
                    end
                    t.__parent = nil
                end end
                if k == "GetScrollOffset" then return function() return 0 end end
                if k == "Slot" then return nil end
                if k == "Button Style" then
                    local st = { Normal = { ResourceObject = classObj("Tex"), DrawAs = 2 }, Hovered = { ResourceObject = classObj("Tex2"), DrawAs = 2 }, Pressed = {} }
                    props[k] = st
                    return st
                end
                if type(k) == "string" and k:match("^[A-Z]") then
                    return function(self, ...)
                        t.__calls[k] = (t.__calls[k] or 0) + 1
                        if k == "SetText" then t.text = (...).text end
                        if k == "SetVisibility" then t.visibility = (...) end
                        if k == "SetIsEnabled" then t.enabled = (...) end
                        if k == "SetColorAndOpacity" then t.color = (...) end
                        if k == "SetContent" then t.content = (...) end
                        if k:match("^AddChildTo") or k == "AddChild" then
                            local kid = (...)
                            t.__kids[#t.__kids + 1] = kid
                            if type(kid) == "table" then kid.__parent = t end
                            return newWidget("Slot")
                        end
                        if k == "ClearChildren" then t.__kids = {} end
                        return newWidget("Slot")
                    end
                end
                return nil
            end,
            __newindex = function(t, k, v) props[k] = v; if k == "Button Style" then end end,
        })
        props.UINavPC = nil
        H.widgets[#H.widgets + 1] = w
        return w
    end
    H.newWidget = newWidget
    H.classObj = classObj
    return H
end

local function install(H)
    local saved = {}
    local names = { "RegisterHook", "NotifyOnNewObject", "ExecuteInGameThread", "ExecuteWithDelay", "FindAllOf",
        "FindFirstOf", "RegisterKeyBind", "StaticFindObject", "StaticConstructObject", "FName", "FText", "print", "Key", "LoopAsync", "PNDM" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    if H.PNDM ~= nil then _G.PNDM = H.PNDM end
    _G.print = function(s) H.printed[#H.printed + 1] = tostring(s) end
    _G.FName = function(s) return { ToString = function() return s end } end
    _G.FText = function(s) return { text = s, ToString = function() return s end } end
    _G.Key = { ESCAPE = 9, F8 = 10, F9 = 11 }
    _G.RegisterHook = function(path, cb) H.hooks[path] = cb; return 1, 1 end
    _G.NotifyOnNewObject = function(path, cb) H.notifies[path] = cb; return 1 end
    _G.ExecuteInGameThread = function(f) H.jobs[#H.jobs + 1] = f end
    _G.ExecuteWithDelay = function(ms, f) H.delays[#H.delays + 1] = { ms = ms, f = f } end
    local nextLock, locks = 0, {}
    local lockSub = { IsValid = function() return true end }
    function lockSub:AcquireLock(owner, reason, seconds)
        nextLock = nextLock + 1
        locks[nextLock] = { owner = owner, reason = tostring(reason), seconds = seconds }
        return { ID = nextLock }
    end
    function lockSub:ReleaseLock(handle)
        local id = type(handle) == "table" and handle.ID or handle
        if locks[id] == nil then return false end
        locks[id] = nil
        return true
    end
    function lockSub:IsInputLocked() return next(locks) ~= nil end
    H.lockSub, H.locks = lockSub, locks
    _G.FindAllOf = function(cls)
        if cls == "BCS_InputLockSubsystem" then return { lockSub } end
        return {}
    end
    _G.FindFirstOf = function() return nil end
    _G.RegisterKeyBind = function(k, mods, cb)
        if type(mods) == "function" and cb == nil then cb = mods end
        if type(k) == "table" then k, cb = k[1], k[2] end
        H.keybinds = H.keybinds or {}
        H.keybinds[k] = cb
        if k == _G.Key.ESCAPE then H.escape = cb end
        return 1
    end
    _G.LoopAsync = function() return 1 end
    _G.StaticFindObject = function(path)
        if path:find("WidgetBlueprintLibrary", 1, true) then
            return { IsValid = function() return true end, Create = function(_, owner, cls)
                H.created = H.created + 1
                return H.newWidget(cls and cls.__name or "Btn")
            end }
        end
        return H.classObj(path:match("%.([%w_]+)$") or path)
    end
    _G.StaticConstructObject = function(cls, outer, fname)
        H.created = H.created + 1
        return H.newWidget(cls.__name, fname and fname.ToString() or nil)
    end
    return function()
        require("core.input_ownership").shared:releaseAll()
        for _, n in ipairs(names) do _G[n] = saved[n] end
    end
end

local function runJobs(H, limit)
    local n = 0
    while #H.jobs > 0 and n < (limit or 10000) do
        local f = table.remove(H.jobs, 1)
        f()
        n = n + 1
    end
    return n
end

local function mockRegistry(extra)
    local R = { enabledCalls = 0, mods = {
        { id = "Alpha", name = "Alpha", version = "1.0", author = "me", state = "loaded", enabled = true, compat = "ok",
          settings = { { key = "speed", type = "number", default = 1, step = 1 },
            { key = "note", type = "string", default = "abc", maxLength = 12 } }, warnings = {} },
        { id = "Beta", name = "Beta", version = "0.2", author = "you", state = "disabled", enabled = false, compat = "ok",
          settings = {}, warnings = {} },
        { id = "Gamma", name = "Gamma", version = "2.0", state = "loaded", enabled = true, compat = "ok", settings = {}, warnings = {} },
    }, values = {} }
    function R.list() return R.mods end
    function R.get(id) for _, m in ipairs(R.mods) do if m.id == id then return m end end end
    function R.getSetting(id, key) return R.values[id .. "." .. key] end
    function R.setSetting(id, key, v) R.values[id .. "." .. key] = v; return true end
    function R.setEnabled(id, b) R.enabledCalls = R.enabledCalls + 1; R.get(id).enabled = b; R.get(id).state = b and "loaded" or "disabled" end
    function R.restartRequired() return false end
    function R.onChange(fn) R.cb = fn end
    function R.fireTitleScreen() end
    return R
end

-- boots the menu on a fake title screen and runs everything up to "prebuilt"
local function takeDelay(H, ms)
    for i, d in ipairs(H.delays) do
        if d.ms == ms then return table.remove(H.delays, i) end
    end
end

-- Run queued jobs and delays until nothing runnable remains (or only skipped delays remain).
-- Delays are taken in deadline order (smallest ms first), like the native timer wheel.
local function drain(H, opts)
    opts = opts or {}
    for _ = 1, 3000 do
        runJobs(H)
        local idx, best
        for i, d in ipairs(H.delays) do
            local ok = true
            if opts.maxMs and d.ms > opts.maxMs then ok = false end
            if opts.skip and opts.skip[d.ms] then ok = false end
            if ok and (best == nil or d.ms < best) then idx, best = i, d.ms end
        end
        if not idx then break end
        local d = table.remove(H.delays, idx)
        d.f()
        runJobs(H)
    end
end

-- opts.noIdle: stop right after the shell is built, before the idle gate of the prebuild has elapsed
local function boot(opts)
    opts = opts or {}
    local H = newHost()
    H.PNDM = opts.PNDM
    local restore = install(H)
    require("core.input_ownership").resetShared()
    _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
    for _, m in ipairs({ "ui.title_menu" }) do package.loaded[m] = nil end
    -- these globals are installed once per Lua state by the module; reset them for the test
    for _, g in ipairs({ "__PNDM_UI_CLICKHOOK", "__PNDM_UI_ESC", "__PNDM_UI_NEWOBJ", "__PNDM_UI_DISPATCH" }) do _G[g] = nil end
    local R = mockRegistry()
    local menu = require("ui.title_menu")
    menu.init(R)
    local title = H.newWidget("WB_Title_C", "WB_Title_C_0")
    local root = H.newWidget("CanvasPanel", "Root")
    root.GetChildrenCount = function() return 8 end
    root.GetChildAt = function() return H.newWidget("Child", "Other") end
    title.WidgetTree = { RootWidget = root }
    title.Button_Issue = H.newWidget("WB_UINavButton_Text_C", "Button_Issue")
    title.Button_NewGame = H.newWidget("WB_UINavButton_Text_C", "Button_NewGame")
    runJobs(H)
    if opts.missedNotification then
        local cdo = H.newWidget("WB_Title_C", "Default__WB_Title_C")
        _G.FindAllOf = function() return { cdo, title } end
        -- no creation notification: the shortened delayed fallback lookup finds the title
        local fallback = takeDelay(H, 100)
        T.truthy(fallback, "missed titles need a delayed fallback lookup")
        fallback.f()
        runJobs(H)
    else
        H.notifies["/Script/UMG.UserWidget"](title)
    end
    -- The notify callback queues the first injection check on the game thread.
    runJobs(H)
    -- The button is injected right away; the panel shell is built on the next ticks (delay 0).
    if opts.noIdle then
        drain(H, { maxMs = 0, skip = { [100] = true } })
    else
        -- keep the delayed discovery fallback pending so the tests can exercise it explicitly
        drain(H, { skip = { [100] = true } })
    end
    return H, R, restore, title
end

local function findText(H, needle)
    for _, w in ipairs(H.widgets) do
        if type(w.text) == "string" and w.text:find(needle, 1, true) then return w end
    end
end

local function clickLabel(H, label)
    local button = findText(H, label)
    T.truthy(button, "missing " .. label .. " button")
    H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return button end })
    runJobs(H)
    return button
end

test("title menu: panel is prebuilt after injection, hidden, over several ticks", function()
    local H, R, restore = boot()
    local ok, err = pcall(function()
        local joined = table.concat(H.printed)
        T.contains(joined, "injected Mods button + panel")
        T.contains(joined, "panel prebuilt")
        local panel
        for _, w in ipairs(H.widgets) do if w.__fname == "PNDM_Panel" then panel = w end end
        T.truthy(panel, "panel widget not created")
        eq(panel.visibility, 1) -- ESlateVisibility::Collapsed until opened
        T.truthy(findText(H, "Alpha"), "list rows must exist before the panel is opened")
        T.truthy(findText(H, "Enabled"), "detail pane must exist before the panel is opened")
        T.truthy(findText(H, "Open Mods folder"), "open-folder action is missing from the footer")
        -- footer: loader release version and API version are different things
        local foot = findText(H, "PandemoniumLoader v")
        T.truthy(foot, "footer text missing")
        T.contains(foot.text, "PandemoniumLoader v1.1.0")
        T.contains(foot.text, "API " .. require("core.version"))
        T.falsy(foot.text:find("PandemoniumLoader v" .. require("core.version"), 1, true))
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: Mods panel acquires and releases one shared modal lease on open and Back", function()
    local H, R, restore = boot()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local before = #mgr.leases
        clickLabel(H, "Mods")
        eq(#mgr.leases, before + 1, "opening the Mods panel owns one modal lease")
        local function up(fn, name)
            for i = 1, 120 do
                local k, v = debug.getupvalue(fn, i)
                if not k then break end
                if k == name then return v end
            end
        end
        local S = up(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.open)
        T.truthy(S.lease ~= nil, "panel state records its lease")
        clickLabel(H, "Back")
        eq(#mgr.leases, before, "Back closes and releases the lease")
        T.falsy(S.open); T.falsy(S.lease)
        -- reopening and replacing the title releases the old lease before a fresh panel exists
        clickLabel(H, "Mods")
        eq(#mgr.leases, before + 1)
        local old = S
        local title = H.newWidget("WB_Title_C", "WB_Title_C_1")
        local root2 = H.newWidget("CanvasPanel", "Root2")
        root2.GetChildrenCount = function() return 8 end
        root2.GetChildAt = function() return H.newWidget("Child", "Other2") end
        title.WidgetTree = { RootWidget = root2 }
        title.Button_Issue = H.newWidget("WB_UINavButton_Text_C", "Button_Issue2")
        title.Button_NewGame = H.newWidget("WB_UINavButton_Text_C", "Button_NewGame2")
        -- the new title notification injects a fresh title and releases the previous lease
        H.notifies["/Script/UMG.UserWidget"](title)
        drain(H, { skip = { [100] = true } })
        eq(#mgr.leases, before, "replacing the title releases the previous panel lease")
        eq(old.open, false)
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: invalid explicit close and onLost release leases and stop subtitle/welcome state", function()
    local H, R, restore = boot()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local function up(fn, name)
            for i = 1, 120 do
                local k, v = debug.getupvalue(fn, i)
                if not k then break end
                if k == name then return v end
            end
        end
        local before = #mgr.leases
        clickLabel(H, "Mods")
        local S = up(_G.__PNDM_UI_ESCFN, "S")
        local lease = S.lease
        T.truthy(lease)
        S.panel.IsValid = function() return false end
        _G.__PNDM_UI_ESCFN()
        eq(#mgr.leases, before, "explicit close releases its lease even when the panel widget is invalid")
        T.falsy(S.open); T.falsy(S.lease); T.falsy(lease.active)
        -- onLost stops polling/welcome state and collapses/clears the panel safely
        S.panel.IsValid = function() return true end
        clickLabel(H, "Mods")
        S = up(_G.__PNDM_UI_ESCFN, "S")
        lease = S.lease
        T.truthy(lease)
        S.welcomePending = true
        S.pendingOpen = true
        lease.onLost()
        T.falsy(S.open); T.falsy(S.lease); T.falsy(S.pendingOpen); T.falsy(S.welcomePending)
        eq(S.lease, nil)
        eq(S.panel.visibility, 1)
        eq(S.subGhost.text, " ")
        T.truthy(S.menuInput)
        mgr:release(lease)
        eq(#mgr.leases, before)
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: string setting typing, backspace, Enter commit and Escape cancel preserve editing", function()
    local H, R, restore = boot()
    local ok, err = pcall(function()
        local function up(fn, name)
            for i = 1, 120 do
                local k, v = debug.getupvalue(fn, i)
                if not k then break end
                if k == name then return v end
            end
        end
        clickLabel(H, "Mods")
        local S = up(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.open)
        local lease = S.lease
        T.truthy(lease)
        -- open the string setting editor (default "abc") and type through native key binds
        clickLabel(H, "abc")
        eq(_G.__PNDM_UI_TEXT, true)
        _G.__PNDM_UI_ONTEXT("X")
        _G.__PNDM_UI_ONTEXT("Y")
        local shown
        for _, w in ipairs(H.widgets) do
            if w.__class == "WB_UINavButton_Text_C" and type(w.text) == "string" and w.text == "abcxy_" then shown = w end
        end
        T.truthy(shown, "typed characters must be shown in the editor button")
        -- BackSpace edits text; it must not activate/navigate/close the panel
        local leases = #require("core.input_ownership").shared.leases
        _G.__PNDM_UI_ONTEXT("BACKSPACE")
        T.truthy(S.open); T.truthy(lease.active)
        eq(#require("core.input_ownership").shared.leases, leases)
        local backspaced
        for _, w in ipairs(H.widgets) do
            if w.__class == "WB_UINavButton_Text_C" and type(w.text) == "string" and w.text == "abcx_" then backspaced = w end
        end
        T.truthy(backspaced, "BackSpace must remove one character")
        _G.__PNDM_UI_ONTEXT("RETURN")
        eq(_G.__PNDM_UI_TEXT, nil)
        eq(R.values["Alpha.note"], "abcx")
        T.truthy(S.open); T.truthy(lease.active)
        -- reopening and pressing Escape cancels editing without closing the panel or changing the value
        local reopen
        for _, w in ipairs(H.widgets) do
            if w.__class == "WB_UINavButton_Text_C" and type(w.text) == "string" and w.text == "abcx" then reopen = w end
        end
        T.truthy(reopen, "rebuilt detail must show the committed value")
        H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return reopen end })
        runJobs(H)
        eq(_G.__PNDM_UI_TEXT, true)
        _G.__PNDM_UI_ONTEXT("Z")
        _G.__PNDM_UI_ESCFN()
        eq(_G.__PNDM_UI_TEXT, nil)
        eq(R.values["Alpha.note"], "abcx")
        T.truthy(S.open); T.truthy(lease.active)
        -- Escape now closes the panel normally
        _G.__PNDM_UI_ESCFN()
        T.falsy(S.open); T.falsy(lease.active)
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: Open Mods folder calls the native opener and preserves restart notice", function()
    local calls = 0
    local H, R, restore = boot({ PNDM = { version = "1.1.0", openModsFolder = function()
        calls = calls + 1
        return true
    end } })
    local ok, err = pcall(function()
        R.restartRequired = function() return true end
        R.cb()
        T.truthy(findText(H, "Restart the game to apply changes"))
        clickLabel(H, "Open Mods folder")
        eq(calls, 1)
        T.truthy(findText(H, "Restart the game to apply changes"), "success must leave the restart notice visible")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: Open Mods folder displays native failure reason until the panel is reopened", function()
    local calls = 0
    local H, R, restore = boot({ PNDM = { version = "1.1.0", openModsFolder = function()
        calls = calls + 1
        return nil, "permission denied"
    end } })
    local ok, err = pcall(function()
        R.restartRequired = function() return true end
        R.cb()
        clickLabel(H, "Open Mods folder")
        eq(calls, 1)
        local status = findText(H, "Could not open Mods folder: permission denied")
        T.truthy(status, "native failure reason should be visible")
        eq(status.visibility, 3)

        clickLabel(H, "Back")
        clickLabel(H, "Mods")
        T.truthy(findText(H, "Restart the game to apply changes"), "reopening clears the error and restores restart notice")
        T.falsy(findText(H, "Could not open Mods folder"), "old error should clear on reopen")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: opening only shows the panel (no widget creation) on the next tick, no fixed delay", function()
    local H, R, restore, title = boot()
    local ok, err = pcall(function()
        local modsBtn
        for _, w in ipairs(H.widgets) do if w.text == "Mods" then modsBtn = w end end
        T.truthy(modsBtn, "Mods button missing")
        H.delays = {}
        local created = H.created
        -- the click delegate fires: nothing may run inside it, nothing may wait for a timer
        H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return modsBtn end })
        eq(#H.delays, 0, "click must not use ExecuteWithDelay")
        eq(#H.jobs, 1, "click must queue exactly one next-tick job")
        local panel
        for _, w in ipairs(H.widgets) do if w.__fname == "PNDM_Panel" then panel = w end end
        eq(panel.visibility, 1, "panel must not open inside the delegate")
        runJobs(H, 1)
        eq(panel.visibility, 4, "panel must be visible after the next tick")
        eq(H.created, created, "opening must not create any widget")
        for _, d in ipairs(H.delays) do T.truthy(d.ms <= 700, "unexpected long delay " .. tostring(d.ms)) end
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: toggling a mod rebuilds that row and the detail pane, not the whole panel", function()
    local H, R, restore = boot()
    local ok, err = pcall(function()
        local modsBtn
        for _, w in ipairs(H.widgets) do if w.text == "Mods" then modsBtn = w end end
        H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return modsBtn end })
        runJobs(H)
        -- the first "ON"/"OFF" toggle in the detail pane belongs to the selected mod (Alpha)
        local toggle
        for _, w in ipairs(H.widgets) do
            if w.text == "ON" and w.__class == "WB_UINavButton_Text_C" and w.__id > modsBtn.__id and not toggle then
                toggle = w
            end
        end
        T.truthy(toggle)
        local before = H.created
        H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return toggle end })
        runJobs(H, 1)
        -- either the row's toggle or the detail toggle was hit; both go through setEnabled
        eq(R.enabledCalls, 1)
        local made = H.created - before
        T.truthy(made > 0, "the changed mod must be re-rendered")
        -- a full rebuild would create every row (3 mods) again plus the detail pane
        local full = before
        T.truthy(made < full / 2, "rebuilt too much: " .. made .. " of " .. full)
        -- an unrelated refresh (registry change callback without differences) creates nothing
        local c2 = H.created
        R.cb()
        runJobs(H)
        eq(H.created, c2, "no-op change must not rebuild")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: a rejected style write logs an ERROR naming the property", function()
    local H = newHost()
    local restore = install(H)
    local ok, err = pcall(function()
        for _, g in ipairs({ "__PNDM_UI_CLICKHOOK", "__PNDM_UI_ESC", "__PNDM_UI_NEWOBJ", "__PNDM_UI_DISPATCH" }) do _G[g] = nil end
        package.loaded["ui.title_menu"] = nil
        local R = mockRegistry()
        local menu = require("ui.title_menu")
        menu.init(R)
        local title = H.newWidget("WB_Title_C", "WB_Title_C_0")
        local root = H.newWidget("CanvasPanel", "Root")
        root.GetChildrenCount = function() return 8 end
        root.GetChildAt = function() return H.newWidget("Child", "Other") end
        title.WidgetTree = { RootWidget = root }
        local tpl = H.newWidget("WB_UINavButton_Text_C", "Button_Issue")
        title.Button_Issue = tpl
        title.Button_NewGame = H.newWidget("WB_UINavButton_Text_C", "Button_NewGame")
        -- every button created from now on rejects the style write like the native backend would
        local mt = getmetatable(H.newWidget("X"))
        local oldNew = mt.__newindex
        local cls = H.classObj("WB_UINavButton_Text_C")
        local baseCreate = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary").Create
        _G.StaticFindObject = (function(prev)
            return function(path)
                local o = prev(path)
                if path:find("WidgetBlueprintLibrary", 1, true) then
                    return { IsValid = function() return true end, Create = function(_, owner, c)
                        H.created = H.created + 1
                        local w = H.newWidget("WB_UINavButton_Text_C")
                        local m = getmetatable(w)
                        local old = m.__newindex
                        m.__newindex = function(t, k, v)
                            if k == "Button Style" then error("raw struct bytes cannot be written; use a struct table") end
                            old(t, k, v)
                        end
                        return w
                    end }
                end
                return o
            end
        end)(_G.StaticFindObject)
        runJobs(H)
        H.notifies["/Script/UMG.UserWidget"](title)
        drain(H, { skip = { [100] = true } })
        local joined = table.concat(H.printed)
        T.contains(joined, "ERROR: write to 'Button Style'")
        T.contains(joined, "raw struct bytes cannot be written")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: the prebuild waits for a short stable idle gate and never blocks a tick", function()
    local H, R, restore = boot({ noIdle = true })
    local ok, err = pcall(function()
        T.contains(table.concat(H.printed), "injected Mods button + panel")
        local created = H.created
        runJobs(H)
        eq(H.created, created, "no widget may be created before the idle gate")
        T.falsy(table.concat(H.printed):find("panel prebuilt", 1, true), "prebuilt too early")
        local idle = takeDelay(H, 50)
        T.truthy(idle, "the shortened idle gate must be scheduled")
        eq(takeDelay(H, 3000), nil, "no multi-second idle wait may remain")
        -- the delay callback only queues a game-thread job: still nothing created inside it
        idle.f()
        eq(H.created, created, "the delay callback itself must not create widgets")
        runJobs(H) -- stable check 1 of 2: schedules a 16 ms recheck
        eq(H.created, created)
        local again = takeDelay(H, 16)
        T.truthy(again, "the second stability check must be scheduled")
        again.f()
        runJobs(H) -- stable check 2 of 2: queues the first prebuild step on the next tick
        eq(H.created, created, "no row is created in the stability-check tick")
        local step = takeDelay(H, 0)
        T.truthy(step, "the prebuild step must run on the next tick")
        step.f()
        runJobs(H)
        T.truthy(H.created > created, "one prebuild step runs after the idle gate")
        -- one row per tick: the rest is still pending as another 0 ms step
        T.falsy(table.concat(H.printed):find("panel prebuilt", 1, true), "prebuild burst in one tick")
        drain(H, { skip = { [100] = true } })
        T.contains(table.concat(H.printed), "panel prebuilt")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: a title that is still changing postpones the prebuild", function()
    local H, R, restore, title = boot({ noIdle = true })
    local ok, err = pcall(function()
        local created = H.created
        local root = title.WidgetTree.RootWidget
        root.GetChildrenCount = function() return 9 end -- the title built one more child meanwhile
        takeDelay(H, 50).f()
        runJobs(H)
        eq(H.created, created, "not idle: nothing may be created")
        local again = takeDelay(H, 16)
        T.truthy(again, "a recheck must be scheduled")
        again.f()
        runJobs(H) -- first stable check at the new child count
        eq(H.created, created, "still one more stable check is required")
        local third = takeDelay(H, 16)
        T.truthy(third, "a second stability check must be scheduled")
        third.f()
        runJobs(H)
        local step = takeDelay(H, 0)
        T.truthy(step, "stable now: the prebuild step is queued for the next tick")
        step.f()
        runJobs(H)
        T.truthy(H.created > created, "stable now: the prebuild starts")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: stale widget refs stop the prebuild before any engine call", function()
    local H, R, restore = boot({ noIdle = true })
    local ok, err = pcall(function()
        local panel
        for _, w in ipairs(H.widgets) do if w.__fname == "PNDM_Panel" then panel = w end end
        T.truthy(panel)
        local created = H.created
        panel.IsValid = function() return false end -- garbage collected
        takeDelay(H, 50).f()
        runJobs(H)
        eq(H.created, created)
        T.contains(table.concat(H.printed), "ERROR: panel prebuild skipped: widget reference 'panel'")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: refs that go stale in the middle of the prebuild abort the next batch", function()
    local H, R, restore = boot({ noIdle = true })
    local ok, err = pcall(function()
        local panel
        for _, w in ipairs(H.widgets) do if w.__fname == "PNDM_Panel" then panel = w end end
        takeDelay(H, 50).f(); runJobs(H)
        takeDelay(H, 16).f(); runJobs(H)
        takeDelay(H, 0).f(); runJobs(H) -- the first batch (one row, next step queued for the next tick)
        local created = H.created
        panel.IsValid = function() return false end
        local nextStep = takeDelay(H, 0)
        T.truthy(nextStep, "the next prebuild step must be pending")
        nextStep.f(); runJobs(H)
        eq(H.created, created, "no widget may be created after a ref went stale")
        T.contains(table.concat(H.printed), "ERROR: panel prebuild stopped: widget reference 'panel'")
        T.falsy(table.concat(H.printed):find("panel prebuilt", 1, true))
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: welcome uses the voice key, clears on Back and tolerates a missing translation", function()
    local H, _, restore = boot()
    local oldText, oldMedia = package.loaded["api.text"], package.loaded["api.media"]
    local ok, err = pcall(function()
        local key, played, stops, available = nil, nil, 0, true
        package.loaded["api.text"] = { forMod = function()
            return { get = function(id)
                key = id
                if available then return "Å雪" end
            end }
        end }
        package.loaded["api.media"] = { loadSound = function(path)
            return H.newWidget("SoundWave", path:match("([^/]+)$"))
        end }
        local find = StaticFindObject
        _G.StaticFindObject = function(path)
            if not path:find("Default__GameplayStatics", 1, true) then return find(path) end
            return { SpawnSound2D = function(_, _, sound)
                played = sound:GetName()
                return { IsValid = function() return true end, IsPlaying = function() return true end,
                    Stop = function() stops = stops + 1 end }
            end }
        end
        local function click(label)
            local button
            for _, w in ipairs(H.widgets) do
                if w.text == label and w.__class == "WB_UINavButton_Text_C" then button = w; break end
            end
            T.truthy(button, "missing " .. label)
            H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return button end })
            runJobs(H)
        end
        click("Mods")
        T.truthy(played)
        eq(key, played)
        local subtitle = assert(findText(H, "Å"))
        eq(subtitle.text, "Å")
        assert(takeDelay(H, 32)).f()
        runJobs(H)
        eq(subtitle.text, "Å雪")
        click("Back")
        eq(stops, 1)
        eq(subtitle.text, " ")
        available = false
        local previous = played
        click("Mods")
        T.truthy(played ~= previous)
        eq(key, played)
        eq(subtitle.text, " ")
        eq(takeDelay(H, 32), nil)
    end)
    package.loaded["api.text"], package.loaded["api.media"] = oldText, oldMedia
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: delayed title discovery recovers a missed creation notification", function()
    local H, _, restore = boot({missedNotification = true})
    local button = findText(H, "Mods")
    local pending = takeDelay(H, 100)
    restore()
    T.truthy(button)
    eq(pending, nil)
end)

test("title menu: pending lookup stops after normal injection", function()
    local H, _, restore = boot()
    local count = H.created
    assert(takeDelay(H, 100)).f()
    runJobs(H)
    restore()
    eq(H.created, count)
    eq(takeDelay(H, 100), nil)
end)

test("title menu: early open shows panel before building mod rows", function()
    local H, _, restore = boot({noIdle = true})
    local ok, err = pcall(function()
        local button = assert(findText(H, "Mods"))
        local created = H.created
        H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return button end })
        runJobs(H, 1)
        eq(H.created, created, "no row or icon widgets during the open callback")
        T.contains(table.concat(H.printed), "panel opened (prebuilt=false")
        local built = H.created
        drain(H, { skip = { [100] = true } })
        T.contains(table.concat(H.printed), "panel prebuilt")
        T.truthy(H.created > built)
        eq(takeDelay(H, 3000), nil, "no multi-second delay may be pending")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: returning to a new title with the same object path gets a fresh button", function()
    local H, _, restore, title = boot()
    local ok, err = pcall(function()
        local replacement = H.newWidget("WB_Title_C", title:GetName())
        replacement.GetFullName = title.GetFullName
        replacement.WidgetTree = title.WidgetTree
        replacement.Button_Issue = title.Button_Issue
        replacement.Button_NewGame = title.Button_NewGame
        local function notify()
            H.notifies["/Script/UMG.UserWidget"](replacement)
            runJobs(H)
            drain(H, { maxMs = 0, skip = { [100] = true } })
        end
        local before = H.created
        notify()
        T.truthy(H.created > before, "new instance skipped because its name was reused")
        local after = H.created
        notify()
        eq(H.created, after, "duplicate injection on the same instance")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: install button hidden when can_apply is false or PNDM.installUpdate is missing", function()
    local dir = T.tmpdir()
    local statusPath = dir .. "update/update-status.json"
    T.write(statusPath, '{"state":"available","latest_version":"1.4.0","can_apply":false}')
    local H, _, restore = boot({ PNDM = {
        version = "1.3.1",
        paths = { loader = dir },
        installUpdate = function() return true end,
    } })
    local ok, err = pcall(function()
        local notice = findText(H, "Out of date: v1.4.0 available (re-run installer)")
        T.truthy(notice, "fallback notice must be shown when can_apply is false")
        local btn = findText(H, "Install update")
        T.truthy(btn, "install button widget should exist")
        eq(btn.visibility, 1, "install button must stay collapsed when can_apply is false")
    end)
    restore()
    if not ok then error(err, 0) end

    -- can_apply == true without PNDM.installUpdate keeps the button collapsed too.
    T.write(statusPath, '{"state":"available","latest_version":"1.4.0","can_apply":true}')
    local H2, _, restore2 = boot({ PNDM = {
        version = "1.3.1",
        paths = { loader = dir },
    } })
    local ok2, err2 = pcall(function()
        local notice = findText(H2, "Out of date: v1.4.0 available (re-run installer)")
        T.truthy(notice)
        local btn = findText(H2, "Install update")
        eq(btn.visibility, 1, "install button must stay collapsed without PNDM.installUpdate")
    end)
    restore2()
    if not ok2 then error(err2, 0) end
end)

test("title menu: clicking Install v<ver> installs, hides button, and polls installing -> staged", function()
    local dir = T.tmpdir()
    local statusPath = dir .. "update/update-status.json"
    T.write(statusPath, '{"state":"available","latest_version":"1.4.0","can_apply":true}')
    local installCalls = 0
    local H, _, restore = boot({ PNDM = {
        version = "1.3.1",
        paths = { loader = dir },
        installUpdate = function()
            installCalls = installCalls + 1
            return true
        end,
    } })
    local loopCallbacks = {}
    _G.LoopAsync = function(ms, fn)
        loopCallbacks[#loopCallbacks + 1] = { ms = ms, fn = fn }
        return #loopCallbacks
    end
    local ok, err = pcall(function()
        local btn = findText(H, "Install v1.4.0")
        T.truthy(btn, "Install v1.4.0 button must be visible when available and can_apply")
        eq(btn.visibility, 0)
        clickLabel(H, "Mods")
        clickLabel(H, "Install v1.4.0")
        eq(installCalls, 1)
        T.truthy(findText(H, "Installing update..."), "footer must update immediately to Installing update...")
        eq(btn.visibility, 1, "install button must hide while installing")

        -- Transition status file to installing, then run ~480ms worth of 80ms polls.
        T.write(statusPath, '{"state":"installing","latest_version":"1.4.0","can_apply":true}')
        local fastLoop
        for _, l in ipairs(loopCallbacks) do if l.ms == 80 then fastLoop = l.fn end end
        T.truthy(fastLoop, "80ms poll loop missing")
        for _ = 1, 6 do fastLoop() end
        T.truthy(findText(H, "Installing update v1.4.0..."), "poll should show Installing update v1.4.0...")
        eq(btn.visibility, 1)

        -- Transition status file to staged and poll again.
        T.write(statusPath, '{"state":"staged","latest_version":"1.4.0","can_apply":true}')
        for _ = 1, 6 do fastLoop() end
        T.truthy(findText(H, "Update v1.4.0 ready - restart the game to apply"), "poll should show staged banner")
        eq(btn.visibility, 1, "install button must stay collapsed once staged")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: install failure displays error in RED and allows retry when can_apply is true", function()
    local dir = T.tmpdir()
    local statusPath = dir .. "update/update-status.json"
    T.write(statusPath, '{"state":"available","latest_version":"1.4.0","can_apply":true}')
    local attempt = 0
    local H, _, restore = boot({ PNDM = {
        version = "1.3.1",
        paths = { loader = dir },
        installUpdate = function()
            attempt = attempt + 1
            return true
        end,
    } })
    local loopCallbacks = {}
    _G.LoopAsync = function(ms, fn)
        loopCallbacks[#loopCallbacks + 1] = { ms = ms, fn = fn }
        return #loopCallbacks
    end
    local ok, err = pcall(function()
        clickLabel(H, "Mods")
        local btn = findText(H, "Install v1.4.0")
        T.truthy(btn)
        clickLabel(H, "Install v1.4.0")
        eq(attempt, 1)
        eq(btn.visibility, 1)

        local fastLoop
        for _, l in ipairs(loopCallbacks) do if l.ms == 80 then fastLoop = l.fn end end
        T.write(statusPath, '{"state":"error","latest_version":"1.4.0","can_apply":true,"error":"network timeout"}')
        for _ = 1, 6 do fastLoop() end

        local errNotice = findText(H, "Update failed: network timeout")
        T.truthy(errNotice, "error banner must display failure reason")
        eq(btn.visibility, 0, "retry button must reappear when can_apply is true")

        -- Retry succeeds cleanly.
        clickLabel(H, "Install v1.4.0")
        eq(attempt, 2)
        T.write(statusPath, '{"state":"staged","latest_version":"1.4.0","can_apply":true}')
        for _ = 1, 6 do fastLoop() end
        T.truthy(findText(H, "Update v1.4.0 ready - restart the game to apply"))
        eq(btn.visibility, 1)
    end)
    restore()
    if not ok then error(err, 0) end
end)

local function captureUpvalue(fn, name)
    if type(fn) ~= "function" then return nil end
    for i = 1, 100 do
        local key, value = debug.getupvalue(fn, i)
        if not key then break end
        if key == name then return value end
    end
    return nil
end

local function realRoot(H, root, tag)
    local other = {}
    for i = 1, 8 do other[#other + 1] = H.newWidget("Child", "Other" .. (tag or "") .. i) end
    root.GetChildrenCount = function() return #other + #root.__kids end
    root.GetChildAt = function(_, i)
        if i < #other then return other[i + 1] end
        return root.__kids[i - #other + 1]
    end
    return root
end

local function newRealTitle(H, name, tag)
    local title = H.newWidget("WB_Title_C", name)
    local root = realRoot(H, H.newWidget("CanvasPanel", "Root" .. (tag or "")), tag)
    title.WidgetTree = { RootWidget = root }
    title.Button_Issue = H.newWidget("WB_UINavButton_Text_C", "Button_Issue" .. (tag or ""))
    title.Button_NewGame = H.newWidget("WB_UINavButton_Text_C", "Button_NewGame" .. (tag or ""))
    return title, root
end

local function captureModuleToken(name)
    local esc = _G.__PNDM_UI_ESCFN
    local v = captureUpvalue(esc, name)
    if v ~= nil then return v end
    local closeFn = captureUpvalue(esc, "closePanel")
    if type(closeFn) == "function" then
        v = captureUpvalue(closeFn, name)
        if v ~= nil then return v end
    end
    return nil
end

local function manualBoot(opts)
    opts = opts or {}
    local H = newHost()
    H.PNDM = opts.PNDM
    local restore = install(H)
    require("core.input_ownership").resetShared()
    _G.__PNDM_INPUT_OWNERSHIP_HOOKS = nil
    for _, m in ipairs({ "ui.title_menu" }) do package.loaded[m] = nil end
    for _, g in ipairs({ "__PNDM_UI_CLICKHOOK", "__PNDM_UI_ESC", "__PNDM_UI_NEWOBJ", "__PNDM_UI_DISPATCH" }) do _G[g] = nil end
    local R = mockRegistry(opts.mods)
    if opts.mods then R.mods = opts.mods end
    local menu = require("ui.title_menu")
    menu.init(R)
    local title = H.newWidget("WB_Title_C", "WB_Title_C_0")
    local root = H.newWidget("CanvasPanel", "Root")
    local childCount = opts.children or 0
    if opts.realTree then
        realRoot(H, root)
    else
        root.GetChildrenCount = function() return childCount end
        root.GetChildAt = function() return H.newWidget("Child", "Other") end
    end
    title.WidgetTree = { RootWidget = root }
    title.Button_Issue = H.newWidget("WB_UINavButton_Text_C", "Button_Issue")
    title.Button_NewGame = H.newWidget("WB_UINavButton_Text_C", "Button_NewGame")
    runJobs(H)
    return H, R, restore, title, root, function(n) childCount = n end
end

local function titleWithControls()
    local H, R, restore, title, root = manualBoot({ children = 8 })
    local vb0 = H.newWidget("VerticalBox", "VerticalBox_0")
    local del = H.newWidget("WB_UINavButton_Text_C", "Button_DeleteSaveGame")
    del.enabled = false
    local list = {}
    for i = 1, 6 do list[#list + 1] = H.newWidget("Child", "Other" .. i) end
    list[#list + 1] = vb0
    list[#list + 1] = del
    root.GetChildrenCount = function() return #list end
    root.GetChildAt = function(_, i) return list[i + 1] end
    H.pc = H.newWidget("PlayerController", "PC")
    _G.FindFirstOf = function(cls)
        if cls == "PlayerController" then return H.pc end
        return nil
    end
    H.notifies["/Script/UMG.UserWidget"](title)
    runJobs(H)
    drain(H, { skip = { [100] = true } })
    return H, R, restore, title, { vb0 = vb0, del = del }
end

local function inputKey(H, name, event)
    local keys = {}
    for k in pairs(H.hooks) do keys[#keys + 1] = k end
    local hook = assert(H.hooks["/Script/UINavigation.UINavPCComponent:InputKey"], "missing InputKey hook: " .. table.concat(keys, ","))
    local c = { skipped = false }
    function c:skip() self.skipped = true end
    hook({}, { KeyName = name }, event, 0, c)
    return c.skipped
end

local function aboveLease(H)
    local mgr = require("core.input_ownership").shared
    local host = H.newWidget("Host", "AboveHost")
    local b1, b2, b3 = H.newWidget("Btn", "Above1"), H.newWidget("Btn", "Above2"), H.newWidget("Btn", "Above3")
    local clicks = 0
    local lease
    lease = assert(mgr:acquire({
        owner = {}, host = host, focusFirst = true,
        getFocusables = function() return { b1, b2, b3 } end,
        activate = function() clicks = clicks + 1 end,
        onBack = function() mgr:release(lease) end,
    }))
    lease.testClicks = function() return clicks end
    return lease
end

local function countText(H, needle)
    local n = 0
    for _, w in ipairs(H.widgets) do
        if type(w.text) == "string" and w.text == needle then n = n + 1 end
    end
    return n
end

test("title menu: Escape closes only the top lease in keybind/InputKey either order and fresh presses work", function()
    local H, R, restore, title, controls = titleWithControls()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local function up(fn, name)
            for i = 1, 120 do
                local k, v = debug.getupvalue(fn, i)
                if not k then break end
                if k == name then return v end
            end
        end
        -- keybind first, then InputKey press/repeat/release for the same physical Escape
        clickLabel(H, "Mods")
        local S = up(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.open); T.truthy(S.lease)
        eq(#mgr.leases, 1)
        local lease2 = aboveLease(H)
        mgr:moveFocus("Down"); eq(lease2.focusIndex, 2, "nondefault focus index on the top panel")
        T.truthy(H.escape, "polled Escape key bind must be registered")
        H.escape(); runJobs(H)
        eq(#mgr.leases, 1, "key bind Escape closes only the top lease"); eq(S.open, true)
        eq(lease2.active, false)
        truthy(inputKey(H, "Escape", 0)); eq(S.open, true, "same-press InputKey must not close the Mods panel")
        truthy(inputKey(H, "Escape", 2)); eq(S.open, true, "held repeat must not close the next layer")
        truthy(inputKey(H, "Escape", 1)); eq(S.open, true)
        H.escape(); runJobs(H)
        eq(#mgr.leases, 0, "fresh Escape closes the Mods panel"); eq(S.open, false)
        eq(controls.vb0.enabled, true); eq(controls.vb0.__calls.SetIsEnabled, 2, "title controls restore once")
        eq(controls.del.enabled, false); eq(controls.del.__calls.SetIsEnabled, nil, "originally disabled control is untouched")
        truthy(inputKey(H, "Escape", 1)); eq(S.open, false)
        falsy(inputKey(H, "Escape", 0), "release after close is consumed and a fresh press reaches the game")

        -- InputKey first, then the polled key bind for the same physical Escape
        clickLabel(H, "Mods")
        S = up(_G.__PNDM_UI_ESCFN, "S")
        lease2 = aboveLease(H)
        mgr:moveFocus("Right"); eq(lease2.focusIndex, 2)
        truthy(inputKey(H, "Escape", 0))
        eq(#mgr.leases, 1, "InputKey closes only the top lease"); eq(S.open, true)
        T.falsy(lease2.active)
        H.escape(); runJobs(H); eq(S.open, true, "same-press key bind must not close the next layer")
        truthy(inputKey(H, "Escape", 2)); eq(S.open, true)
        truthy(inputKey(H, "Escape", 1)); eq(S.open, true)
        truthy(inputKey(H, "Escape", 0))
        eq(#mgr.leases, 0, "fresh InputKey press closes the Mods panel"); eq(S.open, false)
        truthy(inputKey(H, "Escape", 1))
        falsy(inputKey(H, "Escape", 0))

        -- key-bind-only route: held repeat before the release is consumed, then a fresh press works
        while takeDelay(H, 0) do end
        clickLabel(H, "Mods")
        S = up(_G.__PNDM_UI_ESCFN, "S")
        lease2 = aboveLease(H)
        H.escape(); runJobs(H); eq(#mgr.leases, 1)
        H.escape(); runJobs(H); eq(#mgr.leases, 1, "held key-bind repeat must not close the next layer")
        takeDelay(H, 0).f(); runJobs(H)
        H.escape(); runJobs(H)
        eq(#mgr.leases, 0, "fresh key-bind press closes the remaining layer"); eq(S.open, false)
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: lower Mods close/onLost keeps controls suppressed until the last lease and restores once", function()
    local H, R, restore, title, controls = titleWithControls()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local function up(fn, name)
            for i = 1, 120 do
                local k, v = debug.getupvalue(fn, i)
                if not k then break end
                if k == name then return v end
            end
        end
        clickLabel(H, "Mods")
        local S = up(_G.__PNDM_UI_ESCFN, "S")
        local lowerClose = assert(up(_G.__PNDM_UI_ESCFN, "closePanel"))
        eq(controls.vb0.enabled, false, "originally enabled title control is disabled")
        eq(controls.vb0.__calls.SetIsEnabled, 1)
        eq(controls.del.enabled, false); eq(controls.del.__calls.SetIsEnabled, nil)
        local lease2 = aboveLease(H)
        mgr:moveFocus("Down"); eq(lease2.focusIndex, 2)
        -- closing the lower Mods panel out of order must not restore title controls while lease2 remains
        lowerClose(); runJobs(H)
        eq(S.open, false); eq(S.lease, nil)
        eq(#mgr.leases, 1); eq(mgr:top(), lease2); eq(lease2.focusIndex, 2, "top focus index survives lower removal")
        eq(controls.vb0.enabled, false, "title controls stay suppressed until the last lease")
        eq(controls.vb0.__calls.SetIsEnabled, 1)
        eq(lease2.testClicks(), 0)
        truthy(mgr:release(lease2))
        eq(#mgr.leases, 0); eq(controls.vb0.enabled, true)
        eq(controls.vb0.__calls.SetIsEnabled, 2, "original enabled state restored exactly once")
        eq(controls.del.enabled, false); eq(controls.del.__calls.SetIsEnabled, nil)
        T.falsy(S.titleControlsSuppressed)
        truthy(mgr:release(lease2)); eq(controls.vb0.__calls.SetIsEnabled, 2, "repeated release does not restore twice")

        -- watchdog loss of the lower Mods host keeps controls suppressed while another lease remains
        clickLabel(H, "Mods")
        S = up(_G.__PNDM_UI_ESCFN, "S")
        eq(controls.vb0.enabled, false); eq(controls.vb0.__calls.SetIsEnabled, 3)
        local lease3 = aboveLease(H)
        mgr:moveFocus("Right"); eq(lease3.focusIndex, 2)
        S.panel.IsValid = function() return false end
        local idleCheck
        for i = 1, #H.delays do if H.delays[i].ms == 250 then idleCheck = table.remove(H.delays, i); break end end
        local delays = {}
        for _, d in ipairs(H.delays) do delays[#delays + 1] = tostring(d.ms) end
        truthy(idleCheck, "watchdog check must be scheduled for active leases; delays=" .. table.concat(delays, ",") .. " leases=" .. #mgr.leases)
        idleCheck.f(); runJobs(H)
        eq(#mgr.leases, 1); eq(mgr:top(), lease3); eq(lease3.focusIndex, 2)
        falsy(S.open); falsy(S.lease); eq(controls.vb0.enabled, false, "watchdog loss of lower panel keeps controls suppressed")
        eq(controls.vb0.__calls.SetIsEnabled, 3)
        truthy(mgr:release(lease3))
        eq(#mgr.leases, 0); eq(controls.vb0.enabled, true)
        eq(controls.vb0.__calls.SetIsEnabled, 4, "last lease restores original enabled state exactly once")
        eq(controls.del.enabled, false); eq(controls.del.__calls.SetIsEnabled, nil)
        truthy(mgr:release(lease3)); eq(controls.vb0.__calls.SetIsEnabled, 4)
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: a late-ready title is injected on the next tick without a 400 ms poll", function()
    local H, _, restore, title, _, setChildren = manualBoot()
    local ok, err = pcall(function()
        T.eq(takeDelay(H, 400), nil, "a 400 ms tree poll must not be scheduled")
        H.notifies["/Script/UMG.UserWidget"](title)
        H.notifies["/Script/UMG.UserWidget"](title) -- duplicate notification: still one pending chain
        runJobs(H)
        local pending = {}
        for _, d in ipairs(H.delays) do if d.ms == 0 then pending[#pending + 1] = d end end
        eq(#pending, 1, "duplicate notifications must share one next-tick check")
        T.eq(takeDelay(H, 400), nil)
        setChildren(8)
        local d = assert(takeDelay(H, 0))
        d.f()
        runJobs(H)
        T.truthy(findText(H, "Mods"), "button must be injected as soon as the tree is valid")
        eq(countText(H, "Mods"), 1, "exactly one Mods button")
        T.eq(takeDelay(H, 400), nil, "injection must not wait for a 400 ms poll")
        -- a further notification for the same instance never duplicates the button
        H.notifies["/Script/UMG.UserWidget"](title)
        runJobs(H)
        eq(countText(H, "Mods"), 1)
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: a click before the panel shell exists opens it when the shell is ready", function()
    local H, _, restore, title, _, setChildren = manualBoot({ children = 8 })
    local ok, err = pcall(function()
        H.notifies["/Script/UMG.UserWidget"](title)
        runJobs(H)
        local button = assert(findText(H, "Mods"))
        eq(#H.delays >= 1, true)
        -- click while only the button exists (the panel is built on the next tick)
        H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return button end })
        runJobs(H)
        local panel = nil
        for _, w in ipairs(H.widgets) do if w.__fname == "PNDM_Panel" then panel = w end end
        T.falsy(panel, "panel shell is still deferred to the next tick")
        drain(H, { maxMs = 0, skip = { [100] = true } })
        T.contains(table.concat(H.printed), "panel opened (prebuilt=false")
        for _, w in ipairs(H.widgets) do if w.__fname == "PNDM_Panel" then panel = w end end
        T.truthy(panel, "panel shell must be built")
        eq(panel.visibility, 4, "the queued click must show the panel once the shell exists")
        eq(countText(H, "Mods"), 1)
        drain(H, { skip = { [100] = true } })
        T.contains(table.concat(H.printed), "panel prebuilt")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: three mods are prebuilt one row per tick, never in one blocking tick", function()
    local H, _, restore, title, _, setChildren = manualBoot({ children = 8 })
    local ok, err = pcall(function()
        H.notifies["/Script/UMG.UserWidget"](title)
        runJobs(H)
        drain(H, { maxMs = 0, skip = { [100] = true } })
        takeDelay(H, 50).f(); runJobs(H)
        takeDelay(H, 16).f(); runJobs(H)
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S, "menu state must be reachable")
        -- each 0 ms step fills at most one row; detail passes follow the three rows
        local filled = {}
        for step = 1, 3 do
            local d = assert(takeDelay(H, 0), "prebuild step " .. step .. " must be pending")
            d.f(); runJobs(H)
            local n = 0
            for _ in pairs(S.rowSig) do n = n + 1 end
            filled[step] = n
        end
        eq(filled[1], 1, "one row per tick")
        eq(filled[2], 2)
        eq(filled[3], 3)
        T.falsy(table.concat(H.printed):find("panel prebuilt", 1, true), "details/footer still pending")
        drain(H, { skip = { [100] = true } })
        T.contains(table.concat(H.printed), "panel prebuilt")
        local details = 0
        for _ in pairs(S.detailCache) do details = details + 1 end
        T.eq(details, 3, "every mod detail must be prebuilt")
    end)
    restore()
    if not ok then error(err, 0) end
end)

local function reloadButton(H)
    for _, w in ipairs(H.widgets) do
        if w.__class == "WB_UINavButton_Text_C" and (w.text == "Reload" or w.text == "Reloading...") then
            return w
        end
    end
end

local function clickButton(H, button)
    T.truthy(button, "missing button")
    H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return button end })
    runJobs(H)
end

local function reloadJob(steps, result)
    local job = { steps = 0, total = steps or 1, done = false, result = result }
    function job.step()
        job.steps = job.steps + 1
        if job.steps < job.total then return nil, false end
        job.done = true
        return job.result, true
    end
    return job
end

local function driveZeroDelays(H, limit)
    for _ = 1, limit or 200 do
        local d = takeDelay(H, 0)
        if not d then break end
        d.f()
        runJobs(H)
    end
end

local function openPanelForTest(H)
    clickLabel(H, "Mods")
    drain(H, { skip = { [100] = true } })
    T.contains(table.concat(H.printed), "panel prebuilt")
end

test("title menu: Reload action runs one sliced reload on later ticks with visible busy state", function()
    local H, R, restore = boot()
    local ok, err = pcall(function()
        openPanelForTest(H)
        local job = reloadJob(3, { ok = true, status = "reloaded", restartRequired = false,
            reloaded = 2, mods = { "Alpha", "Gamma" }, errors = {} })
        R.startCalls, R.syncCalls = 0, 0
        function R.startReload() R.startCalls = R.startCalls + 1; return job end
        function R.reload() R.syncCalls = R.syncCalls + 1; error("synchronous reload must not run") end
        local btn = assert(reloadButton(H), "Reload button missing from footer")
        eq(btn.text, "Reload")
        clickButton(H, btn)
        -- the click handler only scheduled the first slice; nothing ran synchronously
        eq(R.startCalls, 1)
        eq(R.syncCalls, 0)
        eq(job.steps, 0, "reload work must start on a later tick")
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.reloadNotice and S.reloadNotice.text == "Reloading mods...", "busy state must be visible")
        eq(S.reloadNotice.visibility, 3)
        eq(btn.text, "Reloading...")
        eq(btn.enabled, false, "Reload button must be disabled while busy")
        -- a second click while busy must not queue another reload
        clickButton(H, btn)
        eq(R.startCalls, 1, "duplicate reload request must be ignored")
        eq(S.reloadNotice.text, "Reloading mods...")
        -- toggle and settings are ignored while reload runs
        local toggle
        for _, w in ipairs(H.widgets) do
            if w.text == "ON" and w.__class == "WB_UINavButton_Text_C" and w.__id > btn.__id then toggle = w; break end
        end
        T.truthy(toggle)
        local enabledBefore = R.enabledCalls
        clickButton(H, toggle)
        eq(R.enabledCalls, enabledBefore, "toggle during reload must not mutate the registry")
        local settingCalls = 0
        local origSetSetting = R.setSetting
        function R.setSetting(id, key, v) settingCalls = settingCalls + 1; return origSetSetting(id, key, v) end
        local rightBtn
        for _, w in ipairs(H.widgets) do
            if w.text == ">" and w.__class == "WB_UINavButton_Text_C" and w.__id > btn.__id then rightBtn = w; break end
        end
        T.truthy(rightBtn)
        clickButton(H, rightBtn)
        eq(settingCalls, 0, "settings during reload must not mutate the registry")
        -- first slice: still busy, next slice scheduled
        local d1 = assert(takeDelay(H, 0), "first reload slice must be scheduled")
        d1.f(); runJobs(H)
        eq(job.steps, 1)
        eq(btn.text, "Reloading...")
        eq(S.reloadNotice.text, "Reloading mods...")
        -- remaining slices finish and show affected mods
        driveZeroDelays(H, 20)
        eq(job.steps, 3)
        eq(btn.text, "Reload")
        eq(btn.enabled, true)
        T.truthy(S.reloadNotice.text:find("Reloaded 2 mod(s)", 1, true), S.reloadNotice.text)
        T.contains(S.reloadNotice.text, "Alpha")
        T.contains(S.reloadNotice.text, "Gamma")
        eq(S.reloadNotice.visibility, 3)
        eq(R.enabledCalls, enabledBefore, "toggle stayed ignored during the whole reload")
        local toggleAfter, rightAfter
        for _, w in ipairs(H.widgets) do
            if w.__class == "WB_UINavButton_Text_C" and w.__id > S.reloadBtn.__id then
                if w.text == "ON" then toggleAfter = w end
                if w.text == ">" then rightAfter = w end
            end
        end
        clickButton(H, toggleAfter or toggle)
        eq(R.enabledCalls, enabledBefore + 1, "toggles work again after the reload")
        clickButton(H, rightAfter or rightBtn)
        eq(settingCalls, 1, "settings work again after the reload")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: closing the panel while a reload runs keeps the job and result for reopening", function()
    local H, R, restore = boot()
    local ok, err = pcall(function()
        openPanelForTest(H)
        local job = reloadJob(2, { ok = true, status = "reloaded", restartRequired = false,
            reloaded = 2, mods = { "Alpha", "Gamma" }, errors = {} })
        R.startReload = function() return job end
        local btn = assert(reloadButton(H), "Reload button missing")
        clickButton(H, btn)
        eq(job.steps, 0)
        T.truthy(_G.__PNDM_UI_ESCFN)
        _G.__PNDM_UI_ESCFN() -- Escape closes the panel while the reload is running
        runJobs(H)
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        eq(S.open, false)
        driveZeroDelays(H, 20)
        eq(job.done, true, "reload must finish after the panel is closed")
        T.truthy(S.reloadNotice and S.reloadNotice.text ~= "", "result must be stored for reopening")
        T.contains(S.reloadNotice.text, "Reloaded 2 mod(s)")
        local modsBtn
        for _, w in ipairs(H.widgets) do
            if w.__class == "WB_UINavButton_Text_C" and w.text == "Mods" then modsBtn = w; break end
        end
        T.truthy(modsBtn)
        clickButton(H, modsBtn)
        drain(H, { skip = { [100] = true } })
        eq(S.open, true)
        eq(S.reloadNotice.visibility, 3)
        T.contains(S.reloadNotice.text, "Reloaded 2 mod(s)")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: Reload reports rejected, restart-required and cleanup-failed results in the panel", function()
    local H, R, restore = boot()
    local ok, err = pcall(function()
        openPanelForTest(H)
        local btn = assert(reloadButton(H), "Reload button missing")
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        local function runResult(result)
            R.startReload = function() return reloadJob(1, result) end
            clickButton(H, btn)
            driveZeroDelays(H, 10)
            T.truthy(S.reloadNotice and S.reloadNotice.visibility == 3 and S.reloadNotice.text ~= "",
                "reload result must be visible in the panel")
            return S.reloadNotice.text
        end
        local rejected = runResult({ ok = false, status = "validation_failed", restartRequired = false,
            reason = "mod 'Alpha' syntax error: near '='", errors = { { id = "Alpha", kind = "syntax",
                message = "mod 'Alpha' syntax error: near '='" } } })
        T.contains(rejected, "Reload rejected")
        T.contains(rejected, "Alpha")
        T.contains(rejected, "syntax error")
        eq(btn.text, "Reload")

        local blocked = runResult({ ok = false, status = "restart_required", restartRequired = true,
            reason = "mod 'Beta' pak files changed; restart required", errors = { { id = "Beta", kind = "pak_changed",
                message = "mod 'Beta' pak files changed; restart required" } } })
        T.contains(blocked, "Restart required")
        T.contains(blocked, "Beta")
        T.contains(blocked, "pak")
        eq(btn.text, "Reload")

        local cleanup = runResult({ ok = false, status = "cleanup_failed", restartRequired = true,
            reason = "mod 'Gamma': cleanup failed: boom", reloaded = 1, mods = { "Alpha" }, failed = { "Gamma" },
            errors = { { id = "Gamma", kind = "cleanup_failed", message = "mod 'Gamma': cleanup failed: boom" } } })
        T.contains(cleanup, "cleanup")
        T.contains(cleanup, "Gamma")
        T.contains(cleanup, "Restart required")
        T.contains(cleanup, "Alpha")
        T.contains(cleanup, "(reloaded Alpha)")
        eq(btn.text, "Reload")

        local busy = runResult({ ok = false, status = "busy", restartRequired = false,
            reason = "reload already in progress", errors = {} })
        T.contains(busy, "Reload already in progress")
        eq(btn.text, "Reload")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: Reload activation_failed reports failed ids/errors and healthy peers", function()
    local H, R, restore = boot()
    local ok, err = pcall(function()
        openPanelForTest(H)
        local btn = assert(reloadButton(H), "Reload button missing")
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        R.startReload = function()
            return reloadJob(1, {
                ok = false, status = "activation_failed", restartRequired = false,
                reason = "mod 'Alpha' main.lua failed: alpha boom; mod 'Beta': dependency 'Alpha' failed to load",
                reloaded = 1, mods = { "Gamma" },
                errors = {
                    { id = "Alpha", kind = "activation", message = "mod 'Alpha' main.lua failed: alpha boom" },
                    { id = "Beta", kind = "dependency", message = "mod 'Beta': dependency 'Alpha' failed to load" },
                },
            })
        end
        clickButton(H, btn)
        driveZeroDelays(H, 10)
        local text = S.reloadNotice and S.reloadNotice.text or ""
        truthy(S.reloadNotice and S.reloadNotice.visibility == 3, "activation failure must be visible")
        T.contains(text, "Alpha")
        T.contains(text, "alpha boom")
        T.contains(text, "Beta")
        T.contains(text, "dependency")
        T.contains(text, "Gamma")
        T.contains(text, "reloaded")
        T.truthy(not text:find("Restart required", 1, true), "no restart notice when rollback succeeded: " .. text)
        T.truthy(not text:find("Reloaded %d", 1, false), "activation failure is not a success message: " .. text)
        eq(btn.text, "Reload")
        eq(btn:GetIsEnabled(), true)

        -- If rollback itself failed, the explicit failure may show restart-required.
        R.startReload = function()
            return reloadJob(1, {
                ok = false, status = "activation_failed", restartRequired = true,
                reason = "mod 'Alpha' main.lua failed: alpha boom",
                errors = { { id = "Alpha", kind = "activation", message = "mod 'Alpha' main.lua failed: alpha boom" } },
            })
        end
        clickButton(H, btn)
        driveZeroDelays(H, 10)
        local text2 = S.reloadNotice and S.reloadNotice.text or ""
        T.contains(text2, "Alpha")
        T.contains(text2, "Restart required")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: Reload reports zero mods and still works on a synchronous fallback registry", function()
    local H, R, restore, title = manualBoot({ mods = {}, children = 8 })
    local ok, err = pcall(function()
        H.notifies["/Script/UMG.UserWidget"](title)
        runJobs(H)
        drain(H, { skip = { [100] = true } })
        openPanelForTest(H)
        local btn = assert(reloadButton(H), "Reload button missing with no mods")
        -- a registry with startReload returning a zero-mod result
        R.startReload = function()
            return reloadJob(1, { ok = true, status = "reloaded", restartRequired = false,
                reloaded = 0, mods = {}, errors = {} })
        end
        clickButton(H, btn)
        driveZeroDelays(H, 10)
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.contains(S.reloadNotice.text, "Reloaded 0 mods")
        T.contains(S.reloadNotice.text, "no enabled mods")
        -- fallback: only Registry.reload exists; it runs on a later tick, never in the click handler
        R.startReload = nil
        R.syncCalls = 0
        function R.reload()
            R.syncCalls = R.syncCalls + 1
            return { ok = true, status = "reloaded", restartRequired = false, reloaded = 0, mods = {}, errors = {} }
        end
        clickButton(H, btn)
        eq(R.syncCalls, 0, "synchronous fallback must not run in the click handler")
        local d = assert(takeDelay(H, 0), "fallback reload must be queued on the next tick")
        d.f(); runJobs(H)
        eq(R.syncCalls, 1)
        T.contains(S.reloadNotice.text, "Reloaded 0 mods")
        eq(btn.text, "Reload")
        -- unavailable reload (neither API) still reports in the panel without crashing
        R.reload = nil
        clickButton(H, btn)
        T.contains(S.reloadNotice.text, "Reload unavailable")
        eq(btn.text, "Reload")
    end)
    restore()
    if not ok then error(err, 0) end
end)

local function clickWidget(H, widget)
    T.truthy(widget, "missing clickable widget")
    H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return widget end })
end

-- Inject the Mods button and advance exactly to the shell1/shell2 boundary: shell1 has created the
-- panel (and its list/detail columns), shell2 (footer/notice/count/buttons) is queued for the next tick.
local function stageBoot(opts)
    opts = opts or {}
    local H, R, restore, title, root, setChildren = manualBoot({
        children = 8, realTree = true, mods = opts.mods, PNDM = opts.PNDM,
    })
    H.notifies["/Script/UMG.UserWidget"](title)
    runJobs(H)
    local build = assert(takeDelay(H, 0), "the shell build tick must be scheduled")
    build.f()
    runJobs(H)
    return H, R, restore, title, root, setChildren
end

local function readyBoot(opts)
    local H, R, restore, title, root = stageBoot(opts)
    local shell2 = assert(takeDelay(H, 0), "shell2 must still be pending")
    shell2.f()
    runJobs(H)
    drain(H, { skip = { [100] = true } })
    return H, R, restore, title, root
end

local function countLog(H, needle)
    local n = 0
    for _, line in ipairs(H.printed) do
        if tostring(line):find(needle, 1, true) then n = n + 1 end
    end
    return n
end

local function panelWidget(H)
    for _, w in ipairs(H.widgets) do if w.__fname == "PNDM_Panel" then return w end end
end

test("title menu: shell1/shell2 early click keeps the first click, no refresh failed and a usable footer", function()
    local opened, openFolderCalls = 0, 0
    local H, R, restore = stageBoot({ PNDM = {
        openModsFolder = function() openFolderCalls = openFolderCalls + 1; return true end,
    } })
    local ok, err = pcall(function()
        R.restartRequired = function() return true end
        local mgr = require("core.input_ownership").shared
        local panel = assert(panelWidget(H), "shell1 must have created the panel")
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.panel == panel)
        T.falsy(S.notice, "shell2 has not created the footer/notice yet")
        T.falsy(S.footerSig, "no footer signature may be cached before the footer exists")
        local modsBtn = assert(findText(H, "Mods"), "Mods button missing")
        local before = #mgr.leases
        -- real Mods click handler runs after shell1 while S.notice is still absent
        clickWidget(H, modsBtn)
        runJobs(H)
        local joined = table.concat(H.printed)
        T.falsy(joined:find("refresh failed", 1, true), joined)
        T.falsy(joined:find("click handler error", 1, true), joined)
        T.falsy(joined:find("ERROR:", 1, true), joined)
        eq(S.open, false, "panel must wait for its usable footer")
        eq(S.pendingOpen, true, "the first click must be remembered")
        eq(#mgr.leases, before, "no modal lease before usable footer controls exist")
        eq(S.lease, nil)
        eq(panel.visibility, 1, "panel stays collapsed until it can open completely")
        T.falsy(S.footerSig, "a gated early open must not cache a footer signature")
        -- shell2 now creates the footer; the remembered click opens exactly once
        local shell2 = assert(takeDelay(H, 0), "shell2 must still be pending")
        shell2.f()
        runJobs(H)
        joined = table.concat(H.printed)
        T.falsy(joined:find("refresh failed", 1, true), joined)
        T.falsy(joined:find("ERROR:", 1, true), joined)
        eq(S.open, true)
        eq(panel.visibility, 4)
        eq(#mgr.leases, before + 1, "exactly one lease for the remembered click")
        eq(S.lease ~= nil, true)
        eq(S.pendingOpen, false)
        eq(countLog(H, "panel opened"), 1, "the first click must open once")
        -- footer text/count/buttons are populated and usable after the shell ticks
        local notice = assert(findText(H, "Restart the game to apply changes"), "restart notice missing")
        eq(notice.visibility, 3)
        eq(notice.enabled == false, false)
        local count = assert(findText(H, "PandemoniumLoader v"), "footer count/version missing")
        T.contains(count.text, "3 mods")
        local openFolder = assert(findText(H, "Open Mods folder"), "open-folder button missing")
        local reloadBtn = assert(findText(H, "Reload"), "Reload button missing")
        local back = assert(findText(H, "Back"), "Back button missing")
        for _, b in ipairs({ openFolder, reloadBtn, back }) do
            T.falsy(b.enabled == false, "footer button must be enabled: " .. tostring(b.text))
            T.falsy(b.visibility == 1 or b.visibility == 2, "footer button must not be collapsed")
        end
        -- The modal lease starts on a usable target set and its first navigation reaches the first button.
        H.pc = H.newWidget("PlayerController", "PC")
        _G.FindFirstOf = function(cls)
            if cls == "PlayerController" then return H.pc end
            return nil
        end
        local lease = S.lease
        local targets = mgr:getFocusables(lease)
        T.truthy(#targets >= 2, "usable panel buttons must be focusable")
        eq(lease.focusIndex, 1, "acquire must not store the zero-target sentinel")
        eq(targets[1], openFolder, "first focus target must be the first actionable enabled button")
        for _, w in ipairs(targets) do
            T.falsy(w.text == "Installed Mods", "handlerless pseudo-button must not be focusable")
        end
        truthy(mgr:routeNavigate("Down"))
        eq(lease.focusIndex, 2, "first Down advances from the first actionable target, not beyond it")
        truthy(mgr:routeNavigate("Up"))
        eq(lease.focusIndex, 1)
        -- Activation at the focused index reaches that exact button (Open Mods folder).
        local folderIndex
        for i, w in ipairs(targets) do if w == openFolder then folderIndex = i end end
        eq(folderIndex, 1, "Open Mods folder is the first actionable target")
        truthy(mgr:routeSelect())
        runJobs(H)
        eq(openFolderCalls, 1, "activation of the first target must invoke Open Mods folder")
        -- The prebuild keeps filling rows/details; the footer remains populated and usable.
        drain(H, { skip = { [100] = true } })
        joined = table.concat(H.printed)
        T.contains(joined, "panel prebuilt")
        T.falsy(joined:find("refresh failed", 1, true), joined)
        T.falsy(joined:find("ERROR:", 1, true), joined)
        T.truthy(findText(H, "Alpha"))
        T.truthy(findText(H, "Open Mods folder"))
        T.truthy(findText(H, "Reload"))
        T.truthy(findText(H, "Back"))
        T.falsy(back.enabled == false)
        eq(countLog(H, "panel opened"), 1, "prebuild must not reopen the panel")
        eq(#mgr.leases, before + 1)
        -- Normal Back close still releases the lease and returns the title controls.
        clickWidget(H, back)
        runJobs(H)
        eq(S.open, false); eq(panel.visibility, 1)
        eq(#mgr.leases, before)
        T.falsy(S.lease)
        -- A later normal click opens again with the first focus target.
        clickWidget(H, modsBtn)
        runJobs(H)
        eq(S.open, true); eq(#mgr.leases, before + 1)
        eq(S.lease.focusIndex, 1)
        eq(countLog(H, "panel opened"), 2)
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: old queued click and old widget cannot open or pend a replacement title", function()
    -- Order A: the old queued click runs before the new title notification/injection.
    local H, R, restore, oldTitle = readyBoot()
    local mgr = require("core.input_ownership").shared
    local ok, err = pcall(function()
        local oldBtn = assert(findText(H, "Mods"))
        local oldS = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H, oldBtn) -- queues the old handler job
        local replacement, newRoot = newRealTitle(H, "WB_Title_C_1", "_A")
        H.notifies["/Script/UMG.UserWidget"](replacement)
        -- old click runs, then injection replaces and tears down the old title
        runJobs(H)
        drain(H, { skip = { [100] = true } })
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.title == replacement, "replacement title must own the menu")
        eq(S.open, false, "old click must not leave the new title open")
        eq(S.pendingOpen, false, "old click must not pend the new title")
        eq(S.lease, nil)
        eq(#mgr.leases, 0, "no lease may survive or belong to the new title")
        eq(oldS.open, false, "old title must be closed by replacement")
        eq(oldS.lease, nil)
        T.truthy(findText(H, "Mods"))
        eq(countLog(H, "panel opened"), 1, "only the old title may have opened before replacement")
    end)
    restore()
    if not ok then error(err, 0) end

    -- Order B: the replacement injection runs before the old queued click job.
    local H2, R2, restore2 = readyBoot()
    local mgr2 = require("core.input_ownership").shared
    local ok2, err2 = pcall(function()
        local oldBtn = assert(findText(H2, "Mods"))
        local oldS = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        local openedBefore = countLog(H2, "panel opened")
        clickWidget(H2, oldBtn) -- H2.jobs = [old click job]
        local replacement, newRoot = newRealTitle(H2, "WB_Title_C_1", "_B")
        H2.notifies["/Script/UMG.UserWidget"](replacement) -- appends the async whenReady job
        local injectJob = table.remove(H2.jobs, #H2.jobs)
        T.truthy(injectJob, "whenReady injection job missing")
        injectJob() -- inject the new title synchronously before the old click job runs
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.title == replacement)
        eq(S.open, false)
        runJobs(H2) -- the old queued click job runs now, against the new title
        eq(S.open, false, "old queued click must not open the replacement title")
        eq(S.pendingOpen, false, "old queued click must not pend the replacement title")
        eq(S.lease, nil)
        eq(#mgr2.leases, 0)
        eq(oldS.open, false)
        drain(H2, { skip = { [100] = true } })
        S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        eq(S.open, false, "old queued click must not open after the new shell ticks")
        eq(S.pendingOpen, false)
        eq(S.lease, nil)
        eq(#mgr2.leases, 0)
        eq(countLog(H2, "panel opened"), openedBefore, "old click must not open any title after injection")
        -- An old widget whose name resolves to the new Mods button must also be rejected by identity.
        local newBtn = assert(S.modsBtn, "new title must have its own Mods button")
        local newName = newBtn:GetFullName()
        _G.__PNDM_UI_DISPATCH(newName, oldBtn)
        runJobs(H2)
        eq(S.open, false, "old widget identity must not invoke the new Mods button")
        eq(S.pendingOpen, false)
        eq(S.lease, nil)
        eq(#mgr2.leases, 0)
        -- The new button itself still works normally.
        clickWidget(H2, newBtn)
        runJobs(H2)
        eq(S.open, true, "new click did not open pending=" .. tostring(S.pendingOpen) .. " shell=" .. tostring(S.shellReady) .. " built=" .. tostring(S.built) .. " gen=" .. tostring(S.openGeneration) .. " top=" .. tostring(mgr2:top() == S.lease) .. " jobs=" .. #H2.jobs)
        eq(S.pendingOpen, false)
        eq(#mgr2.leases, 1, "after new click logs=" .. table.concat(H2.printed, "|") .. " lease=" .. tostring(S.lease) .. " mgrCount=" .. tostring(mgr:count()))
        eq(S.lease.focusIndex, 1)
    end)
    restore2()
    if not ok2 then error(err2, 0) end
end)

test("title menu: repeated clicks coalesce to one lease/open and explicit cancel discards pending open", function()
    local H, R, restore = readyBoot()
    local mgr = require("core.input_ownership").shared
    local ok, err = pcall(function()
        local modsBtn = assert(findText(H, "Mods"))
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H, modsBtn)
        clickWidget(H, modsBtn)
        clickWidget(H, modsBtn)
        runJobs(H)
        eq(S.open, true)
        eq(#mgr.leases, 1, "repeated clicks coalesce to exactly one lease")
        eq(countLog(H, "panel opened"), 1, "repeated clicks open only once")
        clickWidget(H, modsBtn)
        runJobs(H)
        eq(#mgr.leases, 1, "click while open must not acquire another lease")
        eq(countLog(H, "panel opened"), 1)
        -- Close and reopen: exactly one more open and lease.
        clickWidget(H, assert(findText(H, "Back")))
        runJobs(H)
        eq(S.open, false); eq(#mgr.leases, 0)
        clickWidget(H, modsBtn)
        runJobs(H)
        eq(S.open, true); eq(#mgr.leases, 1)
        eq(countLog(H, "panel opened"), 2)
    end)
    restore()
    if not ok then error(err, 0) end

    -- Pending open cancelled explicitly before the queued click job runs.
    local H2, R2, restore2 = stageBoot()
    local ok2, err2 = pcall(function()
        local mgr2 = require("core.input_ownership").shared
        local modsBtn = assert(findText(H2, "Mods"))
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(H2.escape, "Escape key bind must be registered")
        T.truthy(H2.keybinds and H2.keybinds[_G.Key.ESCAPE], "Escape key bind callback missing")
        clickWidget(H2, modsBtn) -- queued handler not yet run
        _G.__PNDM_UI_ESCFN() -- explicit Escape cancel discards the queued open
        runJobs(H2)
        eq(S.open, false, "cancelled queued click must not open")
        eq(S.pendingOpen, false, "cancelled queued click must not pend")
        eq(#mgr2.leases, 0)
        local shell2 = assert(takeDelay(H2, 0))
        shell2.f(); runJobs(H2)
        eq(S.open, false, "shell2 must not open a cancelled pending request")
        eq(#mgr2.leases, 0)
        eq(countLog(H2, "panel opened"), 0)
        -- A new click after the explicit cancel works normally.
        clickWidget(H2, modsBtn)
        runJobs(H2)
        eq(S.open, true); eq(#mgr2.leases, 1)
        eq(countLog(H2, "panel opened"), 1)
    end)
    restore2()
    if not ok2 then error(err2, 0) end

    -- Pending open after shell1 is cancelled before shell2 creates the footer.
    local H3, R3, restore3 = stageBoot()
    local ok3, err3 = pcall(function()
        local mgr3 = require("core.input_ownership").shared
        local modsBtn = assert(findText(H3, "Mods"))
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H3, modsBtn)
        runJobs(H3)
        eq(S.pendingOpen, true)
        T.truthy(H3.escape, "Escape key bind must be registered")
        T.truthy(H3.keybinds and H3.keybinds[_G.Key.ESCAPE], "Escape key bind callback missing")
        H3.escape() -- real polled Escape key bind while the panel is closed
        runJobs(H3)
        eq(S.pendingOpen, false, "Escape key bind must cancel the pending open while closed")
        local shell2 = assert(takeDelay(H3, 0))
        shell2.f(); runJobs(H3)
        eq(S.open, false)
        eq(S.pendingOpen, false)
        eq(#mgr3.leases, 0)
        eq(countLog(H3, "panel opened"), 0)
        clickWidget(H3, modsBtn)
        runJobs(H3)
        eq(S.open, true); eq(#mgr3.leases, 1)
    end)
    restore3()
    if not ok3 then error(err3, 0) end
end)

test("title menu: pending click then invalid root/shell abort clears the open and queued handler", function()
    -- Pending click, then the root becomes invalid before shell2: shell2 aborts and clears it.
    local H, R, restore, title = stageBoot()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local modsBtn = assert(findText(H, "Mods"))
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H, modsBtn)
        runJobs(H)
        eq(S.pendingOpen, true)
        eq(S.shellReady, false)
        title.WidgetTree.RootWidget.IsValid = function() return false end
        local shell2 = assert(takeDelay(H, 0))
        shell2.f(); runJobs(H)
        eq(S.shellAborted, true, "invalid root must abort the shell")
        eq(S.pendingOpen, false, "abort must clear a pending open")
        eq(S.open, false)
        eq(S.lease, nil)
        eq(#mgr.leases, 0)
        -- A later click on the aborted title must not re-pend or open.
        clickWidget(H, modsBtn)
        runJobs(H)
        eq(S.pendingOpen, false, "openPanel must not re-pend after abort")
        eq(S.open, false)
        eq(#mgr.leases, 0)
        -- A replacement title still opens normally with its own controls.
        local replacement = newRealTitle(H, "WB_Title_C_1", "_AbortReplace")
        H.notifies["/Script/UMG.UserWidget"](replacement)
        runJobs(H)
        drain(H, { skip = { [100] = true } })
        S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.title == replacement)
        eq(S.open, false)
        clickWidget(H, assert(S.modsBtn))
        runJobs(H)
        eq(S.open, true)
        eq(#mgr.leases, 1)
        eq(S.lease.focusIndex, 1)
    end)
    restore()
    if not ok then error(err, 0) end

    -- A queued click job delivered after the shell abort is discarded (no re-pend/open).
    local H2, R2, restore2, title2 = stageBoot()
    local ok2, err2 = pcall(function()
        local mgr = require("core.input_ownership").shared
        local modsBtn = assert(findText(H2, "Mods"))
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H2, modsBtn) -- queues the click handler job
        title2.WidgetTree.RootWidget.IsValid = function() return false end
        local shell2 = assert(takeDelay(H2, 0))
        shell2.f() -- queues the shell2 wrapper after the click job
        local shell2Wrapper = table.remove(H2.jobs, #H2.jobs)
        shell2Wrapper() -- queues the inner shell2 body
        local shell2Job = table.remove(H2.jobs, #H2.jobs)
        shell2Job() -- abort happens before the queued click handler runs
        eq(S.shellAborted, true)
        eq(S.openGeneration, 1, "abort invalidates queued clicks")
        runJobs(H2) -- old click job now runs against the aborted shell
        eq(S.pendingOpen, false, "queued click after abort must not pend")
        eq(S.open, false)
        eq(S.lease, nil)
        eq(#mgr.leases, 0)
        clickWidget(H2, modsBtn)
        runJobs(H2)
        eq(S.pendingOpen, false)
        eq(S.open, false)
        eq(#mgr.leases, 0)
    end)
    restore2()
    if not ok2 then error(err2, 0) end
end)

test("title menu: shell1/shell2 construction failures clear pending and queued opens", function()
    -- shell1 construction failure with a click already queued before the shell tick.
    local H, R, restore, title = manualBoot({ children = 8, realTree = true })
    local ok, err = pcall(function()
        H.notifies["/Script/UMG.UserWidget"](title)
        runJobs(H) -- inject; buildShell tick is pending
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        local modsBtn = assert(findText(H, "Mods"))
        clickWidget(H, modsBtn) -- queued click before shell1 runs
        local root = title.WidgetTree.RootWidget
        root.AddChildToCanvas = function() error("shell1 boom") end
        local build = assert(takeDelay(H, 0))
        build.f() -- queues buildShell after the click job
        local buildJob = table.remove(H.jobs, #H.jobs)
        buildJob() -- queues the shell1 body
        local shell1Job = table.remove(H.jobs, #H.jobs)
        shell1Job() -- shell1 construction fails and aborts before the click job runs
        eq(S.shellAborted, true, "shell1 construction failure aborts")
        eq(S.pendingOpen, false, "shell1 abort clears pending open")
        runJobs(H) -- queued click runs after abort and must be discarded
        eq(S.pendingOpen, false)
        eq(S.open, false)
        eq(#require("core.input_ownership").shared.leases, 0)
        clickWidget(H, modsBtn)
        runJobs(H)
        eq(S.pendingOpen, false, "no re-pend after shell1 abort")
    end)
    restore()
    if not ok then error(err, 0) end

    -- shell2 construction failure with a pending early click.
    local H2, R2, restore2, title2 = stageBoot()
    local ok2, err2 = pcall(function()
        local mgr = require("core.input_ownership").shared
        local modsBtn = assert(findText(H2, "Mods"))
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H2, modsBtn)
        runJobs(H2)
        eq(S.pendingOpen, true)
        T.truthy(S.content, "shell1 content exists before shell2")
        S.content.AddChildToVerticalBox = function() error("shell2 boom") end
        local shell2 = assert(takeDelay(H2, 0))
        shell2.f(); runJobs(H2)
        T.contains(table.concat(H2.printed), "ERROR: panel shell failed")
        eq(S.shellAborted, true, "shell2 construction failure aborts")
        eq(S.pendingOpen, false, "shell2 abort clears pending open")
        eq(S.open, false)
        eq(S.lease, nil)
        eq(#mgr.leases, 0)
        clickWidget(H2, modsBtn)
        runJobs(H2)
        eq(S.pendingOpen, false)
        eq(S.open, false)
        eq(#mgr.leases, 0)
    end)
    restore2()
    if not ok2 then error(err2, 0) end
end)

test("title menu: stale Back queued before replacement or cancel cannot close the new panel", function()
    -- Old Back click queued before replacement, new title opened, then old job delivered.
    local H, R, restore, title = readyBoot()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local oldMods = assert(findText(H, "Mods"))
        clickWidget(H, oldMods); runJobs(H)
        local oldS = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        eq(oldS.open, true)
        local oldBack = assert(findText(H, "Back"))
        clickWidget(H, oldBack) -- queues old Back handler
        local replacement = newRealTitle(H, "WB_Title_C_1", "_BackReplace")
        H.notifies["/Script/UMG.UserWidget"](replacement)
        local injectJob = table.remove(H.jobs, #H.jobs)
        injectJob() -- inject replacement before the old Back job runs
        local oldBackJob = table.remove(H.jobs, 1)
        T.truthy(oldBackJob, "old Back job must be retained for delivery")
        drain(H, { skip = { [100] = true } }) -- build new shell/prebuild
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.title == replacement)
        eq(S.open, false)
        clickWidget(H, assert(S.modsBtn)); runJobs(H)
        eq(S.open, true); eq(#mgr.leases, 1)
        local closedBefore = countLog(H, "panel closed")
        table.insert(H.jobs, oldBackJob)
        runJobs(H) -- old Back job delivered after new panel opened
        eq(S.open, true, "stale Back after replacement must not close the new panel")
        eq(S.lease ~= nil, true)
        eq(#mgr.leases, 1)
        eq(countLog(H, "panel closed"), closedBefore, "stale Back must not close any panel")
    end)
    restore()
    if not ok then error(err, 0) end

    -- Old Back queued, panel closed/reopened, then the queued Back job runs: generation discards it.
    local H2, R2, restore2 = readyBoot()
    local ok2, err2 = pcall(function()
        local mgr = require("core.input_ownership").shared
        local modsBtn = assert(findText(H2, "Mods"))
        clickWidget(H2, modsBtn); runJobs(H2)
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        local back = assert(findText(H2, "Back"))
        clickWidget(H2, back) -- queued old generation Back
        _G.__PNDM_UI_ESCFN() -- real Escape closes the panel and bumps generation
        eq(S.open, false)
        clickWidget(H2, modsBtn) -- queues new generation open
        runJobs(H2) -- queued Back is discarded, new open executes
        eq(S.open, true, "old Back must not close the reopened panel")
        eq(#mgr.leases, 1)
    end)
    restore2()
    if not ok2 then error(err2, 0) end
end)

test("title menu: zero-target open keeps the first click with a bounded retry until controls are usable", function()
    local H, R, restore = readyBoot()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        local modsBtn = assert(S.modsBtn)
        -- Make every currently built button non-focusable: footerReady is true but targets are zero.
        local saved = {}
        for _, w in ipairs(H.widgets) do
            saved[#saved + 1] = w
            w.GetIsEnabled = function() return false end
        end
        clickWidget(H, modsBtn)
        runJobs(H)
        eq(S.open, false, "zero usable targets must not open an unusable modal panel")
        eq(S.pendingOpen, true, "the first click must stay pending")
        eq(S.openRetryScheduled, true, "a retry must be scheduled instead of losing the click forever")
        eq(S.lease, nil)
        eq(#mgr.leases, 0)
        local retry = assert(takeDelay(H, 0), "the bounded retry waits on the next tick")
        -- Controls become usable; the running retry opens the panel with the remembered click.
        for _, w in ipairs(saved) do w.GetIsEnabled = nil end
        retry.f()
        runJobs(H)
        eq(S.open, true, "the retry must open when usable controls appear")
        eq(S.pendingOpen, false)
        eq(S.openRetryScheduled, false)
        eq(#mgr.leases, 1)
        eq(S.lease.focusIndex, 1)
        eq(countLog(H, "panel opened"), 1, "the remembered click opens exactly once")
        T.truthy(findText(H, "Open Mods folder"))
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: replacement teardown commits the active edit and clears capture/welcome/poll/visibility", function()
    local H, R, restore, title = readyBoot()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H, assert(S.modsBtn))
        runJobs(H)
        eq(S.open, true)
        eq(#mgr.leases, 1)
        -- Start a string edit, type a new value and arm capture/welcome/poll state on the old title.
        local editButton = assert(findText(H, "abc"), "string setting editor missing")
        clickWidget(H, editButton)
        runJobs(H)
        eq(_G.__PNDM_UI_TEXT, true)
        _G.__PNDM_UI_ONTEXT("Z")
        local edited = _G.__PNDM_UI_TEXT
        T.truthy(edited, "edit must still be active before replacement")
        _G.__PNDM_UI_CAPTURE = true
        local pollBefore = captureModuleToken("pollToken")
        local subBefore = captureModuleToken("subToken")
        T.truthy(type(pollBefore) == "number" and type(subBefore) == "number", "module tokens must be observable")
        local oldSub = S.subGhost
        S.welcomePending = true
        local replacement = newRealTitle(H, "WB_Title_C_1", "_Teardown")
        H.notifies["/Script/UMG.UserWidget"](replacement)
        runJobs(H)
        local S2 = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S2 and S2.title == replacement, "replacement title must own the new state")
        -- Valid typed work is committed; active edit/capture/flags are cleared before the new title.
        T.contains(tostring(R.values["Alpha.note"]), "abc", "typed edit must be preserved")
        T.contains(tostring(R.values["Alpha.note"]), "z", "latest typed character must be committed")
        T.falsy(_G.__PNDM_UI_TEXT, "old text edit flag must be cleared")
        T.falsy(_G.__PNDM_UI_CAPTURE, "old capture flag must be cleared")
        eq(oldSub.text, " ", "old subtitle must be cleared")
        local pollAfter = captureModuleToken("pollToken")
        local subAfter = captureModuleToken("subToken")
        eq(pollAfter, pollBefore + 1, "teardown must invalidate the old polling token")
        eq(subAfter, subBefore + 1, "teardown must invalidate the old subtitle typing token")
        T.falsy(S.welcomePending, "old welcome pending must be cleared")
        T.falsy(S.open); eq(S.lease, nil); eq(S.panel.visibility, 1)
        eq(#mgr.leases, 0, "old modal lease must be released by replacement teardown")
        T.truthy(S2.menuInput, "old edit must not leave menu input suspended")
        -- The old capture/edit must not affect Escape on the new title; a normal open still works.
        _G.__PNDM_UI_ESCFN()
        T.falsy(S2.open)
        drain(H, { skip = { [100] = true } })
        S2 = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H, assert(S2.modsBtn))
        runJobs(H)
        eq(S2.open, true, "new title must open normally after replacement teardown")
        eq(#mgr.leases, 1)
        eq(S2.lease.focusIndex, 1)
        T.falsy(table.concat(H.printed):find("refresh failed", 1, true), table.concat(H.printed))
        T.falsy(table.concat(H.printed):find("ERROR:", 1, true), table.concat(H.printed))
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: old deferred Install/Reload/Open folder cannot act on a replacement panel", function()
    local dir = T.tmpdir()
    T.write(dir .. "update/update-status.json", '{"state":"available","latest_version":"1.4.0","can_apply":true}')
    local openCalls, installCalls, reloadCalls = 0, 0, 0
    local H, R, restore = readyBoot({ PNDM = {
        version = "1.3.1",
        paths = { loader = dir },
        openModsFolder = function() openCalls = openCalls + 1; return true end,
        installUpdate = function() installCalls = installCalls + 1; return true end,
    } })
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        R.startReload = function()
            reloadCalls = reloadCalls + 1
            return reloadJob(1, { ok = true, status = "reloaded", restartRequired = false, reloaded = 1, mods = { "Alpha" }, errors = {} })
        end
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H, assert(S.modsBtn)); runJobs(H)
        eq(S.open, true)
        local oldFolder = assert(findText(H, "Open Mods folder"))
        local oldReload = assert(findText(H, "Reload"))
        local oldInstall = assert(findText(H, "Install v1.4.0"))
        -- Queue all three real non-open handlers on the old title before replacement.
        clickWidget(H, oldFolder)
        clickWidget(H, oldReload)
        clickWidget(H, oldInstall)
        local oldJobs = {}
        while #H.jobs > 0 do oldJobs[#oldJobs + 1] = table.remove(H.jobs) end
        eq(#oldJobs, 3, "three old non-open handler jobs must be queued")
        local replacement = newRealTitle(H, "WB_Title_C_1", "_NonOpenReplace")
        H.notifies["/Script/UMG.UserWidget"](replacement)
        local injectJob = table.remove(H.jobs, #H.jobs)
        injectJob()
        drain(H, { skip = { [100] = true } })
        local S2 = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S2 and S2.title == replacement)
        clickWidget(H, assert(S2.modsBtn)); runJobs(H)
        eq(S2.open, true); eq(#mgr.leases, 1)
        local closedBefore = countLog(H, "panel closed")
        for _, job in ipairs(oldJobs) do table.insert(H.jobs, job) end
        runJobs(H)
        eq(openCalls, 0, "old Open Mods folder must not act on the replacement title")
        eq(installCalls, 0, "old Install must not act on the replacement title")
        eq(reloadCalls, 0, "old Reload must not act on the replacement title")
        eq(S2.open, true, "old non-open handlers must not close the replacement panel")
        eq(#mgr.leases, 1)
        eq(countLog(H, "panel closed"), closedBefore)
        T.falsy(table.concat(H.printed):find("refresh failed", 1, true), table.concat(H.printed))
        T.falsy(table.concat(H.printed):find("ERROR:", 1, true), table.concat(H.printed))
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: replacement teardown routes the active edit through the reloadBusy guard and logs the blocked write", function()
    local H, R, restore = readyBoot()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H, assert(S.modsBtn)); runJobs(H)
        clickWidget(H, assert(findText(H, "abc"))); runJobs(H)
        eq(_G.__PNDM_UI_TEXT, true)
        _G.__PNDM_UI_ONTEXT("Z")
        local calls = 0
        local originalSet = R.setSetting
        R.setSetting = function(...) calls = calls + 1; return originalSet(...) end
        R.isReloading = function() return true end
        local replacement = newRealTitle(H, "WB_Title_C_1", "_ReloadBusy")
        H.notifies["/Script/UMG.UserWidget"](replacement)
        runJobs(H)
        local S2 = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S2 and S2.title == replacement)
        eq(calls, 0, "teardown must not bypass reloadBusy with a raw Registry.setSetting")
        T.falsy(R.values["Alpha.note"], "blocked replacement edit must not mutate the setting")
        local joined = table.concat(H.printed)
        T.contains(joined, "setSetting Alpha.note blocked: reload in progress")
        T.falsy(_G.__PNDM_UI_TEXT, "old edit flag clears even when the guarded commit is blocked")
        T.falsy(_G.__PNDM_UI_CAPTURE)
        eq(S.open, false); eq(S.lease, nil); eq(S.panel.visibility, 1)
        eq(#mgr.leases, 0, "replacement teardown still releases the old lease")
        T.falsy(joined:find("refresh failed", 1, true), joined)
        T.falsy(joined:find("ERROR:", 1, true), joined)
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: zero-target retry stops after the bounded 120 ticks and logs the stop", function()
    local H, R, restore = readyBoot()
    local ok, err = pcall(function()
        local mgr = require("core.input_ownership").shared
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        local saved = {}
        for _, w in ipairs(H.widgets) do
            saved[#saved + 1] = w
            w.GetIsEnabled = function() return false end
        end
        clickWidget(H, assert(S.modsBtn)); runJobs(H)
        eq(S.pendingOpen, true); eq(S.openRetryScheduled, true)
        eq(S.openRetryCount, 1)
        drain(H, { maxMs = 0, skip = { [100] = true } })
        eq(S.open, false, "exhausted zero-target retry must not open an unusable panel")
        eq(S.pendingOpen, false, "exhaustion must clear the pending open")
        eq(S.openRetryScheduled, false)
        eq(S.openRetryCount, nil)
        eq(S.lease, nil); eq(#mgr.leases, 0)
        T.falsy(takeDelay(H, 0), "exhausted retry must stop scheduling next-tick attempts")
        local joined = table.concat(H.printed)
        T.contains(joined, "ERROR: panel open stopped: no usable controls")
        T.falsy(joined:find("refresh failed", 1, true), joined)
        -- Once controls are usable again, a fresh click starts a new bounded retry/open.
        for _, w in ipairs(saved) do w.GetIsEnabled = nil end
        clickWidget(H, assert(S.modsBtn)); runJobs(H)
        eq(S.open, true); eq(#mgr.leases, 1); eq(S.lease.focusIndex, 1)
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: shell1 invalid title/root aborts clear pending and refuse later re-pending", function()
    for _, field in ipairs({ "root", "title" }) do
        local H, R, restore, title = manualBoot({ children = 8, realTree = true })
        local ok, err = pcall(function()
            local mgr = require("core.input_ownership").shared
            H.notifies["/Script/UMG.UserWidget"](title)
            runJobs(H) -- inject; buildShell tick pending
            local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
            local modsBtn = assert(findText(H, "Mods"))
            clickWidget(H, modsBtn) -- queue click before shell1
            local build = assert(takeDelay(H, 0))
            build.f()
            local buildJob = table.remove(H.jobs, #H.jobs)
            buildJob() -- queues shell1 body after the click job
            if field == "root" then
                title.WidgetTree.RootWidget.IsValid = function() return false end
            else
                title.IsValid = function() return false end
            end
            runJobs(H) -- click sets pending; shell1 abort clears it
            eq(S.shellAborted, true, field .. " invalid must abort shell1")
            eq(S.pendingOpen, false, field .. " invalid must clear pending")
            eq(S.open, false); eq(S.lease, nil); eq(#mgr.leases, 0)
            clickWidget(H, modsBtn); runJobs(H)
            eq(S.pendingOpen, false, field .. " abort must refuse re-pending")
            eq(S.open, false); eq(#mgr.leases, 0)
        end)
        restore()
        if not ok then error(err, 0) end
    end
end)

test("title menu: replacement teardown stops real welcome audio and invalidates a pending subtitle timer", function()
    local H, R, restore = readyBoot()
    local oldText, oldMedia = package.loaded["api.text"], package.loaded["api.media"]
    local ok, err = pcall(function()
        local stops, spawned = 0, 0
        package.loaded["api.text"] = { forMod = function()
            return { get = function() return "Å雪" end }
        end }
        package.loaded["api.media"] = { loadSound = function(path)
            return H.newWidget("SoundWave", path:match("([^/]+)$"))
        end }
        local find = StaticFindObject
        _G.StaticFindObject = function(path)
            if not path:find("Default__GameplayStatics", 1, true) then return find(path) end
            return { SpawnSound2D = function()
                spawned = spawned + 1
                return { IsValid = function() return true end, IsPlaying = function() return true end,
                    Stop = function() stops = stops + 1 end }
            end }
        end
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H, assert(S.modsBtn)); runJobs(H)
        eq(spawned, 1, "opening an already-built panel must play the real welcome audio")
        local subStep = assert(takeDelay(H, 32), "welcome subtitle typing schedules the next character timer")
        local oldSub = S.subGhost
        eq(oldSub.text, "Å", "first subtitle character should be shown before replacement")
        local pollBefore = captureModuleToken("pollToken")
        local subBefore = captureModuleToken("subToken")
        local replacement = newRealTitle(H, "WB_Title_C_1", "_Welcome")
        H.notifies["/Script/UMG.UserWidget"](replacement)
        runJobs(H)
        local S2 = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S2 and S2.title == replacement)
        eq(stops, 1, "replacement teardown must stop the real welcome voice component")
        eq(oldSub.text, " ", "replacement teardown clears the old subtitle")
        eq(captureModuleToken("pollToken"), pollBefore + 1, "poll token must be invalidated")
        eq(captureModuleToken("subToken"), subBefore + 1, "subtitle token must be invalidated")
        -- The already scheduled old subtitle timer runs after replacement and must do nothing.
        subStep.f(); runJobs(H)
        eq(oldSub.text, " ", "old subtitle timer must not type after replacement")
        drain(H, { skip = { [100] = true } })
        S2 = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        eq(S2.subGhost.text, " ", "old subtitle timer must not touch the new title")
        T.falsy(table.concat(H.printed):find("refresh failed", 1, true), table.concat(H.printed))
    end)
    package.loaded["api.text"], package.loaded["api.media"] = oldText, oldMedia
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: a reload still finishes in a rebuilt title and shows its result in the new panel", function()
    local H, R, restore, title = boot()
    local ok, err = pcall(function()
        openPanelForTest(H)
        local job = reloadJob(6, { ok = true, status = "reloaded", restartRequired = false,
            reloaded = 3, mods = { "Alpha", "Beta", "Gamma" }, errors = {} })
        R.startReload = function() return job end
        local btn = assert(reloadButton(H), "Reload button missing")
        clickButton(H, btn)
        eq(R.startReload and job.steps, 0)
        -- rebuild the title while the reload is queued/running
        local replacement = H.newWidget("WB_Title_C", title:GetName())
        replacement.GetFullName = title.GetFullName
        replacement.WidgetTree = title.WidgetTree
        replacement.Button_Issue = title.Button_Issue
        replacement.Button_NewGame = title.Button_NewGame
        H.notifies["/Script/UMG.UserWidget"](replacement)
        runJobs(H)
        drain(H, { skip = { [100] = true } })
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.title == replacement, "new title must own the menu state")
        T.truthy(S.reloadNotice and S.reloadNotice.visibility == 3, "new panel must show the reload result")
        T.contains(S.reloadNotice.text, "Reloaded 3 mod(s)")
        T.contains(S.reloadNotice.text, "Alpha")
        eq(job.done, true, "reload job must continue across the title rebuild")
        T.truthy(S.reloadBtn, "rebuilt panel must have its Reload button")
        eq(S.reloadBtn.text, "Reload")
        T.falsy(table.concat(H.printed):find("ERROR:", 1, true), table.concat(H.printed))
    end)
    restore()
    if not ok then error(err, 0) end
end)



-- Real UMG shape: WB_Title_C is a UserWidget; VerticalBox_1 is a VerticalBox
-- (UWidget -> UPanelWidget -> UVerticalBox, inheriting Widget:IsInViewport) and
-- PNDM_ModsBox is another VerticalBox. A nested VerticalBox may report false
-- from IsInViewport while the active parent UserWidget is visible. The mirror
-- must therefore gate on the title host and never use child IsInViewport as a
-- permanent stop condition.
local function mirrorSetup(H, title, opts)
    opts = opts or {}
    local VIS_SELFHITINVIS, VIS_HITINVIS = 4, 3
    local state = {
        refX = opts.refX or 20, refOpacity = opts.refOpacity or 0.8,
        childOpacity = opts.childOpacity or 0.4, refVisibility = opts.refVisibility or 0,
        opacity = nil, visibility = nil, mineVisibility = nil,
        position = { X = 0, Y = 30 }, writes = {},
        titleInViewport = opts.titleInViewport == nil and function() return true end or opts.titleInViewport,
        titleVisibility = opts.titleVisibility or function() return 0 end,
        -- Nested children legitimately report false even when the host is visible.
        refInViewport = opts.refInViewport or function() return false end,
        mineInViewport = opts.mineInViewport or function() return false end,
    }
    local calls = { position = 0, child = 0, refVisibility = 0, refInViewport = 0,
        mineInViewport = 0, setOpacity = 0, setVisibility = 0, setPosition = 0,
        titleViewport = 0, titleVisibility = 0 }
    local root = H.newWidget("CanvasPanel", "Root")
    local vb = H.newWidget("VerticalBox", "VerticalBox_1")
    local function dynamicField(w, key, getter)
        local mt = getmetatable(w)
        local previous = mt.__index
        mt.__index = function(t, k)
            if k == key then return getter() end
            return previous(t, k)
        end
    end
    local socialChild = H.newWidget("Child", "SocialChild")
    dynamicField(socialChild, "RenderOpacity", function() return state.childOpacity end)
    socialChild.GetDesiredSize = function() return { X = 100, Y = 40 } end
    socialChild.Slot = { Padding = { Left = 0, Top = 0, Right = 0, Bottom = 0 } }
    dynamicField(vb, "RenderOpacity", function() return state.refOpacity end)
    vb.RenderTransform = { Scale = { X = 1, Y = 1 } }
    vb.RenderTransformPivot = { X = 0.5, Y = 0.5 }
    vb.GetChildrenCount = function() return 1 end
    vb.GetChildAt = function() calls.child = calls.child + 1; return socialChild end
    vb.GetDesiredSize = function() return { X = 300, Y = 400 } end
    vb.GetVisibility = function() calls.refVisibility = calls.refVisibility + 1; return state.refVisibility end
    vb.IsInViewport = function() calls.refInViewport = calls.refInViewport + 1; return state.refInViewport() end
    vb.Slot = {
        GetOffsets = function() return { Left = -70, Top = -540, Right = 292, Bottom = -120 } end,
        GetAlignment = function() return { Y = 0 } end,
        GetPosition = function() calls.position = calls.position + 1; return { X = state.refX } end,
    }
    local list = { vb }
    for i = 2, 8 do list[#list + 1] = H.newWidget("Child", "Other" .. i) end
    local vb0, del
    if opts.controls then
        vb0 = H.newWidget("VerticalBox", "VerticalBox_0")
        del = H.newWidget("WB_UINavButton_Text_C", "Button_DeleteSaveGame")
        del.enabled = false
        list[#list + 1] = vb0
        list[#list + 1] = del
    end
    root.GetChildrenCount = function() return #list end
    root.GetChildAt = function(_, i) return list[i + 1] end
    title.WidgetTree = { RootWidget = root }
    title.Button_Issue = H.newWidget("WB_UINavButton_Text_C", "Button_Issue")
    title.Button_NewGame = H.newWidget("WB_UINavButton_Text_C", "Button_NewGame")
    title.GetVisibility = function() calls.titleVisibility = calls.titleVisibility + 1; return state.titleVisibility() end
    title.IsInViewport = function() calls.titleViewport = calls.titleViewport + 1; return state.titleInViewport() end
    state.loops = {}
    if not opts.noLoopAsync then
        _G.LoopAsync = function(ms, fn)
            local entry = { ms = ms, fn = fn, active = true }
            state.loops[#state.loops + 1] = entry
            return #state.loops
        end
    end
    local function newestBox(previous)
        local best
        for _, w in ipairs(H.widgets) do
            if w.__fname == "PNDM_ModsBox" and (not previous or w.__id > previous.__id) then
                if not best or w.__id > best.__id then best = w end
            end
        end
        return best
    end
    local function prepareMine(box)
        box.IsInViewport = function() calls.mineInViewport = calls.mineInViewport + 1; return state.mineInViewport() end
        box.GetVisibility = function() return state.mineVisibility end
        box.SetRenderOpacity = function(_, value)
            calls.setOpacity = calls.setOpacity + 1; state.opacity = value
            state.writes[#state.writes + 1] = { kind = "opacity", value = value }
        end
        box.SetVisibility = function(_, value)
            calls.setVisibility = calls.setVisibility + 1; state.visibility = value; state.mineVisibility = value
            state.writes[#state.writes + 1] = { kind = "visibility", value = value }
        end
        box.Slot = {
            GetPosition = function() return { X = state.position.X, Y = state.position.Y } end,
            SetPosition = function(_, value)
                calls.setPosition = calls.setPosition + 1; state.position = { X = value.X, Y = value.Y }
                state.writes[#state.writes + 1] = { kind = "position", value = value.X }
            end,
        }
        return box
    end
    local function activeLoop60()
        for i = #state.loops, 1, -1 do
            local entry = state.loops[i]
            if entry.ms == 60 and entry.active then return entry end
        end
    end
    local function lastLoop60()
        for i = #state.loops, 1, -1 do
            if state.loops[i].ms == 60 then return state.loops[i] end
        end
    end
    return { state = state, calls = calls, vb = vb, root = root, list = list,
        vb0 = vb0, del = del, socialChild = socialChild, newestBox = newestBox, prepareMine = prepareMine,
        activeLoop60 = activeLoop60, lastLoop60 = lastLoop60,
        visSelfHitInvis = VIS_SELFHITINVIS, visHitInvis = VIS_HITINVIS }
end

local function runLoopOnce(entry)
    T.truthy(entry and entry.active, "mirror loop must be active")
    local done = entry.fn()
    if done == true then entry.active = false end
    return done
end

local function takeDelays(H, ms)
    local out = {}
    local i = 1
    while i <= #H.delays do
        if H.delays[i].ms == ms then out[#out + 1] = table.remove(H.delays, i) else i = i + 1 end
    end
    return out
end

local function pumpDelayMs(H, ms, expected)
    local list = takeDelays(H, ms)
    if expected ~= nil then eq(#list, expected, "unexpected number of " .. ms .. "ms delayed callbacks") end
    for _, d in ipairs(list) do d.f(); runJobs(H) end
    return #list
end

local function countDelays(H, ms)
    local n = 0
    for _, d in ipairs(H.delays) do if d.ms == ms then n = n + 1 end end
    return n
end

local function runDelayedCallback(H, ms)
    local list = takeDelays(H, ms)
    eq(#list, 1, "expected one pending " .. ms .. "ms delayed callback, got " .. #list)
    list[1].f()
    runJobs(H)
end

local function runDelayedCallbackCount(H, ms)
    local list = takeDelays(H, ms)
    local n = #list
    for _, d in ipairs(list) do d.f(); runJobs(H) end
    return n
end

local function childCalls(M)
    local c = M.calls
    return table.concat({ c.position, c.child, c.refVisibility, c.refInViewport,
        c.mineInViewport, c.setOpacity, c.setVisibility, c.setPosition }, ",")
end

local function snapshotWrites(M)
    return #M.state.writes, childCalls(M)
end

local function mountMirror(H, title, opts)
    local M = mirrorSetup(H, title, opts)
    H.notifies["/Script/UMG.UserWidget"](title)
    runJobs(H)
    drain(H, { skip = { [100] = true } })
    local box = M.newestBox()
    T.truthy(box, "Mods box injected")
    M.prepareMine(box)
    H.delays = {}
    return M, box
end

test("title menu: nested VerticalBox false while host visible still mirrors and stable fade writes once", function()
    local H, R, restore, title = manualBoot()
    local ok, err = pcall(function()
        local M = mountMirror(H, title, { refVisibility = 4, refOpacity = 0.4, childOpacity = 0.4 })
        local loop = assert(M.activeLoop60(), "mirror LoopAsync callback missing")
        eq(runLoopOnce(loop), false, "visible host keeps mirroring despite child IsInViewport=false")
        eq(M.state.opacity, 0.4, "mirrors child opacity")
        eq(M.state.visibility, 4, "mirrors self-hit-invisible visibility")
        eq(M.state.position.X, -20, "mirrors horizontal inset")
        eq(M.state.writes[1].kind, "position")
        eq(M.state.writes[2].kind, "opacity")
        eq(M.state.writes[3].kind, "visibility")

        -- Stable fade: no repeated child writes while values stay equal.
        local writesBefore, callsBefore = snapshotWrites(M)
        eq(runLoopOnce(loop), false)
        eq(#M.state.writes, writesBefore, "stable fade must not write again")

        -- Crossing below the low-opacity threshold disables self hit testing once.
        M.state.refOpacity, M.state.childOpacity = 0.2, 0.2
        local visWritesBefore = M.calls.setVisibility
        eq(runLoopOnce(loop), false)
        eq(M.state.opacity, 0.2)
        eq(M.state.visibility, M.visHitInvis, "low opacity mirrors hit-invisible")
        eq(M.calls.setVisibility, visWritesBefore + 1)
        writesBefore = #M.state.writes
        eq(runLoopOnce(loop), false)
        eq(M.calls.setVisibility, visWritesBefore + 1, "low opacity must not repeat visibility writes")
        eq(#M.state.writes, writesBefore, "low opacity must not repeat writes")
        eq(M.state.visibility, M.visHitInvis)

        -- Further opacity changes inside the low band update opacity only.
        M.state.refOpacity, M.state.childOpacity = 0.1, 0.1
        eq(runLoopOnce(loop), false)
        eq(M.state.opacity, 0.1)
        eq(M.calls.setVisibility, visWritesBefore + 1, "same hit state needs no visibility write")

        -- Crossing back above the threshold restores the mirror's self-hit-invisible visibility once.
        M.state.refOpacity, M.state.childOpacity = 0.5, 0.5
        eq(runLoopOnce(loop), false)
        eq(M.state.opacity, 0.5)
        eq(M.state.visibility, M.visSelfHitInvis)
        eq(M.calls.setVisibility, visWritesBefore + 2)
        writesBefore = #M.state.writes
        eq(runLoopOnce(loop), false)
        eq(#M.state.writes, writesBefore, "restored fade must be stable without writes")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: inactive title stops child work and same-instance return resumes mirroring", function()
    local H, R, restore, title = manualBoot()
    local ok, err = pcall(function()
        local M = mountMirror(H, title, { refVisibility = 4, refOpacity = 0.4, childOpacity = 0.4 })
        local loop = assert(M.activeLoop60())
        eq(runLoopOnce(loop), false)
        eq(M.state.position.X, -20)
        -- Hide the same title instance: release the 60 ms loop before touching children.
        M.state.titleInViewport = function() return false end
        local writesBefore, callsBefore = snapshotWrites(M)
        eq(runLoopOnce(loop), true, "inactive host releases the 60ms mirror loop")
        eq(childCalls(M), callsBefore, "inactive title must not poll any child widget")
        eq(#M.state.writes, writesBefore, "inactive title must not mutate any child widget")
        -- Bounded host-only rechecks keep the same instance alive without child work.
        runDelayedCallback(H, 250)
        eq(childCalls(M), callsBefore, "idle recheck must not touch children")
        eq(#M.state.writes, writesBefore)
        eq(M.activeLoop60(), nil, "idle recheck must not restart active child work while hidden")
        eq(countDelays(H, 250), 1, "idle recheck stays bounded and scheduled")
        -- Change reference values while hidden; visible same-instance return mirrors them once.
        M.state.refX, M.state.refOpacity, M.state.childOpacity = 42, 0.6, 0.5
        M.state.titleInViewport = function() return true end
        runDelayedCallback(H, 250)
        local loop2 = assert(M.activeLoop60(), "visible same-instance return restarts mirroring")
        T.truthy(loop2 ~= loop, "returning host starts a fresh active loop")
        eq(runLoopOnce(loop2), false)
        eq(M.state.position.X, -42)
        eq(M.state.opacity, 0.5)
        eq(M.state.visibility, 4)
        eq(M.state.loops[1].active, false, "old loop remains released")
        -- Closing the title stops permanently and releases no further callbacks.
        title.IsValid = function() return false end
        local closedWrites = #M.state.writes
        eq(runLoopOnce(loop2), true)
        eq(#M.state.writes, closedWrites, "closed title loop must not mutate widgets")
        eq(#H.delays, 0, "closed title must not schedule idle rechecks")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: panel hide/show keeps the active mirror and one control", function()
    local H, R, restore, title = manualBoot()
    local ok, err = pcall(function()
        local M = mountMirror(H, title, { refVisibility = 4, refOpacity = 0.4, childOpacity = 0.4 })
        local loop = assert(M.activeLoop60())
        eq(runLoopOnce(loop), false)
        local State = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(State and State.panel ~= nil, "panel state missing")
        local function boxCount()
            local n = 0
            for _, w in ipairs(H.widgets) do if w.__fname == "PNDM_ModsBox" then n = n + 1 end end
            return n
        end
        eq(boxCount(), 1, "one Mods box after injection")
        clickLabel(H, "Mods")
        T.truthy(State.open, "Mods panel must open")
        eq(State.panel.visibility, 4, "Mods panel shown")
        eq(boxCount(), 1, "panel open must not create another Mods box")
        M.state.refOpacity, M.state.childOpacity = 0.6, 0.6
        M.state.refX = 33
        eq(runLoopOnce(loop), false)
        eq(M.state.opacity, 0.6)
        eq(M.state.position.X, -33)
        clickLabel(H, "Back")
        T.falsy(State.open, "Mods panel must close")
        eq(State.panel.visibility, 1, "Mods panel hidden")
        M.state.refOpacity, M.state.childOpacity = 0.7, 0.7
        M.state.refX = 44
        eq(runLoopOnce(loop), false)
        eq(M.state.opacity, 0.7)
        eq(M.state.position.X, -44)
        eq(boxCount(), 1, "panel show/hide must keep exactly one Mods box")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: closed title stops the old loop and a new instance mirrors with a fresh loop", function()
    local H, R, restore, title = manualBoot()
    local ok, err = pcall(function()
        local M1, box1 = mountMirror(H, title, { refVisibility = 4, refOpacity = 0.4, childOpacity = 0.4 })
        local loop1 = assert(M1.activeLoop60())
        eq(runLoopOnce(loop1), false)
        eq(M1.state.opacity, 0.4)
        local oldWrites = #M1.state.writes
        local oldChildCalls = childCalls(M1)
        -- Hide then close title 1: the released loop and its idle recheck both become inert.
        M1.state.titleInViewport = function() return false end
        eq(runLoopOnce(loop1), true, "inactive title releases loop 1")
        title.IsValid = function() return false end
        runDelayedCallback(H, 250)
        eq(#H.delays, 0, "closed title 1 must stop scheduling rechecks")
        eq(#M1.state.writes, oldWrites, "old loop never mutates after close")
        eq(childCalls(M1), oldChildCalls, "old loop never polls children after close")
        -- Reopen a new title screen through the normal UserWidget notification.
        local title2 = H.newWidget("WB_Title_C", "WB_Title_C_Reopen")
        local M2 = mirrorSetup(H, title2, { refX = 42, refOpacity = 0.7, childOpacity = 0.25, refVisibility = 4 })
        H.notifies["/Script/UMG.UserWidget"](title2)
        runJobs(H)
        drain(H, { skip = { [100] = true } })
        local box2 = M2.newestBox(box1)
        T.truthy(box2 and box2 ~= box1, "reopened title gets a fresh Mods box")
        M2.prepareMine(box2)
        local loop2 = assert(M2.activeLoop60(), "reopened title starts a new mirror loop")
        eq(runLoopOnce(loop2), false, "new title mirrors while active")
        eq(M2.state.opacity, 0.25, "new title mirrors opacity")
        eq(M2.state.position.X, -42, "new title mirrors inset")
        eq(M2.state.visibility, M2.visHitInvis, "new title mirrors low-opacity hit testing")
        eq(#M1.state.writes, oldWrites, "old loop never mutates the reopened title")
        eq(childCalls(M1), oldChildCalls, "old loop never polls reopened title children")
        eq(loop1.fn(), true, "old loop stays stopped after reopen")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: delayed fallback mirror pauses for inactive title and resumes the same instance", function()
    local H, R, restore, title = manualBoot()
    local ok, err = pcall(function()
        _G.LoopAsync = nil
        local M = mirrorSetup(H, title, { refVisibility = 4, refOpacity = 0.4, childOpacity = 0.4, noLoopAsync = true })
        H.notifies["/Script/UMG.UserWidget"](title)
        runJobs(H)
        -- Finish the shell/prebuild while leaving the mirror's 60 ms delayed tick and fallback discovery pending.
        drain(H, { skip = { [100] = true, [60] = true } })
        takeDelays(H, 100) -- drop the unrelated title-discovery fallback
        local box = M.newestBox()
        T.truthy(box, "Mods box injected")
        M.prepareMine(box)
        runDelayedCallback(H, 60)
        eq(M.state.opacity, 0.4)
        eq(M.state.position.X, -20)
        eq(M.state.visibility, 4)
        -- Hide title: next delayed tick must not touch children and schedules a slower recheck.
        M.state.titleInViewport = function() return false end
        local writesBefore, callsBefore = snapshotWrites(M)
        runDelayedCallback(H, 60)
        eq(childCalls(M), callsBefore, "hidden fallback tick must not touch children")
        eq(#M.state.writes, writesBefore)
        eq(#takeDelays(H, 60), 0, "hidden fallback must not keep the 60ms chain")
        runDelayedCallback(H, 250)
        eq(childCalls(M), callsBefore)
        eq(#M.state.writes, writesBefore)
        eq(countDelays(H, 250), 1, "hidden fallback keeps one bounded recheck")
        -- Same instance returns visible: the pending recheck resumes the active 60 ms chain.
        M.state.refX, M.state.refOpacity, M.state.childOpacity = 42, 0.6, 0.5
        M.state.titleInViewport = function() return true end
        runDelayedCallback(H, 250)
        local resumed = takeDelays(H, 60)
        eq(#resumed, 1, "visible return schedules one active mirror tick")
        resumed[1].f(); runJobs(H)
        eq(M.state.position.X, -42)
        eq(M.state.opacity, 0.5)
        eq(M.state.visibility, 4)
        -- Close the title: once more tick is pending, it stops scheduling permanently.
        title.IsValid = function() return false end
        runDelayedCallback(H, 60)
        eq(#H.delays, 0, "closed fallback mirror must stop scheduling")
    end)
    restore()
    if not ok then error(err, 0) end
end)


test("title menu: mirror falls back to a bounded delayed loop when LoopAsync registration throws", function()
    local H, R, restore, title = manualBoot()
    local ok, err = pcall(function()
        local M = mirrorSetup(H, title, { refVisibility = 4, refOpacity = 0.4, childOpacity = 0.4 })
        _G.LoopAsync = function() error("mirror loop registration failed") end
        H.notifies["/Script/UMG.UserWidget"](title)
        runJobs(H)
        drain(H, { skip = { [100] = true, [60] = true } })
        takeDelays(H, 100)
        local box = M.newestBox()
        T.truthy(box, "Mods box must still be injected when LoopAsync throws")
        M.prepareMine(box)
        T.falsy(table.concat(H.printed):find("inject failed", 1, true), table.concat(H.printed))
        eq(countDelays(H, 60), 1, "a throwing LoopAsync must schedule the delayed fallback")
        runDelayedCallback(H, 60)
        eq(M.state.opacity, 0.4)
        eq(M.state.position.X, -20)
        eq(M.state.visibility, 4)
        eq(countDelays(H, 60), 1, "fallback chain stays bounded to one pending tick")
        title.IsValid = function() return false end
        runDelayedCallback(H, 60)
        eq(#H.delays, 0, "closed fallback mirror must stop scheduling after fallback start")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: hidden, collapsed and failing host viewport idles without child work and returns once", function()
    local H, R, restore, title = manualBoot()
    local ok, err = pcall(function()
        local M = mountMirror(H, title, { refVisibility = 4, refOpacity = 0.4, childOpacity = 0.4 })
        local loop = assert(M.activeLoop60())
        eq(runLoopOnce(loop), false)
        local writesBefore, callsBefore = snapshotWrites(M)
        local function expectIdle(why)
            eq(runDelayedCallbackCount(H, 250), 1, why .. " stays on one bounded recheck")
            eq(childCalls(M), callsBefore, why .. " must not poll child widgets")
            eq(#M.state.writes, writesBefore, why .. " must not write child widgets")
            eq(M.activeLoop60(), nil, why .. " must not keep the active loop")
            eq(countDelays(H, 250), 1, why .. " must leave exactly one idle recheck")
        end
        -- A hidden/failed ancestor makes the host report false while the active loop ends.
        M.state.titleInViewport = function() return false end
        eq(runLoopOnce(loop), true, "failing host viewport releases the active loop")
        eq(childCalls(M), callsBefore)
        eq(#M.state.writes, writesBefore)
        eq(countDelays(H, 250), 1)
        expectIdle("false host viewport")
        -- Host visibility collapsed/hidden idles even if IsInViewport reports true.
        M.state.titleInViewport = function() return true end
        M.state.titleVisibility = function() return 1 end
        expectIdle("collapsed host")
        M.state.titleVisibility = function() return 2 end
        expectIdle("hidden host")
        -- Unavailable/non-boolean viewport APIs stay idle instead of permanently stopping.
        M.state.titleVisibility = function() return 0 end
        M.state.titleInViewport = function() error("viewport unavailable") end
        expectIdle("failing viewport API")
        M.state.titleInViewport = function() return nil end
        expectIdle("non-boolean viewport API")
        -- Same-instance visible return mirrors changed values once, then stays stable.
        M.state.titleInViewport = function() return true end
        M.state.refX, M.state.refOpacity, M.state.childOpacity = 55, 0.25, 0.25
        M.state.refVisibility = 4
        runDelayedCallback(H, 250)
        local loop2 = assert(M.activeLoop60(), "visible return restarts the active loop")
        T.truthy(loop2 ~= loop, "returning host starts a fresh loop")
        eq(M.state.position.X, -55)
        eq(M.state.opacity, 0.25)
        eq(M.state.visibility, M.visHitInvis, "low opacity mirrors hit-invisible once")
        local resumedWrites = #M.state.writes
        eq(runLoopOnce(loop2), false)
        eq(#M.state.writes, resumedWrites, "stable returned fade must not write again")
        M.state.refOpacity, M.state.childOpacity = 0.5, 0.5
        eq(runLoopOnce(loop2), false)
        eq(M.state.opacity, 0.5)
        eq(M.state.visibility, M.visSelfHitInvis, "threshold crossing restores visibility once")
        local restoredWrites = #M.state.writes
        eq(runLoopOnce(loop2), false)
        eq(#M.state.writes, restoredWrites, "restored returned fade must not write again")
        title.IsValid = function() return false end
        eq(runLoopOnce(loop2), true, "closed returned title stops permanently")
        eq(#M.state.writes, restoredWrites)
        eq(#H.delays, 0, "closed returned title stops all scheduled work")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: panel suppression restores title controls and keeps one usable Mods button after mirror changes", function()
    local H, R, restore, title = manualBoot()
    local ok, err = pcall(function()
        local M = mountMirror(H, title, { controls = true, refVisibility = 4, refOpacity = 0.4, childOpacity = 0.4 })
        local loop = assert(M.activeLoop60())
        eq(runLoopOnce(loop), false)
        T.truthy(M.vb0 and M.del, "title controls fixture missing")
        local State = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(State and State.panel ~= nil)
        local function boxCount()
            local n = 0
            for _, w in ipairs(H.widgets) do if w.__fname == "PNDM_ModsBox" then n = n + 1 end end
            return n
        end
        eq(boxCount(), 1, "one Mods box after injection")
        clickLabel(H, "Mods")
        T.truthy(State.open, "Mods button opens the panel")
        eq(State.panel.visibility, 4)
        T.truthy(State.titleControlsSuppressed, "panel suppresses title controls")
        eq(M.vb0.enabled, false, "enabled title control is disabled while panel is open")
        eq(M.vb0.__calls.SetIsEnabled, 1)
        eq(M.del.enabled, false, "originally disabled control stays disabled")
        eq(M.del.__calls.SetIsEnabled, nil, "originally disabled control is untouched")
        M.state.refX, M.state.refOpacity, M.state.childOpacity = 37, 0.6, 0.6
        eq(runLoopOnce(loop), false, "mirror stays active while panel is open")
        eq(M.state.position.X, -37)
        eq(M.state.opacity, 0.6)
        clickLabel(H, "Back")
        T.falsy(State.open, "Back closes the panel")
        eq(State.panel.visibility, 1)
        T.falsy(State.titleControlsSuppressed)
        eq(M.vb0.enabled, true, "enabled title control is restored after close")
        eq(M.vb0.__calls.SetIsEnabled, 2, "title control restored exactly once")
        eq(M.del.enabled, false)
        eq(M.del.__calls.SetIsEnabled, nil)
        eq(boxCount(), 1, "panel close keeps exactly one Mods box")
        M.state.refX, M.state.refOpacity, M.state.childOpacity = 48, 0.7, 0.7
        eq(runLoopOnce(loop), false, "mirror stays active after panel close")
        eq(M.state.position.X, -48)
        eq(M.state.opacity, 0.7)
        eq(boxCount(), 1, "mirror updates never create a second Mods box")
        clickLabel(H, "Mods")
        T.truthy(State.open, "the single Mods button remains usable after panel and mirror changes")
        eq(#require("core.input_ownership").shared.leases, 1, "reopened panel owns one lease")
        eq(boxCount(), 1)
        clickLabel(H, "Back")
        T.falsy(State.open)
        eq(M.vb0.enabled, true)
        eq(M.vb0.__calls.SetIsEnabled, 4, "second close restores title controls once more")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: stale idle recheck from a replaced title cannot touch the new tree", function()
    local H, R, restore, title = manualBoot()
    local ok, err = pcall(function()
        local M1, box1 = mountMirror(H, title, { refVisibility = 4, refOpacity = 0.4, childOpacity = 0.4 })
        local loop1 = assert(M1.activeLoop60())
        eq(runLoopOnce(loop1), false)
        M1.state.titleInViewport = function() return false end
        eq(runLoopOnce(loop1), true, "hidden title releases loop 1")
        eq(countDelays(H, 250), 1, "hidden title schedules one idle recheck")
        local oldWrites = #M1.state.writes
        local oldCalls = childCalls(M1)
        local title2 = H.newWidget("WB_Title_C", "WB_Title_C_StaleRecheck")
        local M2 = mirrorSetup(H, title2, { refX = 30, refOpacity = 0.5, childOpacity = 0.5, refVisibility = 4 })
        H.notifies["/Script/UMG.UserWidget"](title2)
        runJobs(H)
        drain(H, { skip = { [100] = true, [250] = true } })
        local box2 = M2.newestBox(box1)
        T.truthy(box2, "replacement Mods box injected")
        M2.prepareMine(box2)
        local loop2 = assert(M2.activeLoop60(), "new title starts its own active loop")
        eq(countDelays(H, 250), 1, "old idle recheck still pending before it fires")
        runDelayedCallback(H, 250)
        eq(#M1.state.writes, oldWrites, "stale recheck must not mutate old tree")
        eq(childCalls(M1), oldCalls, "stale recheck must not poll old children")
        eq(#M2.state.writes, 0, "stale recheck must not mutate the replacement tree")
        eq(countDelays(H, 250), 0, "stale recheck must not reschedule itself")
        eq(runLoopOnce(loop2), false)
        eq(M2.state.position.X, -30)
        eq(M2.state.opacity, 0.5)
        eq(M2.state.visibility, 4)
        local newWrites = #M2.state.writes
        eq(runLoopOnce(loop2), false)
        eq(#M2.state.writes, newWrites, "replacement fades stay stable without repeated writes")
    end)
    restore()
    if not ok then error(err, 0) end
end)

-- H46: external read-only rows/filter/search/details and refresh/selection/isolation.
local function externalFixture(label)
    local root = T.tmpdir() .. label .. "/"
    local paths = {
        game_root = root,
        project = root .. "PUKEY_GODDESS_SHOT_TRICK",
        loader = root .. "PandemoniumLoader/",
        scripts = root .. "PandemoniumLoader/Scripts/",
        mods = root .. "Mods/",
        pak = root .. "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/",
        config = root .. "PandemoniumLoader/config/",
        cache = root .. "PandemoniumLoader/cache/",
    }
    return root, paths, function() os.execute("rm -rf '" .. root .. "'") end
end

local function bootExternal(opts)
    local root, paths, cleanup = externalFixture(opts and opts.label or "fixture")
    local PNDM = { version = "1.1.0", paths = paths }
    local H, R, restore, title = boot({ PNDM = PNDM, noIdle = false })
    return H, R, restore, title, root, paths, cleanup
end

test("title menu H46: external rows, same-name native, filter/search and read-only details", function()
    local H, R, restore, _, root, paths, cleanup = bootExternal({ label = "ui-rows" })
    local ok, err = pcall(function()
        -- Same display name as the native Alpha row, plus an unmanaged triple with
        -- a numeric suffix and no external script runtime on disk.
        T.write(root .. "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Alpha/Scripts/main.lua", "-- inert\n")
        T.write(root .. "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Alpha/enabled.txt", "")
        for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
            T.write(root .. "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/UserPack_999_P." .. ext, "inert")
        end
        local before = {
            main = T.read(root .. "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Alpha/Scripts/main.lua"),
            mk = T.read(root .. "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Alpha/enabled.txt"),
            pak = T.read(root .. "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/UserPack_999_P.pak"),
        }
        -- The first scan ran before the fixture existed; trigger the read-only
        -- external refresh button and drain the deferred scan.
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        T.truthy(S and S.refreshListBtn, "external refresh control missing")
        clickWidget(H, S.refreshListBtn)
        drain(H, { skip = { [100] = true } })
        local extKeys = {}
        for key in pairs(S.rows) do if key:sub(1, 9) == "external:" then extKeys[#extKeys + 1] = key end end
        T.truthy(#extKeys >= 2, "external script and triple rows must be listed")
        T.truthy(findText(H, "Alpha  [External]"), "same-name external row missing")
        T.truthy(findText(H, "UserPack_999_P"), "cooked set name/suffix must be preserved")
        T.truthy(findText(H, "Alpha") ~= nil, "native row must remain visible alongside external same name")
        eq(#R.list(), 3, "external rows never become Registry entries")
        -- Select the external Alpha row: details are read-only with no toggle/settings.
        local alphaExtKey
        for _, key in ipairs(extKeys) do
            local wrap = S.rows[key]
            local hb = wrap and wrap.content
            local overlay = hb and hb.__kids[1]
            local btn = overlay and overlay.__kids[1]
            local texts = {}
            local function collect(w)
                if not w then return end
                if type(w.text) == "string" then texts[#texts + 1] = w.text end
                for _, k in ipairs(w.__kids or {}) do collect(k) end
            end
            collect(hb)
            if table.concat(texts, "|"):find("Alpha  [External]", 1, true) then alphaExtKey = key end
        end
        T.truthy(alphaExtKey, "external Alpha row key missing")
        local wrap = S.rows[alphaExtKey]
        local btn = wrap.content.__kids[1].__kids[1]
        clickWidget(H, btn)
        runJobs(H)
        eq(S.selected, alphaExtKey)
        local detail = S.detailCache[alphaExtKey]
        T.truthy(detail, "external detail box missing")
        local function containsText(node, needle)
            if not node then return false end
            if type(node.text) == "string" and node.text:find(needle, 1, true) then return true end
            for _, k in ipairs(node.__kids or {}) do
                if containsText(k, needle) then return true end
            end
            return false
        end
        T.truthy(containsText(detail, "EXTERNAL (READ-ONLY)"), "read-only banner missing")
        T.truthy(containsText(detail, "Priority: unknown"), "priority must be unknown")
        T.truthy(containsText(detail, "Winner: unknown"), "winner must be unknown")
        T.truthy(containsText(detail, "configured enabled"), "marker state missing")
        T.truthy(containsText(detail, "runtime missing"), "missing runtime must be shown (never loaded)")
        T.falsy(containsText(detail, "Enabled"), "external detail must not show a native Enabled toggle")
        T.falsy(containsText(detail, "SETTINGS"), "external detail must not show settings")
        -- Filter cycles All -> Installed -> External using only external rows.
        clickWidget(H, S.filterBtn); drain(H, { skip = { [100] = true } })
        eq(S.filter, "native")
        T.truthy(S.rowSig["Alpha"], "native filter includes native row")
        T.falsy(S.rowSig[alphaExtKey], "native filter excludes external row")
        clickWidget(H, S.filterBtn); drain(H, { skip = { [100] = true } })
        eq(S.filter, "external")
        T.truthy(S.rowSig[alphaExtKey], "external filter includes external row")
        T.falsy(S.rowSig["Alpha"], "external filter excludes native row")
        -- Search matches documented name/source/owner/state/kind fields only.
        clickWidget(H, S.searchBtn); runJobs(H)
        _G.__PNDM_UI_ONTEXT("U"); _G.__PNDM_UI_ONTEXT("S"); _G.__PNDM_UI_ONTEXT("E"); _G.__PNDM_UI_ONTEXT("R")
        _G.__PNDM_UI_ONTEXT("RETURN")
        drain(H, { skip = { [100] = true } })
        T.contains(S.query, "user")
        T.truthy(S.rowSig[extKeys[1]] or S.rowSig[extKeys[2]], "matching external row should remain")
        T.truthy(findText(H, "UserPack_999_P"))
        -- Search does not match arbitrary detail/next-action text.
        clickWidget(H, S.searchBtn); runJobs(H)
        for _ = 1, 4 do _G.__PNDM_UI_ONTEXT("BACKSPACE") end
        for _, ch in ipairs({ "Z", "Z", "Z", "Z" }) do _G.__PNDM_UI_ONTEXT(ch) end
        _G.__PNDM_UI_ONTEXT("RETURN")
        drain(H, { skip = { [100] = true } })
        local n = 0; for _, sig in pairs(S.rowSig) do if sig then n = n + 1 end end
        eq(n, 0, "details-only text must not match search fields")
        clickWidget(H, S.searchBtn); runJobs(H)
        for _ = 1, 4 do _G.__PNDM_UI_ONTEXT("BACKSPACE") end
        for _, ch in ipairs({ "M", "I", "S", "S", "I", "N", "G" }) do _G.__PNDM_UI_ONTEXT(ch) end
        _G.__PNDM_UI_ONTEXT("RETURN")
        drain(H, { skip = { [100] = true } })
        T.truthy(S.rowSig[alphaExtKey], "runtime state field is searchable")
        -- External rows had no native callbacks/toggles/writes.
        eq(R.enabledCalls, 0)
        eq(T.read(root .. "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Alpha/Scripts/main.lua"), before.main)
        eq(T.read(root .. "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Alpha/enabled.txt"), before.mk)
        eq(T.read(root .. "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/UserPack_999_P.pak"), before.pak)
    end)
    restore(); cleanup()
    if not ok then error(err, 0) end
end)

test("title menu H46: marker refresh, removal clears selection, reopen/focus/callbacks intact", function()
    local H, R, restore, _, root, paths, cleanup = bootExternal({ label = "ui-refresh" })
    local ok, err = pcall(function()
        local scriptRoot = root .. "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/Script"
        T.write(scriptRoot .. "/Scripts/main.lua", "-- inert\n")
        T.write(scriptRoot .. "/enabled.txt", "")
        local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
        clickWidget(H, S.refreshListBtn)
        drain(H, { skip = { [100] = true } })
        local extKey
        for key in pairs(S.rows) do if key:sub(1, 9) == "external:" then extKey = key end end
        T.truthy(extKey, "external script row missing")
        local mgr = require("core.input_ownership").shared
        -- Open panel: focus ring includes new controls after existing footer actions.
        clickLabel(H, "Mods")
        runJobs(H)
        local lease = S.lease
        local targets = mgr:getFocusables(lease)
        local labels = {}
        for _, w in ipairs(targets) do if type(w.text) == "string" then labels[#labels + 1] = w.text end end
        T.contains(table.concat(labels, "|"), "Open Mods folder")
        T.truthy(table.concat(labels, "|"):find("Filter: All", 1, true), "filter control missing from focus ring")
        T.truthy(table.concat(labels, "|"):find("Search", 1, true), "search control missing from focus ring")
        T.truthy(table.concat(labels, "|"):find("Refresh list", 1, true), "refresh list control missing from focus ring")
        -- Select the external row.
        local wrap = S.rows[extKey]
        local btn = wrap.content.__kids[1].__kids[1]
        clickWidget(H, btn); runJobs(H)
        eq(S.selected, extKey)
        local callbacks = 0
        R.fireTitleScreen = function() callbacks = callbacks + 1 end
        -- Marker conflict appears after refresh; selection stays on the same key.
        T.write(root .. "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/Mods/mods.txt", "Script : 0\n")
        clickWidget(H, S.refreshListBtn)
        drain(H, { skip = { [100] = true } })
        eq(S.selected, extKey, "selection must stay on the same external component")
        local detail = S.detailCache[extKey]
        local function has(node, needle)
            if not node then return false end
            if type(node.text) == "string" and node.text:find(needle, 1, true) then return true end
            for _, k in ipairs(node.__kids or {}) do if has(k, needle) then return true end end
            return false
        end
        T.truthy(has(detail, "conflicting markers"), "ambiguous marker configuration must be shown")
        eq(callbacks, 0, "external refresh must not emit native title callbacks")
        eq(R.enabledCalls, 0)
        -- Remove selected fixture and refresh: selection clears, never falls back to row 1.
        os.execute("rm -rf '" .. scriptRoot .. "'")
        clickWidget(H, S.refreshListBtn)
        drain(H, { skip = { [100] = true } })
        eq(S.selected, nil)
        T.falsy(S.rowSig[extKey])
        -- Close/reopen: selection stays clear (no ordinal/first-row fallback), native rows intact.
        clickLabel(H, "Back"); runJobs(H)
        T.falsy(S.open)
        -- Native peer still toggles normally after external interactions.
        clickLabel(H, "Mods"); runJobs(H)
        eq(S.selected, nil, "reopen must not silently select row 1")
        local mods = R.list()
        eq(#mods, 3)
        local nativeAlpha = S.rows["Alpha"]
        T.truthy(nativeAlpha, "native row must remain")
        eq(callbacks, 0)
    end)
    restore(); cleanup()
    if not ok then error(err, 0) end
end)

test("title menu H46: closed panel does not scan; open renders scope/notices/actions", function()
    local root, paths, cleanup = externalFixture("ui-scope")
    local ok, err = pcall(function()
        local win64 = root .. "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/"
        T.write(win64 .. ("UE" .. "4SS-settings.ini"), "ModsFolder=../../Elsewhere\n")
        T.write(win64 .. "Mods/Script/Scripts/main.lua", "-- inert\n")
        T.write(win64 .. "Mods/Script/enabled.txt", "")
        local H, R, restore = boot({ PNDM = { version = "1.1.0", paths = paths } })
        local ok2, err2 = pcall(function()
            local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
            T.truthy(S)
            -- No title-shell/background external scan while the panel stays closed.
            T.falsy(S.externalModel and #S.externalModel:roots() > 0,
                "title shell must not perform an external scan before the panel opens")
            T.falsy(table.concat(H.printed):find("external scan", 1, true),
                "no external scan log while panel closed")
            clickLabel(H, "Mods")
            drain(H, { skip = { [100] = true } })
            T.truthy(table.concat(H.printed):find("external scan #1", 1, true),
                "opening the panel schedules one bounded external scan")
            local extKey
            for key in pairs(S.rows) do
                if key:sub(1, 9) == "external:" and key:find("script_runtime_root", 1, true) then
                    extKey = key; break
                end
            end
            T.truthy(extKey, "external script row missing after open scan")
            local summary = findText(H, "External read-only:")
            T.truthy(summary, "panel-wide external summary missing")
            T.contains(summary.text, "scan bounded, truncated=false")
            T.contains(summary.text, "Notices:")
            local btn = S.rows[extKey].content.__kids[1].__kids[1]
            clickWidget(H, btn); runJobs(H)
            local detail = S.detailCache[extKey]
            local function has(node, needle)
                if not node then return false end
                if type(node.text) == "string" and node.text:find(needle, 1, true) then return true end
                for _, k in ipairs(node.__kids or {}) do if has(k, needle) then return true end end
                return false
            end
            T.truthy(has(detail, "Root scope:"), "root scope missing from external detail")
            T.truthy(has(detail, "bounded per-mod folders"), "root scope limit not rendered")
            T.truthy(has(detail, "Notice:"), "model notice missing from detail")
            T.truthy(has(detail, "scope unresolved"), "settings scope notice not rendered")
            T.truthy(has(detail, "Action: explicit_root  available"), "explicit-root action not truthful/visible")
            T.truthy(has(detail, "external-roots.txt"), "explicit-root guidance missing")
            T.truthy(has(detail, "Action: toggle  unavailable"), "unavailable toggle action missing")
            T.truthy(has(detail, "External scan:"), "external scan summary missing from detail")
            T.truthy(has(detail, "truncated=no"), "bounded scan state missing from detail")
            T.falsy(has(detail, "Allowed actions: select, details, refresh, explicit roots"), "old hard-coded actions line must be replaced")
            -- Empty filter search wording is truthful.
            clickWidget(H, S.filterBtn); drain(H, { skip = { [100] = true } }) -- native
            clickWidget(H, S.filterBtn); drain(H, { skip = { [100] = true } }) -- external
            -- trigger refresh through search editor commit path: use existing search input
            clickWidget(H, S.searchBtn); runJobs(H)
            for _, ch in ipairs({ "Z", "Z", "Z", "Z", "Z" }) do _G.__PNDM_UI_ONTEXT(ch) end
            _G.__PNDM_UI_ONTEXT("RETURN")
            drain(H, { skip = { [100] = true } })
            T.truthy(findText(H, "No external entries match."), "empty external filter/search wording must be truthful")
        end)
        restore()
        if not ok2 then error(err2, 0) end
    end)
    cleanup()
    if not ok then error(err, 0) end
end)

test("title menu H46: truncated external scan renders truncation reasons and unavailable actions", function()
    local root, paths, cleanup = externalFixture("ui-trunc")
    local ok, err = pcall(function()
        local tilde = root .. "PUKEY_GODDESS_SHOT_TRICK/Content/Paks/~mods/"
        os.execute("mkdir -p '" .. tilde .. "'")
        for i = 1, 513 do
            for _, ext in ipairs({ "pak", "utoc", "ucas" }) do
                local f = assert(io.open(tilde .. string.format("P%03d_P.%s", i, ext), "wb"))
                f:write("x"); f:close()
            end
        end
        local H, R, restore = boot({ PNDM = { version = "1.1.0", paths = paths } })
        local ok2, err2 = pcall(function()
            clickLabel(H, "Mods")
            drain(H, { skip = { [100] = true } })
            local S = captureUpvalue(_G.__PNDM_UI_ESCFN, "S")
            T.truthy(S.externalModel and S.externalModel.truncated, "row cap must truncate explicitly")
            local summary = findText(H, "External read-only:")
            T.truthy(summary)
            T.contains(summary.text, "truncated:")
            T.contains(summary.text, "row cap 512")
            local extKey
            for key in pairs(S.rows) do if key:sub(1, 9) == "external:" then extKey = key; break end end
            T.truthy(extKey)
            clickWidget(H, S.rows[extKey].content.__kids[1].__kids[1]); runJobs(H)
            local detail = S.detailCache[extKey]
            local function has(node, needle)
                if not node then return false end
                if type(node.text) == "string" and node.text:find(needle, 1, true) then return true end
                for _, k in ipairs(node.__kids or {}) do if has(k, needle) then return true end end
                return false
            end
            T.truthy(has(detail, "Truncated:"), "truncation reasons missing from detail")
            T.truthy(has(detail, "row cap 512"), "row cap reason missing from detail")
            T.truthy(has(detail, "Root scope:"), "root scope missing from detail")
            T.truthy(has(detail, "Action: refresh  available"), "available refresh action missing")
            T.truthy(has(detail, "Action: load  unavailable"), "unavailable load action missing")
        end)
        restore()
        if not ok2 then error(err2, 0) end
    end)
    cleanup()
    if not ok then error(err, 0) end
end)

test("title menu H49: native detail shows owner, restart, blocked reason, trust boundary and toggle", function()
    local d = T.tmpdir()
    local sha = string.rep("a", 64)
    T.write(d .. "status.json", '{"schema":1,"pid":1,"started_at":1,"bypassed":false,"entries":[{"id":"Alpha","phase":"blocked","reason":"unsupported proxy role: requires Win64/version.dll ownership","path":"version.dll","sha256":"' .. sha .. '","architecture":"x64","role":"proxy","requested":true}]}')
    local paths = {}
    local base = rawget(_G, "PNDM") and rawget(_G, "PNDM").paths or {}
    for k, v in pairs(base) do paths[k] = v end
    paths.native_status = d .. "status.json"
    local H, R, restore = boot({ PNDM = { version = "1.1.0", paths = paths } })
    local ok, err = pcall(function()
        require("core.native_plugins").reset()
        R.mods[1].native = { path = "version.dll", sha256 = sha, architecture = "x64", role = "proxy",
            settings = { "PukeyFOVMod.ini" } }
        R.mods[1].nativeEnabled = true
        local calls = {}
        function R.setNativeEnabled(id, b)
            calls[#calls + 1] = { id = id, enabled = b }
            for _, m in ipairs(R.mods) do if m.id == id then m.nativeEnabled = b end end
            return { ok = true, saved = true, restartRequired = true }
        end
        R.cb(); runJobs(H)
        local label = findText(H, "NATIVE PLUGIN / DLL TRUST BOUNDARY")
        T.truthy(label, "native plugin section missing from detail")
        local owner = findText(H, "Owner: PandemoniumLoader (sole Win64 version.dll proxy owner)")
        T.truthy(owner, "owner line missing")
        local trust = findText(H, "Native DLL code runs in the game process with the same rights as the game; it is not Lua-isolated or sandboxed.")
        T.truthy(trust, "native trust boundary missing")
        local blocked = findText(H, "Blocked: unsupported proxy role: requires Win64/version.dll ownership")
        T.truthy(blocked, "blocked reason missing")
        local last = findText(H, "Last startup result: blocked —")
        T.truthy(last, "last startup result missing")
        local restart = findText(H, "Restart required: yes")
        T.truthy(restart, "restart requirement missing")
        local companion = findText(H, "Companion settings: PukeyFOVMod.ini")
        T.truthy(companion, "companion settings not shown")
        local barLabel = findText(H, "Native plugin (restart)")
        T.truthy(barLabel, "native toggle bar missing")
        local toggle = barLabel.__parent.__kids[2]
        T.truthy(toggle, "native toggle button missing")
        H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"]({ get = function() return toggle end })
        runJobs(H)
        eq(#calls, 1)
        eq(calls[1].id, "Alpha"); eq(calls[1].enabled, false)
    end)
    restore()
    require("core.native_plugins").reset()
    if not ok then error(err, 0) end
end)

test("title menu H49F: invalid mod manifest with preserved native metadata still shows native result", function()
    local d = T.tmpdir()
    local sha = string.rep("a", 64)
    T.write(d .. "status.json", '{"schema":1,"pid":1,"started_at":1,"bypassed":false,"entries":[{"id":"Alpha","phase":"blocked","reason":"Invalid mod.json: \'id\' (Other) must equal the folder name (Alpha)","path":"version.dll","sha256":"' .. sha .. '","architecture":"x64","role":"standalone","requested":true,"settings":[]}]}')
    local paths = {}
    local base = rawget(_G, "PNDM") and rawget(_G, "PNDM").paths or {}
    for k, v in pairs(base) do paths[k] = v end
    paths.native_status = d .. "status.json"
    local H, R, restore = boot({ PNDM = { version = "1.1.0", paths = paths } })
    local ok, err = pcall(function()
        require("core.native_plugins").reset()
        R.mods[1].error = "Invalid mod.json: 'id' (Other) must equal the folder name (Alpha)"
        R.mods[1].state = "error"
        R.mods[1].native = { path = "version.dll", sha256 = sha, architecture = "x64",
            role = "standalone", settings = {} }
        R.mods[1].nativeEnabled = true
        R.cb(); runJobs(H)
        T.truthy(findText(H, "NATIVE PLUGIN / DLL TRUST BOUNDARY"), "native section missing on invalid-manifest row")
        T.truthy(findText(H, "Blocked: Invalid mod.json:"), "blocked native reason missing on invalid-manifest row")
        T.truthy(findText(H, "Owner: PandemoniumLoader"), "owner missing on invalid-manifest row")
    end)
    restore()
    require("core.native_plugins").reset()
    if not ok then error(err, 0) end
end)
