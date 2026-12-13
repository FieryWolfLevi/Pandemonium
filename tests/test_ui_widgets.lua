local W = require("api.ui_widgets")
local test, eq, truthy, falsy = T.test, T.eq, T.truthy, T.falsy

test("ui widgets: panel option defaults and clamping", function()
    local o = W.normalizeOptions()
    eq(o.x, 80); eq(o.y, 100); eq(o.width, 460); eq(o.height, 360)
    eq(o.hidden, false); eq(o.input, true); eq(o.pause, false)
    local c = W.normalizeOptions({ title = "Hi", x = -10, y = 20, width = 10, height = 1, visible = false,
        input = false, pause = true, z = 55 })
    eq(c.title, "Hi"); eq(c.x, -10); eq(c.y, 20); eq(c.width, 80); eq(c.height, 48)
    eq(c.hidden, true); eq(c.input, false); eq(c.pause, true); eq(c.z, 55)
    eq(W.normalizeOptions({ title = "" }).title, nil)
    eq(W.normalizeOptions("Title").title, "Title")
    eq(W.normalizeOptions({ x = 0 / 0 }).x, 80)
end)

test("ui widgets: title entries validate callbacks and preserve ordering", function()
    local entry = W.normalizeTitleEntry("button", { text = "Workshop", order = 4, onClick = function() end })
    eq(entry.text, "Workshop"); eq(entry.order, 4); eq(entry.kind, "button")
    local screen = W.normalizeTitleEntry("screen", { title = "Options", build = function() end })
    eq(screen.title, "Options"); eq(screen.kind, "screen")
    local bad, why = W.normalizeTitleEntry("button", { text = "Missing callback" })
    eq(bad, nil); truthy(why)
    bad = W.normalizeTitleEntry("screen", { title = "Missing builder" })
    eq(bad, nil)
    local rec = { id = "TitleTest", enabled = true, cleanups = {} }
    local U = W.forMod(rec, {}, nil)
    local registered = {}
    local ok, buttonHandle = U.title.addButton({ text = "Action", order = 2, onClick = function() end })
    truthy(ok); truthy(buttonHandle:isActive()) -- registration queues before the title adapter exists
    W.setTitleAdapter({ replace = function(items) registered = items end })
    eq(#registered, 1); eq(registered[1].text, "Action")
    local called = 0
    truthy(U.title.addButton({ text = "Action", order = 2, onClick = function() called = called + 1 end }))
    eq(#registered, 1) -- a repeated title callback does not duplicate this mod's entry
    truthy(U.title.addScreen({ title = "Screen", order = 1, build = function(panel) panel:text("ready") end }))
    eq(#registered, 2); eq(registered[2].modId, "TitleTest")
    rec.enabled = false
    registered[2].onClick(); eq(called, 0)
    rec.enabled = true
    registered[2].onClick(); eq(called, 1)
    registered[1].onClick()
    truthy(buttonHandle:off()); falsy(buttonHandle:isActive()); eq(#registered, 1)
    truthy(require("core.ownership").drain(rec.cleanups))
    eq(#registered, 0)
    W.setTitleAdapter(nil)
end)

test("ui widgets: rows, checkbox and slider state", function()
    local st = W.newState({})
    W.addText(st, "hello")
    W.addButton(st, "Go", function() end)
    local cb = W.addCheckbox(st, "Enabled", true, function() end)
    local sl = W.addSlider(st, "Volume", 0, 10, 5, function() end)
    eq(#st.rows, 4); eq(st.rows[1].kind, "text"); eq(st.rows[2].kind, "button")
    eq(cb.value, true); eq(sl.value, 5)
    eq(W.niceStep(0, 10), 0.5); eq(W.niceStep(0, 100), 5)

    eq(W.toggleCheckbox(st, cb.id), false)
    eq(cb.value, false)
    eq(W.bumpSlider(st, sl.id, 1), 5.5)
    eq(W.setSlider(st, sl.id, 99), 10)
    eq(W.setSlider(st, sl.id, -99), 0)
    eq(W.setSlider(st, "nope", 4), nil)
    eq(W.toggleCheckbox(st, sl.id), nil)

    local swapped = W.addSlider(st, "Reverse", 10, 0, 99, nil)
    eq(swapped.min, 0); eq(swapped.max, 10); eq(swapped.value, 10)
end)

test("ui widgets: panel object methods in a headless environment", function()
    local rec = { id = "UiTest", enabled = true, cleanups = {} }
    local U = W.forMod(rec, {}, nil)
    eq(#rec.cleanups, 1)

    local p = U.panel({ title = "Test", width = 320, height = 220 })
    truthy(p); truthy(p:isVisible()); falsy(p:isDestroyed())
    p:text("a"):button("b", function() end):checkbox("c", true, function() end):slider("d", 0, 4, 2, function() end)
    eq(#p._state.rows, 4)
    p:hide(); falsy(p:isVisible())
    p:show(); truthy(p:isVisible())
    p:destroy(); truthy(p:isDestroyed()); falsy(p:isVisible())
    p:destroy(); p:text("after"); eq(#p._state.rows, 4)
    truthy(p:show():hide())
end)

test("ui widgets: cleanup destroys every panel and subtitle", function()
    local rec = { id = "UiCleanup", enabled = true, cleanups = {} }
    local U = W.forMod(rec, {}, nil)
    local a = U.panel({ hidden = true })
    local b = U.panel({ hidden = true })
    local m = U.message("t", "b", { "OK" }, function() end)
    rec.cleanups[1]()
    truthy(a:isDestroyed()); truthy(b:isDestroyed()); falsy(m:isOpen())
    rec.enabled = false
    falsy(U.subtitle("hello", 1))
end)

test("ui widgets: message buttons and duration helpers", function()
    local one = W.normalizeButtons(nil)
    eq(#one, 1); eq(one[1].label, "OK"); eq(one[1].value, "OK")
    local list = W.normalizeButtons({ "Yes", { label = "No", value = false }, 3 })
    eq(#list, 3); eq(list[2].label, "No"); eq(list[2].value, false); eq(list[3].label, "3")
    local single = W.normalizeButtons({ label = "Only", value = 7 })
    eq(#single, 1); eq(single[1].label, "Only"); eq(single[1].value, 7)
    local map = W.normalizeButtons({ ["A"] = 1, ["B"] = 2 })
    eq(map[1].label, "A"); eq(map[2].label, "B"); eq(map[2].value, 2)
    local many = {}
    for i = 1, 20 do many[i] = tostring(i) end
    eq(#W.normalizeButtons(many), 8)

    eq(W.clampSeconds(0), 0.5); eq(W.clampSeconds(100), 30); eq(W.clampSeconds("x"), 4); eq(W.clampSeconds(2.5), 2.5)
end)

test("ui widgets: spend rechecks balance and debits at most once per choice", function()
    local balance, deductions = 30, 0
    local ok, err, left = W.spend(20, function() return balance end, function(newBalance)
        deductions = deductions + 1
        balance = newBalance
        return true
    end)
    truthy(ok); eq(err, nil); eq(left, 10); eq(deductions, 1)
    local insufficient, why = W.spend(11, function() return balance end, function() deductions = deductions + 1; return true end)
    falsy(insufficient); eq(why, "insufficient funds"); eq(deductions, 1)
    local invalid = W.spend(1.5, function() return 100 end, function() return true end)
    falsy(invalid)
    eq(#W.spendButtons(20, 19), 1); eq(W.spendButtons(20, 19)[1], "Cancel")
    eq(#W.spendButtons(20, 20), 2); eq(W.spendButtons(20, nil)[2], "Buy")
end)

-- Image overlays (api/ui_overlay.lua)
do
local ov = require("api.ui_overlay")
local test, eq = T.test, T.eq

test("overlay: opacity fades in, holds and fades out", function()
    eq(ov.opacityAt(0, 3, 0.5, 1), 0)
    eq(ov.opacityAt(0.25, 3, 0.5, 1), 0.5)
    eq(ov.opacityAt(1.5, 3, 0.5, 1), 1)
    eq(ov.opacityAt(2.5, 3, 0.5, 1), 0.5)
    eq(ov.opacityAt(3, 3, 0.5, 1), 0)
    eq(ov.opacityAt(0, 3, 0, 0), 1) -- no fades: fully visible from the start
end)

test("overlay: game picture anchors cover the 16:9 area only", function()
    local x0, y0, x1, y1 = ov.gameAnchors(3440 / 1440)
    eq(y0, 0); eq(y1, 1)
    T.truthy(x0 > 0.1 and x1 < 0.9 and math.abs((x0 + x1) / 2 - 0.5) < 1e-9)
    local a, b, c, d = ov.gameAnchors(16 / 9)
    eq(a, 0); eq(b, 0); eq(c, 1); eq(d, 1)
    local e, f, g, h = ov.gameAnchors(4 / 3) -- taller window: bars above and below
    eq(e, 0); eq(g, 1); T.truthy(f > 0 and h < 1)
    local i, j, k, l = ov.gameAnchors(nil)
    eq(i, 0); eq(j, 0); eq(k, 1); eq(l, 1)
end)
end

test("overlay: cleanup cancels deferred preload and prevents new shows", function()
    local savedDelay = ExecuteWithDelay
    local queued = {}
    ExecuteWithDelay = function(_, fn) queued[#queued + 1] = fn end
    local m = { id = "overlay", cleanups = {} }
    local facade = require("api.ui_overlay").forMod(m, {}, {})
    local h = facade.overlay({ image = "image.png" })
    eq(#queued, 1)
    m.cleanups[#m.cleanups]()
    queued[1]()
    eq(#queued, 1)
    eq(h:show(), false)
    ExecuteWithDelay = savedDelay
end)

test("ui widgets: nested focus returns to the remaining owner and reports input restore failure", function()
    local globals = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf" }
    local saved = {}
    for _, name in ipairs(globals) do saved[name] = _G[name] end
    local function widget()
        return setmetatable({
            IsValid = function() return true end,
            IsInViewport = function() return true end,
        }, { __index = function()
            return function() return setmetatable({}, { __index = function() return function() end end }) end
        end })
    end
    local focus, reject = nil, false
    local pc = { IsValid = function() return true end, bShowMouseCursor = false }
    function pc:SetShowMouseCursor(value) self.bShowMouseCursor = value end
    local library = {
        IsValid = function() return true end,
        Create = widget,
        SetInputModeGameAndUI = function(_, _, host) focus = host end,
        SetInputModeGameOnly = function()
            if reject then return false, "input mode rejected" end
            focus = nil
        end,
    }
    _G.StaticFindObject = function(path)
        if path:find("WidgetBlueprintLibrary", 1, true) then return library end
        return widget()
    end
    _G.StaticConstructObject = widget
    _G.FindFirstOf = function(class) if class == "PlayerController" then return pc end end
    _G.FindAllOf = function() return {} end

    local ok, err = pcall(function()
        local a, b = { id = "FocusA" }, { id = "FocusB" }
        local first = W.forMod(a, {}, nil).panel({})
        local second = W.forMod(b, {}, nil).panel({})
        eq(focus, second._host); eq(pc.bShowMouseCursor, true)
        local drain = require("core.ownership").drain
        b.enabled = false
        truthy(drain(b.cleanups)); eq(focus, first._host); truthy(second:isDestroyed())
        a.enabled, reject = false, true
        local restored, detail = drain(a.cleanups)
        falsy(restored); T.contains(detail, "UI focus")
        eq(pc.bShowMouseCursor, false); truthy(first:isDestroyed())
    end)
    for _, name in ipairs(globals) do _G[name] = saved[name] end
    assert(ok, err)
end)

test("ui widgets: title registration cleanup reports adapter failure and leaves other owners active", function()
    local a, b = { id = "RegisteredA" }, { id = "RegisteredB" }
    local ua, ub = W.forMod(a, {}, nil), W.forMod(b, {}, nil)
    local registered, reject = {}, false
    W.setTitleAdapter({ replace = function(items)
        registered = items
        if reject then return false, "adapter rejected refresh" end
    end })
    local ok, err = pcall(function()
        local _, aa = ua.title.addButton({ text = "A", onClick = function() end })
        local _, ab = ua.title.addButton({ text = "B", onClick = function() end })
        local _, other = ub.title.addButton({ text = "Other", onClick = function() end })
        eq(#registered, 3)
        a.enabled, reject = false, true
        local drain = require("core.ownership").drain
        local removed, detail = drain(a.cleanups)
        falsy(removed); T.contains(detail, "title registration: adapter rejected refresh")
        falsy(aa:isActive()); falsy(ab:isActive())
        truthy(other:isActive()); eq(#registered, 1); eq(registered[1].text, "Other")
        reject = false
        truthy(drain(b.cleanups))
    end)
    W.setTitleAdapter(nil)
    assert(ok, err)
end)
