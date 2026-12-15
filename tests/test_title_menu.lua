-- Mods panel: pre-build after injection, show-only opening, incremental rebuilds (mock UMG host).
local test, eq = T.test, T.eq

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
                if k == "GetAddress" then return function() return id end end
                if k == "GetFullName" then return function() return "W_" .. id end end
                if k == "GetClass" then return function() return classObj(cname) end end
                if k == "GetFName" then return function() return { ToString = function() return fname or ("w" .. id) end } end end
                if k == "GetName" then return function() return fname or ("w" .. id) end end
                if k == "GetChildrenCount" then return function() return 0 end end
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
                        if k == "SetContent" then t.content = (...) end
                        if k:match("^AddChildTo") or k == "AddChild" then
                            local kid = (...)
                            t.__kids[#t.__kids + 1] = kid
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
    _G.FindAllOf = function() return {} end
    _G.FindFirstOf = function() return nil end
    _G.RegisterKeyBind = function() return 1 end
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
    return function() for _, n in ipairs(names) do _G[n] = saved[n] end end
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
          settings = { { key = "speed", type = "number", default = 1, step = 1 } }, warnings = {} },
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

-- opts.noIdle: stop right after the injection, before the idle gate of the prebuild has elapsed
local function boot(opts)
    opts = opts or {}
    local H = newHost()
    H.PNDM = opts.PNDM
    local restore = install(H)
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
        assert(takeDelay(H, 2000)).f()
        runJobs(H)
    else
        H.notifies["/Script/UMG.UserWidget"](title)
    end
    -- the title tree is polled with a 400 ms delay; run it, then every queued game-thread job
    local d = takeDelay(H, 400)
    T.eq(d.ms, 400)
    d.f()
    runJobs(H)
    if not opts.noIdle then
        -- the prebuild waits for the title to be idle (3 s after the injection), then runs over several ticks
        local idle = takeDelay(H, 3000)
        T.truthy(idle, "prebuild must be scheduled behind a 3000 ms idle delay")
        idle.f()
        runJobs(H)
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
        for _, d in ipairs(H.delays) do T.truthy(d.ms <= 700, "unexpected long delay") end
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
        takeDelay(H, 400).f()
        runJobs(H)
        takeDelay(H, 3000).f()
        runJobs(H)
        local joined = table.concat(H.printed)
        T.contains(joined, "ERROR: write to 'Button Style'")
        T.contains(joined, "raw struct bytes cannot be written")
    end)
    restore()
    if not ok then error(err, 0) end
end)

test("title menu: the prebuild creates no widget until the title was idle for 3 s", function()
    local H, R, restore = boot({ noIdle = true })
    local ok, err = pcall(function()
        T.contains(table.concat(H.printed), "injected Mods button + panel")
        local created = H.created
        runJobs(H)
        eq(H.created, created, "no widget may be created in the injection tick or before the idle delay")
        local idle
        for _, d in ipairs(H.delays) do if d.ms >= 3000 then idle = d end end
        T.truthy(idle, "an idle delay of at least 3000 ms must be pending")
        T.falsy(table.concat(H.printed):find("panel prebuilt", 1, true), "prebuilt too early")
        -- the delay callback only queues a game-thread job: still nothing created inside it
        takeDelay(H, idle.ms).f()
        eq(H.created, created, "the delay callback itself must not create widgets")
        runJobs(H)
        T.truthy(H.created > created, "the prebuild runs after the idle delay")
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
        takeDelay(H, 3000).f()
        runJobs(H)
        eq(H.created, created, "not idle: nothing may be created")
        local again = takeDelay(H, 500)
        T.truthy(again, "a recheck must be scheduled")
        again.f()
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
        takeDelay(H, 3000).f()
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
        takeDelay(H, 3000).f()
        runJobs(H, 2) -- the start check and the first batch
        local created = H.created
        panel.IsValid = function() return false end
        runJobs(H)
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
    local pending = takeDelay(H, 2000)
    restore()
    T.truthy(button)
    eq(pending, nil)
end)

test("title menu: pending lookup stops after normal injection", function()
    local H, _, restore = boot()
    local count = H.created
    assert(takeDelay(H, 2000)).f()
    runJobs(H)
    restore()
    eq(H.created, count)
    eq(takeDelay(H, 2000), nil)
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
        runJobs(H)
        T.contains(table.concat(H.printed), "panel prebuilt")
        T.truthy(H.created > created)
        local built = H.created
        assert(takeDelay(H, 3000)).f()
        runJobs(H)
        eq(H.created, built)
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
            assert(takeDelay(H, 400)).f()
            runJobs(H)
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
