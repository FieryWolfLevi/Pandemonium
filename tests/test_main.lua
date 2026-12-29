-- main.lua boot with a mock host: the title menu must initialise and register its hooks/notify.
local test, eq = T.test, T.eq

local function withHost(fn)
    local saved = {}
    local names = { "RegisterHook", "NotifyOnNewObject", "ExecuteInGameThread", "ExecuteWithDelay",
        "FindAllOf", "FindFirstOf", "RegisterKeyBind", "ModifierKey", "print", "LoopAsync" }
    for _, n in ipairs(names) do saved[n] = rawget(_G, n) end
    local rec = { hooks = {}, notifies = {}, printed = {}, delayed = {} }
    _G.RegisterHook = function(path, cb) rec.hooks[#rec.hooks + 1] = path; return 1, 1 end
    _G.NotifyOnNewObject = function(path, cb) rec.notifies[#rec.notifies + 1] = path; rec.notifyFns = rec.notifyFns or {}; rec.notifyFns[path] = cb; return 1 end
    _G.ExecuteInGameThread = function(f) f() end
    _G.ExecuteWithDelay = function(ms, f) rec.delayed[#rec.delayed + 1] = f end
    _G.FindAllOf = function() return {} end
    _G.FindFirstOf = function() return nil end
    _G.RegisterKeyBind = function() return 1 end
    _G.LoopAsync = function() return 1 end
    _G.ModifierKey = { CONTROL = 1, SHIFT = 2, ALT = 3 }
    _G.print = function(s) rec.printed[#rec.printed + 1] = tostring(s) end
    local oldP = { mods = PNDM.paths.mods, pak = PNDM.paths.pak, state = PNDM.paths.state }
    PNDM.paths.state = T.tmpdir() .. "state.json"
    PNDM.paths.mods = T.tmpdir()
    PNDM.paths.pak = T.tmpdir()
    local seenG = {}
    for k in pairs(_G) do seenG[k] = true end
    local ok, err = pcall(fn, rec)
    for _, n in ipairs(names) do _G[n] = saved[n] end
    PNDM.paths.mods, PNDM.paths.pak, PNDM.paths.state = oldP.mods, oldP.pak, oldP.state
    for k in pairs(_G) do if not seenG[k] then _G[k] = nil end end
    for _, m in ipairs({ "ui.title_menu", "core.registry" }) do package.loaded[m] = nil end
    if not ok then error(err, 0) end
end

test("main.lua: title menu initialises and registers its WB_Title_C hooks", function()
    withHost(function(rec)
        local chunk = assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/main.lua"))
        package.loaded["ui.title_menu"] = nil
        package.loaded["core.registry"] = nil
        chunk()
        local function has(list, s)
            for _, v in ipairs(list) do if v:find(s, 1, true) then return true end end
            return false
        end
        T.truthy(has(rec.hooks, "UINavComponent:OnButtonClicked"), "click hook not registered")
        T.truthy(has(rec.notifies, "UserWidget"), "UserWidget notify not registered")
        T.truthy(has(rec.notifies, "WB_Title_C"), "main.lua title notify not registered")
        local joined = table.concat(rec.printed)
        T.contains(joined, "[Pandemonium:UI] initialised", "title menu must log its initialisation")

        -- a new WB_Title_C widget must start the "wait for the widget tree" chain
        local fakeClass = { GetFName = function() return { ToString = function() return "WB_Title_C" end } end }
        local title = { GetClass = function() return fakeClass end, GetName = function() return "WB_Title_C_1" end,
            IsValid = function() return true end, GetAddress = function() return 1 end,
            GetFullName = function() return "W_1" end }
        local before = #rec.delayed
        rec.notifyFns["/Script/UMG.UserWidget"](title)
        T.truthy(#rec.delayed > before, "UserWidget notify must schedule the next title-tree check")
        T.contains(table.concat(rec.printed), "title screen seen")
    end)
end)

test("main.lua: a failing title menu init logs an ERROR line", function()
    withHost(function(rec)
        _G.RegisterHook = function() error("boom") end
        _G.NotifyOnNewObject = function() error("no notify") end
        package.loaded["ui.title_menu"] = nil
        package.loaded["core.registry"] = nil
        T.logs = {}
        assert(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/main.lua"))()
        local joined = table.concat(rec.printed)
        T.contains(joined, "[Pandemonium:UI] ERROR: click hook failed")
        T.contains(joined, "[Pandemonium:UI] ERROR: NotifyOnNewObject failed")
    end)
end)

test("main.lua: Shift Safe Mode session logs clearly and returns before loading mods", function()
    local oldSession = PNDM.session
    local oldOnError = PNDM.onScriptError
    PNDM.session = { noMods = true, safeMode = true }
    local before = #T.logs
    local ok, err = pcall(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/main.lua"))
    PNDM.session = oldSession
    PNDM.onScriptError = oldOnError
    assert(ok, err)
    local joined = table.concat(T.logs, "\n", before + 1)
    T.contains(joined, "Safe Mode triggered: starting without Lua mods this session")
    T.falsy(joined:find("found %d mod", 1, true))
    PNDM.session = { noMods = true, safeMode = false }
    before = #T.logs
    ok, err = pcall(loadfile(T_ROOT .. "/loader/PandemoniumLoader/Scripts/main.lua"))
    PNDM.session = oldSession
    assert(ok, err)
    joined = table.concat(T.logs, "\n", before + 1)
    T.contains(joined, "safe start: starting without mods this session")
end)
