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
        require("core.input_ownership").shared:observeMode({ kind = "gameOnly" })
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

test("ui widgets: banner, confirm, spendPrompt, choiceModal, and JSON settingsPanel", function()
    local globals = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf", "ExecuteWithDelay" }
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
    local pc = { IsValid = function() return true end, bShowMouseCursor = false }
    function pc:SetShowMouseCursor(v) self.bShowMouseCursor = v end
    local library = {
        IsValid = function() return true end,
        Create = widget,
        SetInputMode_GameAndUIEx = function() end,
        SetInputMode_GameOnly = function() end,
    }
    _G.StaticFindObject = function(path)
        if path:find("WidgetBlueprintLibrary", 1, true) then return library end
        return widget()
    end
    _G.StaticConstructObject = widget
    _G.FindFirstOf = function(class) if class == "PlayerController" then return pc end end
    _G.FindAllOf = function() return {} end
    local delayed = {}
    _G.ExecuteWithDelay = function(_, fn) delayed[#delayed + 1] = fn end

    local okTest, errTest = pcall(function()
        local json = require("core.json")
        local rec = { id = "UiNew", name = "UiNew", enabled = true, dir = T.tmpdir(), cleanups = {} }
        local stored = {}
        local coinGets, coinAdds = 0, 0
        local fakeMod = {
            id = rec.id, name = rec.name,
            config = {
                get = function(k) return stored[k] end,
                set = function(k, v) stored[k] = v; return true end,
            },
            game = {
                player = {
                    getCoins = function() coinGets = coinGets + 1; return 50 end,
                    addCoins = function() coinAdds = coinAdds + 1; return true end,
                },
            },
        }
        local fakeApi = {
            fs = {
                read = function(p)
                    if p:find("mod.json", 1, true) then
                        return json.encode({
                            title = "Demo Config",
                            settings = {
                                { key = "enabled", label = "Enabled", type = "bool", default = true },
                                { key = "rate", label = "Rate", type = "number", min = 1, max = 5, step = 1, default = 2 },
                                { key = "mode", label = "Mode", type = "choice", choices = { "A", "B" }, default = "A" },
                            },
                        })
                    end
                    return nil, "not found"
                end,
            },
        }
        local U = W.forMod(rec, fakeApi, fakeMod)

        local b = U.banner({ title = "Notice", text = "Hello", seconds = 2 })
        truthy(b:isOpen())
        b:close(); falsy(b:isOpen())

        -- Non-spending confirm never reads or deducts coins.
        local c = U.confirm({ title = "Sure?", text = "Proceed?" })
        truthy(c:isOpen()); eq(coinGets, 0); eq(coinAdds, 0)
        c:close(); falsy(c:isOpen())

        local okSpend, spHandle = U.spendPrompt({ cost = 20 })
        truthy(okSpend); truthy(spHandle:isOpen()); eq(coinGets, 1); eq(coinAdds, 0)
        spHandle:close(); falsy(spHandle:isOpen())
        local okSpend2, spHandle2 = U.confirmSpend({ cost = 10 })
        truthy(okSpend2); truthy(spHandle2:isOpen()); eq(coinGets, 2); eq(coinAdds, 0)
        spHandle2:close(); falsy(spHandle2:isOpen())

        local cm = U.choiceModal({ title = "Pick", choices = { "One", "Two" }, cancelLabel = "Back" })
        truthy(cm:isOpen()); cm:close(); falsy(cm:isOpen())

        local changedKey, changedVal
        local sp, err = U.settingsPanel({
            path = "mod.json",
            onChange = function(k, v) changedKey, changedVal = k, v end,
        })
        eq(err, nil); truthy(sp); truthy(sp:isVisible())
        eq(sp:getValues().rate, 2)
        local okSet = sp:setValue("mode", "B")
        truthy(okSet); eq(stored.mode, "B"); eq(changedKey, "mode"); eq(changedVal, "B")
        sp:resetDefaults()
        eq(sp:getValues().mode, "A"); eq(stored.mode, "A")
        sp:destroy(); truthy(sp:isDestroyed())
    end)

    for _, name in ipairs(globals) do _G[name] = saved[name] end
    assert(okTest, errTest)
end)

test("ui widgets: UE5 SetInputMode_GameAndUIEx, SetUserFocus, and pause restoration", function()
    local globals = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf" }
    local saved = {}
    for _, name in ipairs(globals) do saved[name] = _G[name] end

    local focused, inputMode, pausedState = nil, nil, false
    local function widget()
        return setmetatable({
            IsValid = function() return true end,
            IsInViewport = function() return true end,
            SetUserFocus = function(self) focused = self end,
            SetKeyboardFocus = function() end,
        }, { __index = function()
            return function() return setmetatable({}, { __index = function() return function() end end }) end
        end })
    end
    local pc = { IsValid = function() return true end, bShowMouseCursor = false }
    function pc:SetShowMouseCursor(v) self.bShowMouseCursor = v end
    local world = { IsValid = function() return true end }
    local gs = {
        IsValid = function() return true end,
        IsGamePaused = function() return pausedState end,
        SetGamePaused = function(_, _, v) pausedState = v; return true end,
    }
    local library = {
        IsValid = function() return true end,
        Create = widget,
        SetInputMode_GameAndUIEx = function(_, _, host) inputMode = host end,
        SetInputMode_GameOnly = function() inputMode = "gameOnly" end,
    }
    _G.StaticFindObject = function(path)
        if path:find("WidgetBlueprintLibrary", 1, true) then return library end
        if path:find("GameplayStatics", 1, true) then return gs end
        return widget()
    end
    _G.StaticConstructObject = widget
    _G.FindFirstOf = function(class)
        if class == "PlayerController" then return pc end
        if class == "World" then return world end
    end
    _G.FindAllOf = function() return {} end

    local ok, err = pcall(function()
        require("core.input_ownership").shared:observeMode({ kind = "gameOnly" })
        local rec = { id = "UE5Focus", enabled = true, cleanups = {} }
        local U = W.forMod(rec, {}, nil)
        local m = U.confirm({ title = "PauseTest", text = "Body", pause = true })
        eq(pausedState, true); eq(pc.bShowMouseCursor, true)
        eq(inputMode, m._host); eq(focused, m._host)
        m:close()
        eq(pausedState, false); eq(pc.bShowMouseCursor, false); eq(inputMode, "gameOnly")
    end)
    for _, name in ipairs(globals) do _G[name] = saved[name] end
    assert(ok, err)
end)

test("ui widgets: title-visible leases mark hosts focusable and restore nested focus", function()
    local globals = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf" }
    local saved = {}
    for _, name in ipairs(globals) do saved[name] = _G[name] end
    local focus = nil
    local function widget()
        return setmetatable({
            IsValid = function() return true end,
            IsInViewport = function() return true end,
            SetUserFocus = function(self) self._focusCalled = true; focus = self end,
            SetKeyboardFocus = function() end,
            bIsFocusable = false,
        }, { __index = function()
            return function() return setmetatable({}, { __index = function() return function() end end }) end
        end })
    end
    local pc = { IsValid = function() return true end, bShowMouseCursor = false }
    function pc:SetShowMouseCursor(value) self.bShowMouseCursor = value end
    local library = {
        IsValid = function() return true end,
        Create = widget,
        SetInputMode_GameAndUIEx = function() end,
        SetInputMode_GameOnly = function() end,
    }
    local world = widget()
    _G.StaticFindObject = function(path)
        if path:find("WidgetBlueprintLibrary", 1, true) then return library end
        return widget()
    end
    _G.StaticConstructObject = widget
    _G.FindFirstOf = function(class)
        if class == "PlayerController" then return pc end
        if class == "World" then return world end
    end
    -- A visible title screen makes acquireInput skip SetInputMode_GameAndUIEx (modeSet stays false).
    _G.FindAllOf = function(class)
        if class == "WB_Title_C" then
            return { { IsValid = function() return true end, IsInViewport = function() return true end } }
        end
        return {}
    end

    local ok, err = pcall(function()
        local a, b = { id = "TitleFocusA", enabled = true, cleanups = {} },
            { id = "TitleFocusB", enabled = true, cleanups = {} }
        local first = W.forMod(a, {}, nil).panel({})
        local second = W.forMod(b, {}, nil).panel({})
        eq(second._host.bIsFocusable, true, "panel host is marked focusable before SetUserFocus")
        eq(first._host.bIsFocusable, true)
        eq(focus, second._host)
        b.enabled = false
        truthy(require("core.ownership").drain(b.cleanups))
        eq(focus, first._host, "nested release restores focus without an input-mode restore")
        eq(pc.bShowMouseCursor, true)
        a.enabled = false
        truthy(require("core.ownership").drain(a.cleanups))
        eq(pc.bShowMouseCursor, false)
        truthy(first:isDestroyed()); truthy(second:isDestroyed())
    end)
    for _, name in ipairs(globals) do _G[name] = saved[name] end
    assert(ok, err)
end)

test("ui widgets: slider steppers/drag and checkbox native activation update in place; teardown removes delegated handlers", function()
    local globals = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf",
        "RegisterHook", "ExecuteWithDelay", "BindDelegate", "FText", "FName" }
    local saved = {}
    for _, name in ipairs(globals) do saved[name] = _G[name] end
    local previousWidgets = package.loaded["api.ui_widgets"]
    package.loaded["api.ui_widgets"] = nil
    local Wd = require("api.ui_widgets")

    local okTest, errTest = pcall(function()
        local created = 0
        local nextBind = 0
        local ownedNames = {}
        local checkboxBindUnavailable = false
        local function newSlot()
            local s = { Padding = { Left = 0, Top = 0, Right = 0, Bottom = 0 },
                VerticalAlignment = 2, HorizontalAlignment = 2 }
            function s:SetPadding(m) self.Padding = m end
            function s:SetSize(v) self.Size = v end
            function s:SetHorizontalAlignment(v) self.HorizontalAlignment = v end
            function s:SetVerticalAlignment(v) self.VerticalAlignment = v end
            function s:SetAnchors(v) self.Anchors = v end
            function s:SetAlignment(v) self.Alignment = v end
            function s:SetPosition(v) self.Position = v end
            function s:SetAutoSize(v) self.AutoSize = v end
            function s:SetOffsets(v) self.Offsets = v end
            function s:SetZOrder(v) self.ZOrder = v end
            return s
        end
        local function newWidget(cls)
            created = created + 1
            local w = { _cls = cls, _name = cls .. "_" .. created, _id = created,
                _children = {}, Font = { Size = 20 }, _text = "", _visibility = 0 }
            function w:IsValid() return true end
            function w:IsInViewport() return true end
            function w:GetName() return self._name end
            function w:GetFullName() return "Mock." .. self._name .. "_" .. self._id end
            function w:GetClass() return { GetName = function() return self._cls end } end
            function w:AddChild(c) self._children[#self._children + 1] = c; return newSlot() end
            function w:AddChildToVerticalBox(c) self._children[#self._children + 1] = c; return newSlot() end
            function w:AddChildToHorizontalBox(c) self._children[#self._children + 1] = c; return newSlot() end
            function w:AddChildToOverlay(c) self._children[#self._children + 1] = c; return newSlot() end
            function w:AddChildToCanvas(c) self._children[#self._children + 1] = c; return newSlot() end
            function w:GetChildrenCount() return #self._children end
            function w:GetChildAt(i) return self._children[i + 1] end
            function w:ClearChildren()
                self._children = {}
                self._clearCount = (self._clearCount or 0) + 1
            end
            function w:SetContent(c) self._content = c end
            function w:AddToViewport() self._inViewport = true end
            function w:RemoveFromViewport() self._inViewport = false end
            function w:RemoveFromParent() end
            function w:SetVisibility(v) self._visibility = v end
            function w:GetVisibility() return self._visibility end
            function w:SetBrushColor(c) self._brush = c end
            function w:SetPadding(m) self._padding = m end
            function w:SetText(t)
                self._text = type(t) == "table" and (t.text or "") or tostring(t or "")
            end
            function w:GetText() return { ToString = function() return self._text end } end
            function w:SetColorAndOpacity(c) self._color = c end
            function w:SetAutoWrapText() end
            function w:SetJustification(v) self._justification = v end
            function w:SetMinDesiredWidth(v) self._minWidth = v end
            function w:SetShadowOffset() end
            function w:SetShadowColorAndOpacity() end
            function w:SetFont(f) self._font = f.Size end
            function w:SetIsChecked(v)
                self._checked = v
                if self._notifyOnSet then
                    for _, handle in ipairs(self._checkboxBindingsList or {}) do
                        local entry = (self._checkboxBindings or {})[handle]
                        if entry and not entry.removed then
                            entry.cb({ get = function() return v end })
                        end
                    end
                end
            end
            function w:IsChecked() return self._checked == true end
            function w:SetMinValue(v) self._minValue = v end
            function w:SetMaxValue(v) self._maxValue = v end
            function w:SetStepSize(v) self._stepSize = v end
            function w:SetValue(v)
                self._value = v
                self._setValueCalls = (self._setValueCalls or 0) + 1
                for _, handle in ipairs(self._bindingsList or {}) do
                    local entry = (self._bindings or {})[handle]
                    if entry and not entry.removed then entry.cb({ get = function() return v end }) end
                end
            end
            function w:GetValue() return self._value end
            function w:SetUserFocus() self._focused = true end
            function w:SetKeyboardFocus() self._keyboard = true end
            function w:PreConstruct() self._preconstructed = true end
            function w:SwitchTextColorToDefault() end
            w.OnValueChanged = { _adds = 0 }
            function w.OnValueChanged:Add(cb)
                nextBind = nextBind + 1
                self._adds = self._adds + 1
                w._bindings = w._bindings or {}
                w._bindings[nextBind] = { cb = cb, removed = false }
                w._bindingsList = w._bindingsList or {}
                w._bindingsList[#w._bindingsList + 1] = nextBind
                return nextBind
            end
            function w.OnValueChanged:Remove(handle)
                local entry = (w._bindings or {})[handle]
                if not entry or entry.removed then return false end
                entry.removed = true
                w._removedHandles = w._removedHandles or {}
                w._removedHandles[#w._removedHandles + 1] = handle
                return true
            end
            w.OnCheckStateChanged = { _adds = 0 }
            function w.OnCheckStateChanged:Add(cb)
                if checkboxBindUnavailable then return nil end
                nextBind = nextBind + 1
                self._adds = self._adds + 1
                w._checkboxBindings = w._checkboxBindings or {}
                w._checkboxBindings[nextBind] = { cb = cb, removed = false }
                w._checkboxBindingsList = w._checkboxBindingsList or {}
                w._checkboxBindingsList[#w._checkboxBindingsList + 1] = nextBind
                return nextBind
            end
            function w.OnCheckStateChanged:Remove(handle)
                local entry = (w._checkboxBindings or {})[handle]
                if not entry or entry.removed then return false end
                entry.removed = true
                w._checkboxRemoved = w._checkboxRemoved or {}
                w._checkboxRemoved[#w._checkboxRemoved + 1] = handle
                return true
            end
            return w
        end
        local function classObject(path)
            return { _path = path, IsValid = function() return true end }
        end
        local function makeNavButton()
            local btn = newWidget("WB_UINavButton_Text_C")
            local sizeBox = newWidget("SizeBox")
            local nav = newWidget("UINavButtonBase")
            local label = newWidget("TextBlock")
            nav.WidgetStyle = { Normal = {}, Hovered = {}, Pressed = {} }
            function nav:SetStyle(style) self._style = style end
            btn.NavButton, btn.NavText = nav, label
            local slot = newSlot()
            function nav:GetContentSlot() return slot end
            sizeBox._children = { nav }
            nav._children = { label }
            btn.WidgetTree = { RootWidget = sizeBox }
            btn.SizeBox_0 = sizeBox
            btn._label = label
            btn._navButton = nav
            btn._contentSlot = slot
            btn.SetText = function(self, t)
                local s = type(t) == "table" and (t.text or "") or tostring(t or "")
                self._text = s
                label._text = s
            end
            btn.GetText = function() return { ToString = function() return label._text end } end
            return btn
        end
        local library = { IsValid = function() return true end }
        function library:Create(host, cls, pc)
            if pc ~= nil then return newWidget("UserWidget") end
            return makeNavButton()
        end
        function library:SetInputMode_GameAndUIEx() return true end
        function library:SetInputMode_GameOnly() return true end
        local pc = { IsValid = function() return true end, bShowMouseCursor = false }
        function pc:SetShowMouseCursor(v) self.bShowMouseCursor = v end
        local world = newWidget("World")
        _G.StaticFindObject = function(path)
            if path:find("WidgetBlueprintLibrary", 1, true) then return library end
            return classObject(path)
        end
        _G.StaticConstructObject = function(cls, outer, fname)
            local clsName = "Widget"
            if type(cls) == "table" and cls._path then
                clsName = cls._path:match("([%w_]+)$") or cls._path
            end
            local w = newWidget(clsName)
            if clsName == "WidgetTree" and fname then w._name = tostring(fname) end
            return w
        end
        _G.FText = function(s) return { text = s, ToString = function(self) return self.text end } end
        _G.FName = function(s) return s end
        _G.FindFirstOf = function(cls)
            if cls == "World" then return world end
            if cls == "PlayerController" then return pc end
        end
        _G.FindAllOf = function() return {} end
        _G.RegisterHook = function(path)
            ownedNames[path] = true
            return true
        end
        _G.ExecuteWithDelay = function(_, fn) fn() end
        _G.BindDelegate = function(obj, property, cb)
            T.truthy(property == "OnValueChanged" or property == "OnCheckStateChanged",
                "unexpected delegate property " .. tostring(property))
            nextBind = nextBind + 1
            local bindings = property == "OnCheckStateChanged" and "_checkboxBindings" or "_bindings"
            local list = property == "OnCheckStateChanged" and "_checkboxBindingsList" or "_bindingsList"
            obj[bindings] = obj[bindings] or {}
            obj[bindings][nextBind] = { cb = cb, removed = false }
            obj[list] = obj[list] or {}
            obj[list][#obj[list] + 1] = nextBind
            return nextBind
        end

        local rec = { id = "UiInPlace", enabled = true, cleanups = {} }
        local poll, stopped
        local U = Wd.forMod(rec, {}, {timer = {every = function(_, fn)
            poll, stopped = fn, false
            return {cancel = function() stopped = true end}
        end}})
        local changesA, changesB = {}, {}
        local p = U.panel({ title = "QA Panel", x = 40, y = 40, width = 460, height = 360,
            buttonBackground = "#FF0000", buttonColor = "#FFFF00" })
        p:text("QA Text")
        local clicks, toggles = 0, {}
        p:button("QA Choice: A", function() clicks = clicks + 1 end)
        p:checkbox("QA Toggle", false, function(v) toggles[#toggles + 1] = v end)
        p:slider("QA Slider", 0, 10, 5, function(v) changesA[#changesA + 1] = v end, 1)
        p:slider("Other Slider", -1, 1, 0, function(v) changesB[#changesB + 1] = v end, 0.5)

        local st = p._state
        local sliderRow = st.rows[4]
        local otherRow = st.rows[5]
        local ref = p._rowRefs[sliderRow.id]
        local otherRef = p._rowRefs[otherRow.id]
        T.truthy(ref and otherRef)
        local host, root, content, rows = p._host, p._root, p._content, p._rows
        local slider, valueText, minus, plus = ref.slider, ref.valueText, ref.minus, ref.plus
        local otherSlider, otherValue = otherRef.slider, otherRef.valueText
        local contentClears, rowClears = content._clearCount, rows._clearCount
        local map = rawget(_G, "__PNDM_UI_WIDGET_BUTTONS")
        local minusKey, plusKey = minus:GetFullName(), plus:GetFullName()
        eq(type(map[minusKey]), "function")
        eq(type(map[plusKey]), "function")
        local activeBindCount = #slider._bindingsList
        eq(activeBindCount, 1, "one live delegate per slider")
        eq(slider._stepSize, 1, "the native slider step matches the row step")
        local widgetsBefore = created

        -- stepper minus / plus / repeated click update value and label in place
        map[minusKey]()
        eq(sliderRow.value, 4); eq(slider._value, 4); eq(valueText._text, "4")
        eq(changesA[#changesA], 4)
        map[plusKey]()
        map[plusKey]()
        eq(sliderRow.value, 6); eq(slider._value, 6); eq(valueText._text, "6")
        eq(changesA[#changesA], 6)
        eq(#changesA, 3)
        -- The native Slider updates its value before OnValueChanged fires. A drag
        -- callback snaps the stored/label value but must not call SetValue back into
        -- the native widget (doing that under the pointer killed dragging).
        local entry = slider._bindings[slider._bindingsList[1]]
        local setCallsBeforeDrag = slider._setValueCalls
        slider._value = 8.4
        entry.cb({ get = function() return 8.4 end })
        eq(sliderRow.value, 8); eq(valueText._text, "8")
        eq(slider._value, 8.4, "drag callback must not snap the native slider under the pointer")
        eq(slider._setValueCalls, setCallsBeforeDrag, "drag callback must not call SetValue")
        eq(changesA[#changesA], 8)
        eq(#changesA, 4, "internal SetValue does not re-enter the drag callback")
        -- Raw numeric delegate parameter and a missing :get() fall back to GetValue().
        slider._value = 2.6
        entry.cb(2.6)
        eq(sliderRow.value, 3); eq(valueText._text, "3"); eq(slider._value, 2.6)
        eq(changesA[#changesA], 3); eq(#changesA, 5)
        slider._value = 4.4
        entry.cb({})
        eq(sliderRow.value, 4); eq(valueText._text, "4"); eq(slider._value, 4.4)
        eq(changesA[#changesA], 4); eq(#changesA, 6)
        -- independent second slider/state stays untouched
        eq(otherRow.value, 0); eq(otherSlider._value, 0); eq(otherValue._text, "0")
        eq(#changesB, 0)
        eq(p._rowRefs[sliderRow.id], ref)
        eq(p._rowRefs[otherRow.id], otherRef)
        eq(ref.hb, ref.hb); eq(ref.slider, slider); eq(ref.valueText, valueText)
        eq(p._host, host); eq(p._root, root); eq(p._content, content); eq(p._rows, rows)
        eq(created, widgetsBefore, "no widgets rebuilt on in-place slider updates")
        eq(content._clearCount, contentClears)
        eq(rows._clearCount, rowClears)
        eq(#slider._bindingsList, activeBindCount, "no duplicate delegate bindings")
        eq(type(map[minusKey]), "function")

        -- boundary values clamp and keep the label synchronised
        slider._value = 0
        entry.cb({ get = function() return -5 end })
        eq(sliderRow.value, 0); eq(valueText._text, "0"); eq(slider._value, 0)
        eq(changesA[#changesA], 0); eq(#changesA, 7)
        -- the next stepper click still syncs the native slider back to the stored value
        map[minusKey]()
        eq(slider._value, 0); eq(sliderRow.value, 0); eq(valueText._text, "0")
        map[plusKey]()
        eq(slider._value, 1); eq(sliderRow.value, 1); eq(valueText._text, "1")

        -- Some game versions move the thumb without forwarding OnValueChanged.
        local previousCount, previousWrites = #changesA, slider._setValueCalls
        slider._value = 6.7
        poll()
        eq(valueText._text, "7"); eq(sliderRow.value, 7)
        eq(slider._setValueCalls, previousWrites)
        entry.cb(6.7)
        poll()
        eq(#changesA, previousCount + 1, "late delegates must not duplicate drag changes")

        -- Repeated clicks must keep the original controls and scroll container alive.
        local rowRef = p._rowRefs[sliderRow.id]
        local oldSlider = rowRef.slider
        local oldHandle = oldSlider._bindingsList[1]
        local beforeRedraw = content._clearCount
        local choiceButton
        for _, child in ipairs(rows._children) do
            if child._cls == "WB_UINavButton_Text_C" and child._label._text == "QA Choice: A" then
                choiceButton = child
                break
            end
        end
        T.truthy(choiceButton)
        map[choiceButton:GetFullName()]()
        eq(content._clearCount, beforeRedraw, "button click must not rebuild the panel")
        map[choiceButton:GetFullName()]()
        eq(clicks, 2)
        local overlay = rows._children[3]
        eq(overlay._children[1]._label._text, "QA Toggle")
        eq(overlay._children[1]._navButton._style.Normal.TintColor.SpecifiedColor.G, 0)
        eq(overlay._children[1].TextDefaultColor.B, 0)
        local toggle = map[overlay._children[1]:GetFullName()]
        local check = overlay._children[2]._children[1]
        toggle()
        eq(check._checked, true); eq(toggles[1], true)
        toggle()
        eq(check._checked, false); eq(toggles[2], false)
        eq(#toggles, 2)
        eq(created, widgetsBefore)
        eq(rows._clearCount, rowClears)
        eq(content._clearCount, beforeRedraw)
        eq(p._rowRefs[sliderRow.id].slider, oldSlider)
        T.truthy(not oldSlider._bindings[oldHandle].removed)

        -- Native checkbox activation (keyboard/gamepad/accessibility) uses the
        -- bound OnCheckStateChanged delegate, updates the stored row value and
        -- invokes the callback once without rebuilding the panel.
        local cbRow = st.rows[3]
        local cbRef = p._rowRefs[cbRow.id]
        T.truthy(cbRef and cbRef.checkbox == check)
        eq(check.Font.Size, 20)
        eq(overlay._children[1]._label._text, "QA Toggle")
        eq(#check._checkboxBindingsList, 1)
        T.truthy(check._checkboxBindings[check._checkboxBindingsList[1]])
        local checkEntry = check._checkboxBindings[check._checkboxBindingsList[1]]
        local function activateNative(checked)
            check._checked = checked
            checkEntry.cb({ get = function() return checked end })
        end
        activateNative(true)
        eq(cbRow.value, true); eq(check._checked, true); eq(toggles[3], true)
        eq(#toggles, 3)
        -- A later pointer row click toggles from the synchronised stored value.
        toggle()
        eq(cbRow.value, false); eq(check._checked, false); eq(toggles[4], false)
        -- A game version that broadcasts from programmatic SetIsChecked still
        -- runs the row callback exactly once (re-entrancy guard plus value check).
        check._notifyOnSet = true
        toggle()
        eq(cbRow.value, true); eq(check._checked, true); eq(toggles[5], true)
        eq(#toggles, 5, "programmatic SetIsChecked must not run the row callback twice")
        check._notifyOnSet = nil
        -- A native activation to the current value is idempotent; a real change
        -- runs once and keeps row/native/callback state consistent.
        activateNative(true)
        eq(#toggles, 5)
        activateNative(false)
        eq(cbRow.value, false); eq(check._checked, false); eq(toggles[6], false)
        eq(#toggles, 6)
        eq(created, widgetsBefore)
        eq(rows._clearCount, rowClears)
        eq(content._clearCount, beforeRedraw)

        -- An explicit structural change must still rebuild and release old delegates.
        local oldCheck = p._rowRefs[cbRow.id].checkbox
        local oldCheckHandle = oldCheck._checkboxBindingsList[1]
        p:text("New row")
        eq(content._clearCount, beforeRedraw + 1)
        T.truthy(oldSlider._bindings[oldHandle].removed, "old slider delegate removed on redraw")
        T.truthy(oldCheck._checkboxBindings[oldCheckHandle].removed, "old checkbox delegate removed on redraw")
        T.truthy(p._rowRefs[sliderRow.id].slider ~= oldSlider, "redraw builds fresh slider widget")
        eq(p._rowRefs[sliderRow.id].slider._value, sliderRow.value)
        T.truthy(p._rowRefs[cbRow.id].checkbox ~= oldCheck, "redraw builds fresh checkbox widget")

        -- explicit destroy tears down the new delegates and button registration
        local newSlider = p._rowRefs[sliderRow.id].slider
        local newHandle = newSlider._bindingsList[1]
        local newCheck = p._rowRefs[cbRow.id].checkbox
        local newCheckHandle = newCheck._checkboxBindingsList[1]
        local newMinusKey = p._rowRefs[sliderRow.id].minus:GetFullName()
        eq(type(map[newMinusKey]), "function")
        p:destroy()
        T.truthy(newSlider._bindings[newHandle].removed)
        T.truthy(newCheck._checkboxBindings[newCheckHandle].removed)
        eq(stopped, true)
        eq(map[newMinusKey], nil)
        eq(p._host, nil); eq(p._root, nil)
        eq(#p._sliderBinds, 0)
        eq(#p._checkboxBinds, 0)

        -- automatic mod-disable cleanup destroys a reopened panel and its delegate
        local p2 = U.panel({ title = "Cleanup Panel" })
        p2:slider("Cleanup", 0, 5, 2, function() end, 1)
        local cleanupSlider = p2._rowRefs[p2._state.rows[1].id].slider
        local cleanupHandle = cleanupSlider._bindingsList[1]
        rec.enabled = false
        T.truthy(require("core.ownership").drain(rec.cleanups))
        T.truthy(p2:isDestroyed())
        T.truthy(cleanupSlider._bindings[cleanupHandle].removed)

        -- Without the native BindDelegate global, binding falls back to delegate:Add/Remove.
        local savedBind = _G.BindDelegate
        _G.BindDelegate = nil
        rec.enabled = true
        local p3 = U.panel({ hidden = true })
        p3:slider("Fallback bind", 0, 4, 1, function() end, 1)
        p3:show()
        local fallbackSlider = p3._rowRefs[p3._state.rows[1].id].slider
        eq(fallbackSlider.OnValueChanged._adds, 1)
        eq(#p3._sliderBinds, 1)
        local fallbackEntry = fallbackSlider._bindings[fallbackSlider._bindingsList[1]]
        fallbackSlider._value = 3.4
        fallbackEntry.cb({ get = function() return 3.4 end })
        eq(p3._state.rows[1].value, 3); eq(fallbackSlider._value, 3.4)
        local fallbackHandle = p3._sliderBinds[1].handle
        p3:destroy()
        T.truthy(fallbackSlider._bindings[fallbackHandle].removed)

        -- Checkbox delegate property Add/Remove fallback binds and unbinds too.
        local p4 = U.panel({ hidden = true })
        local p4Toggles = {}
        p4:checkbox("Fallback checkbox", false, function(v) p4Toggles[#p4Toggles + 1] = v end)
        p4:show()
        local p4Row = p4._state.rows[1]
        local p4Ref = p4._rowRefs[p4Row.id]
        local p4Check = p4Ref.checkbox
        eq(p4Check.OnCheckStateChanged._adds, 1)
        eq(#p4._checkboxBinds, 1)
        local p4Handle = p4._checkboxBinds[1].handle
        local p4Entry = p4Check._checkboxBindings[p4Check._checkboxBindingsList[1]]
        p4Entry.cb({ get = function() return true end })
        eq(p4Row.value, true); eq(p4Check._checked, true); eq(#p4Toggles, 1)
        p4:destroy()
        T.truthy(p4Check._checkboxBindings[p4Handle].removed)

        -- When neither native binding path is available, warn once and keep the
        -- pointer row working (bounded pointer-only fallback).
        checkboxBindUnavailable = true
        local p5 = U.panel({ hidden = true })
        local p5Toggles = {}
        p5:checkbox("Pointer-only checkbox", false, function(v) p5Toggles[#p5Toggles + 1] = v end)
        p5:show()
        eq(p5._inst.warned.checkbox_bind, true)
        eq(#p5._checkboxBinds, 0)
        local p5Overlay = p5._rows._children[1]
        local p5Bg = p5Overlay._children[1]
        map[p5Bg:GetFullName()]()
        eq(p5._state.rows[1].value, true)
        eq(p5._rowRefs[p5._state.rows[1].id].checkbox._checked, true)
        eq(#p5Toggles, 1)
        p5:destroy()
        checkboxBindUnavailable = false
        _G.BindDelegate = savedBind
    end)
    package.loaded["api.ui_widgets"] = previousWidgets
    for _, name in ipairs(globals) do _G[name] = saved[name] end
    assert(okTest, errTest)
end)

-- H30: panel button label styling and optional colours.
local function srgbByte(b)
    local v = b / 255
    if v <= 0.04045 then return v / 12.92 end
    return ((v + 0.055) / 1.055) ^ 2.4
end
test("ui widgets: parseColor accepts strict hex and fresh uppercase tables only", function()
    local c, err = W.parseColor("#1e90ff")
    eq(err, nil); T.truthy(c)
    eq(c.R, srgbByte(0x1e)); eq(c.G, srgbByte(0x90)); eq(c.B, srgbByte(0xff)); eq(c.A, 1)
    local upper = W.parseColor("#AABBCC")
    eq(upper.R, srgbByte(0xaa)); eq(upper.G, srgbByte(0xbb)); eq(upper.B, srgbByte(0xcc)); eq(upper.A, 1)
    local alpha = W.parseColor("#aBcDeF80")
    eq(alpha.R, srgbByte(0xab)); eq(alpha.A, 0x80 / 255)
    local zero = W.parseColor("#00000000")
    eq(zero.R, 0); eq(zero.A, 0)
    local white = W.parseColor("#FFFFFFFF")
    eq(white.A, 1)

    local caller = { R = 0.1, G = 0.2, B = 0.3 }
    local t = W.parseColor(caller)
    eq(t.R, 0.1); eq(t.G, 0.2); eq(t.B, 0.3); eq(t.A, 1)
    T.truthy(t ~= caller)
    t.R = 0.9; eq(caller.R, 0.1)
    local callerAlpha = { R = 0.25, G = 0.5, B = 0.75, A = 0 }
    local ta = W.parseColor(callerAlpha)
    eq(ta.R, 0.25); eq(ta.A, 0); T.truthy(ta ~= callerAlpha)
    ta.A = 1; eq(callerAlpha.A, 0)

    local badValues = {
        "", "#", "#12345", "#1234567", "#123456789", "#1234567890", "123456", "12345678",
        "#GGGGGG", "#12345g", "#123456g0", " #ffffff", "#ffffff ", "#f fffff", "#ffff\n",
        "#-12345", 0xffffff, 1, true, false, function() end, {}, { 0, 0, 0 },
        { r = 0, g = 0, b = 0 }, { R = 0, G = 0, b = 0 }, { R = 0, G = 0, B = 0, a = 1 },
        { R = 0, G = 0, B = 0, X = 0 }, { R = 0, G = 0 }, { R = 0, G = 0, B = 0, A = 1, extra = 1 },
        { R = 0 / 0, G = 0, B = 0 }, { R = 0, G = math.huge, B = 0 },
        { R = 0, G = 0, B = -math.huge }, { R = -0.01, G = 0, B = 0 },
        { R = 0, G = 0, B = 1.01 }, { R = 0, G = 0, B = 0, A = 1.5 },
        { R = "0.5", G = 0, B = 0 }, { R = 0, G = 0, B = 0, A = false },
        { R = true, G = 0, B = 0 }, { [1] = 0, [2] = 0, [3] = 0 },
    }
    for index, value in ipairs(badValues) do
        local okColor, why = W.parseColor(value)
        eq(okColor, nil, "bad colour " .. tostring(index))
        T.truthy(type(why) == "string" and why ~= "", "bad colour reason " .. tostring(index))
    end
end)

test("ui widgets: panel colour defaults validate, warn and fall back independently", function()
    local opts, warnings = W.normalizeOptionsDetailed({
        title = "Theme", x = 10, buttonBackground = "#102030",
        buttonColor = { R = 1, G = 0.5, B = 0, A = 0.8 },
    })
    eq(opts.title, "Theme"); eq(opts.x, 10)
    eq(opts.buttonBackground.R, srgbByte(0x10)); eq(opts.buttonBackground.A, 1)
    eq(opts.buttonColor.G, 0.5); eq(opts.buttonColor.A, 0.8)
    eq(#warnings, 0)

    local legacy = W.normalizeOptions({ title = "Plain", width = 320 })
    eq(legacy.buttonBackground, nil); eq(legacy.buttonColor, nil)
    eq(legacy.width, 320)

    local invalid, list = W.normalizeOptionsDetailed({
        buttonBackground = "#12345", buttonColor = { R = 0 / 0, G = 0, B = 0 },
        unknownTheme = 1,
    })
    eq(invalid.buttonBackground, nil); eq(invalid.buttonColor, nil)
    local keys = {}
    for _, item in ipairs(list) do keys[item.key] = item end
    T.truthy(keys.panel_buttonBackground); T.truthy(keys.panel_buttonColor)
    T.truthy(keys.panel_option_unknownTheme)
    eq(#list, 3)

    local partial, partialWarnings = W.normalizeOptionsDetailed({
        buttonBackground = "#010203", buttonColor = "not-a-colour",
    })
    T.truthy(partial.buttonBackground); eq(partial.buttonColor, nil)
    eq(#partialWarnings, 1); eq(partialWarnings[1].key, "panel_buttonColor")

    -- Caller tables are not retained or mutated.
    local caller = { R = 0.2, G = 0.3, B = 0.4 }
    local copy = W.normalizeOptions({ buttonBackground = caller })
    copy.buttonBackground.R = 0.9
    eq(caller.R, 0.2)
end)

test("ui widgets: optional panel theme normalises background, title and frame options", function()
    local legacy = W.normalizeOptions({ title = "Plain", width = 320 })
    eq(legacy.background, nil); eq(legacy.frame, nil)
    eq(legacy.titleColor, nil); eq(legacy.titlePlacement, "outside")
    eq(legacy.titleAlign, "left"); eq(legacy.titlePadding.Left, 0)
    eq(legacy.titlePadding.Bottom, 0)

    local callerPadding = { Left = 4, Top = 2, Right = 6, Bottom = 8 }
    local callerFrameColor = { R = 0.2, G = 0.3, B = 0.4 }
    local opts, warnings = W.normalizeOptionsDetailed({
        background = "#10203080", titleColor = { R = 1, G = 0.5, B = 0.25, A = 0.75 },
        titlePlacement = "inside", titleAlign = "center", titlePadding = callerPadding,
        frame = { color = callerFrameColor, width = 6, placement = "outer",
            padding = { Left = 1, Top = 2, Right = 3, Bottom = 4 } },
    })
    eq(#warnings, 0)
    eq(opts.background.R, srgbByte(0x10)); eq(opts.background.A, 0x80 / 255)
    eq(opts.titleColor.G, 0.5); eq(opts.titleColor.A, 0.75)
    eq(opts.titlePlacement, "inside"); eq(opts.titleAlign, "center")
    eq(opts.titlePadding.Left, 4); eq(opts.titlePadding.Bottom, 8)
    eq(opts.frame.asset, false)
    eq(opts.frame.color.R, 0.2); eq(opts.frame.color.A, 1)
    eq(opts.frame.width, 6); eq(opts.frame.placement, "outer")
    eq(opts.frame.padding.Left, 1); eq(opts.frame.padding.Bottom, 4)
    -- Caller tables are copied, never retained or mutated.
    callerPadding.Left = 99; callerFrameColor.R = 99
    eq(opts.titlePadding.Left, 4); eq(opts.frame.color.R, 0.2)

    -- frame=true and an empty table prefer the native frame asset with solid fallback defaults.
    local bare, bareWarnings = W.normalizeOptionsDetailed({ frame = true })
    eq(#bareWarnings, 0); eq(bare.frame.asset, true)
    eq(bare.frame.width, 2); eq(bare.frame.placement, "inner")
    eq(bare.frame.color.A, 1)
    local empty, emptyWarnings = W.normalizeOptionsDetailed({ frame = {} })
    eq(#emptyWarnings, 0); eq(empty.frame.asset, true)
    local requested, requestedWarnings = W.normalizeOptionsDetailed({
        frame = { asset = true, color = "#112233", width = 5 },
    })
    eq(#requestedWarnings, 0); eq(requested.frame.asset, true)
    eq(requested.frame.width, 5)

    -- Invalid colours/placement/alignment/padding/asset and unknown frame fields warn and fall back.
    local invalid, list = W.normalizeOptionsDetailed({
        background = "#oops", titleColor = { R = 2, G = 0, B = 0 },
        titlePlacement = "inner", titleAlign = "middle", titlePadding = { Left = -1 },
        frame = { color = "bad", width = -5, placement = "middle",
            padding = { Bottom = 0 / 0 }, asset = "yes", bogus = 1 },
    })
    eq(invalid.background, nil); eq(invalid.titleColor, nil)
    eq(invalid.titlePlacement, "outside"); eq(invalid.titleAlign, "left")
    eq(invalid.titlePadding.Left, 0); eq(invalid.frame.color.R, 0.66)
    eq(invalid.frame.width, 2); eq(invalid.frame.placement, "inner")
    eq(invalid.frame.padding.Bottom, 0); eq(invalid.frame.asset, false)
    local keys = {}
    for _, item in ipairs(list) do keys[item.key] = true end
    for _, key in ipairs({
        "panel_background", "panel_titleColor", "panel_titlePlacement", "panel_titleAlign",
        "panel_titlePadding", "panel_frame_color", "panel_frame_width", "panel_frame_placement",
        "panel_frame_padding", "panel_frame_asset", "panel_frame_option_bogus",
    }) do T.truthy(keys[key], "missing warning " .. key) end
    eq(#list, 11)

    local huge, hugeW = W.normalizeOptionsDetailed({ frame = { width = math.huge } })
    eq(huge.frame.width, 2); eq(hugeW[1].key, "panel_frame_width")
    local nan, nanW = W.normalizeOptionsDetailed({ frame = { width = 0 / 0 } })
    eq(nan.frame.width, 2); eq(nanW[1].key, "panel_frame_width")
    local negative, negW = W.normalizeOptionsDetailed({ frame = { width = -3 } })
    eq(negative.frame.width, 2); eq(negW[1].key, "panel_frame_width")
    local oversized, overW = W.normalizeOptionsDetailed({ frame = { width = 999 } })
    eq(oversized.frame.width, 64); eq(overW[1].key, "panel_frame_width")
    T.contains(overW[1].fmt, "clamped")
    local notNumber, nnW = W.normalizeOptionsDetailed({ frame = { width = "5" } })
    eq(notNumber.frame.width, 2); eq(nnW[1].key, "panel_frame_width")
    -- Extra title/frame padding accepts a single number and clamps to the supported maximum.
    local numberPad = W.normalizeOptions({ titlePadding = 5, frame = { width = 2, padding = 3 } })
    eq(numberPad.titlePadding.Right, 5); eq(numberPad.frame.padding.Bottom, 3)
    eq(W.normalizeOptions({ titlePadding = 999 }).titlePadding.Top, 64)
end)

test("ui widgets: panel theme layout handles inner, outer, asset fallback and small panels", function()
    local plain = W.panelThemeLayout(W.normalizeOptions({ title = "Plain", width = 460, height = 360 }), true)
    eq(plain.frame, nil); eq(plain.hostW, 460); eq(plain.hostH, 360)
    eq(plain.contentW, 424); eq(plain.rowWidth, 408)
    eq(plain.titleManaged, false); eq(plain.assetFrame, false)

    local inner = W.panelThemeLayout(W.normalizeOptions({
        title = "Inner", width = 460, height = 360,
        frame = { width = 6, padding = { Left = 2, Top = 2, Right = 2, Bottom = 2 } },
    }), true)
    eq(inner.assetFrame, false); eq(inner.hostW, 460); eq(inner.hostH, 360)
    eq(inner.frameBoxW, 424); eq(inner.frameBoxH, 292)
    eq(inner.inset.Left, 8); eq(inner.contentW, 408); eq(inner.contentH, 276)
    eq(inner.rowWidth, 392); eq(inner.titleManaged, true)

    local outer = W.panelThemeLayout(W.normalizeOptions({
        title = "Outer", width = 460, height = 360,
        frame = { width = 6, placement = "outer",
            padding = { Left = 2, Top = 2, Right = 2, Bottom = 2 } },
    }), true)
    eq(outer.hostW, 476); eq(outer.hostH, 416)
    eq(outer.contentW, 424); eq(outer.contentH, 332)
    eq(outer.rowWidth, 408, "outer frame preserves the unstyled content dimensions")

    local inside = W.panelThemeLayout(W.normalizeOptions({
        title = "Inside", width = 460, height = 360, titlePlacement = "inside", frame = true,
    }), true)
    eq(inside.assetFrame, true); eq(inside.titleManaged, true)
    eq(inside.hostW, 460); eq(inside.hostH, 360)
    eq(inside.contentW, math.floor(424 * 0.83))
    eq(inside.rowWidth, math.max(120, inside.contentW - 16))

    local assetOuter = W.panelThemeLayout(W.normalizeOptions({
        title = "AssetOuter", width = 460, height = 360, frame = { placement = "outer" },
    }), true)
    eq(assetOuter.assetFrame, true)
    T.truthy(assetOuter.hostW > 460 and assetOuter.hostH > 360)
    eq(assetOuter.contentW, 424); eq(assetOuter.contentH, 332)
    eq(assetOuter.rowWidth, 408)

    -- Asset unavailable: frame=true falls back to the solid frame defaults.
    local fallback = W.panelThemeLayout(W.normalizeOptions({ frame = true }), false)
    eq(fallback.assetFrame, false); eq(fallback.frame.width, 2)
    eq(fallback.hostW, 460); eq(fallback.contentW, 420)

    -- Narrow/small panels clamp an inner frame so minimum content bounds remain.
    local small = W.normalizeOptions({ width = 80, height = 48, frame = { width = 40 } })
    eq(small.frame.width, 2)
    local smallLayout = W.panelThemeLayout(small, true)
    eq(smallLayout.contentW, 40); eq(smallLayout.contentH, 16)
    eq(smallLayout.rowWidth, 120)
    eq(smallLayout.hostW, 80); eq(smallLayout.hostH, 48)
    -- A panel too short for a separate title row places the title inside instead of overflowing.
    local shortTitle = W.normalizeOptions({ title = "Tiny", width = 80, height = 48, frame = { width = 40 } })
    eq(shortTitle.frame.width, 0)
    local tinyLayout = W.panelThemeLayout(shortTitle, true)
    eq(tinyLayout.titleManaged, false); eq(tinyLayout.contentW, 44)
    eq(tinyLayout.contentH, 20); eq(tinyLayout.hostW, 80); eq(tinyLayout.hostH, 48)
end)

test("ui widgets: themed panel rendering honours background, frame placement and fallback without extra rebuilds", function()
    local globals = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf", "FName", "FText" }
    local saved = {}
    for _, name in ipairs(globals) do saved[name] = rawget(_G, name) end
    local previousWidgets = package.loaded["api.ui_widgets"]
    package.loaded["api.ui_widgets"] = nil
    local Wd = require("api.ui_widgets")
    local okTest, errTest = pcall(function()
        local created = 0
        local function newSlot()
            local s = {}
            local function setter(key) return function(self, value) self[key] = value end end
            for _, key in ipairs({ "Padding", "Size", "HorizontalAlignment", "VerticalAlignment",
                "Anchors", "Alignment", "Position", "AutoSize", "Offsets", "ZOrder" }) do
                s["Set" .. key] = setter(key)
            end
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
            return s
        end
        local function newWidget(cls)
            created = created + 1
            local w = { _cls = cls, _name = cls .. "_" .. created, _children = {},
                Font = { Size = 20 }, _text = "", _visibility = 0 }
            function w:IsValid() return true end
            function w:IsInViewport() return self._inViewport == true end
            function w:GetName() return self._name end
            function w:GetFullName() return "Mock." .. self._name end
            function w:GetClass() return { GetName = function() return self._cls end } end
            local function child(parent, c)
                parent._children[#parent._children + 1] = c
                local slot = newSlot()
                c._slot = slot
                return slot
            end
            function w:AddChild(c) self._content = c; return child(self, c) end
            function w:AddChildToVerticalBox(c) return child(self, c) end
            function w:AddChildToHorizontalBox(c) return child(self, c) end
            function w:AddChildToOverlay(c) return child(self, c) end
            function w:AddChildToCanvas(c) return child(self, c) end
            function w:GetChildrenCount() return #self._children end
            function w:GetChildAt(i) return self._children[i + 1] end
            function w:ClearChildren() self._children = {}; self._clearCount = (self._clearCount or 0) + 1 end
            function w:SetContent(c) self._content = c end
            function w:AddToViewport() self._inViewport = true end
            function w:RemoveFromViewport() self._inViewport = false end
            function w:RemoveFromParent() end
            function w:SetVisibility(v) self._visibility = v end
            function w:GetVisibility() return self._visibility end
            function w:SetBrushColor(c) self._brush = c end
            function w:SetPadding(m) self._padding = m end
            function w:SetText(t)
                self._text = type(t) == "table" and (t.text or "") or tostring(t or "")
            end
            function w:GetText() return { ToString = function() return self._text end } end
            function w:SetColorAndOpacity(c) self._color = c end
            function w:SetAutoWrapText() end
            function w:SetJustification(v) self._justification = v end
            function w:SetMinDesiredWidth(v) self._minWidth = v end
            function w:SetShadowOffset() end
            function w:SetShadowColorAndOpacity() end
            function w:SetFont(f) self._font = f.Size end
            function w:PreConstruct() end
            return w
        end
        local function classObject(path)
            return { _path = path, IsValid = function() return true end }
        end
        local nativeAvailable = false
        local library = { IsValid = function() return true end }
        function library:Create(host, cls, pc)
            if pc ~= nil then return newWidget("UserWidget") end
            if nativeAvailable then
                local frame = newWidget("WB_Common_Frame_C")
                function frame:SetHeading(text) self.heading = text.text end
                return frame
            end
            error("unexpected widget create")
        end
        function library:SetInputMode_GameAndUIEx() return true end
        function library:SetInputMode_GameOnly() return true end
        local pc = { IsValid = function() return true end, bShowMouseCursor = false }
        function pc:SetShowMouseCursor(v) self.bShowMouseCursor = v end
        local world = newWidget("World")
        _G.StaticFindObject = function(path)
            if path:find("WidgetBlueprintLibrary", 1, true) then return library end
            if path:find("WB_Common_Frame", 1, true) and not nativeAvailable then return nil end
            return classObject(path)
        end
        _G.StaticConstructObject = function(cls, outer, fname)
            local clsName = type(cls) == "table" and cls._path and cls._path:match("([%w_]+)$") or "Widget"
            local w = newWidget(clsName)
            if clsName == "WidgetTree" and fname then w._name = tostring(fname) end
            return w
        end
        _G.FText = function(s) return { text = s, ToString = function(self) return self.text end } end
        _G.FName = function(s) return s end
        _G.FindFirstOf = function(cls)
            if cls == "World" then return world end
            if cls == "PlayerController" then return pc end
        end
        _G.FindAllOf = function() return {} end

        local rec = { id = "ThemeRender", enabled = true, cleanups = {} }
        local logs = {}
        local fakeMod = { log = { warn = function(fmt, ...)
            local ok, s = pcall(string.format, tostring(fmt), ...)
            logs[#logs + 1] = ok and s or tostring(fmt)
        end } }
        local U = Wd.forMod(rec, {}, fakeMod)

        -- Unstyled defaults are structurally unchanged: border -> content, title padded by 10.
        local plain = U.panel({ title = "Plain", x = 10, y = 20, width = 320, height = 200,
            input = false, pause = false })
        plain:text("row")
        plain:show()
        local plainTitle = plain._content._children[1]
        eq(plain._layout.frame, nil); eq(plain._frameBox, nil)
        eq(plain._border._brush.R, 0.018); eq(plain._border._brush.A, 0.94)
        eq(plain._border._padding.Left, 18); eq(plain._border._padding.Top, 14)
        eq(plainTitle._cls, "TextBlock"); eq(plainTitle._text, "Plain")
        eq(plainTitle._color.SpecifiedColor.R, 1); eq(plainTitle._justification, 0)
        eq(plainTitle._slot.Padding.Bottom, 10); eq(plain._rowWidth, 268)
        eq(plain._content._children[2]._cls, "ScrollBox")
        local plainHostSlot = plain._root._children[1]._slot
        eq(plainHostSlot.Size.X, 320); eq(plainHostSlot.Size.Y, 200)

        -- Background + title formatting with no frame keeps the original structure.
        local flat = U.panel({ title = "Coloured", x = 10, y = 20, width = 320, height = 200,
            background = "#10203080", titleColor = "#ffcc00", titleAlign = "center",
            titlePadding = { Left = 4, Top = 2, Right = 6, Bottom = 8 },
            input = false, pause = false })
        flat:text("row")
        flat:show()
        eq(flat._layout.frame, nil); eq(flat._frameBox, nil)
        eq(flat._border._brush.R, srgbByte(0x10)); eq(flat._border._brush.A, 0x80 / 255)
        local flatTitle = flat._content._children[1]
        eq(flatTitle._color.SpecifiedColor.R, srgbByte(0xff))
        eq(flatTitle._color.SpecifiedColor.G, srgbByte(0xcc))
        eq(flatTitle._justification, 1)
        eq(flatTitle._slot.Padding.Left, 4); eq(flatTitle._slot.Padding.Bottom, 18)

        -- Solid inner frame: four hit-test-invisible strips and an inset content slot.
        local inner = U.panel({ title = "Inner", x = 10, y = 20, width = 320, height = 240,
            background = "#00000040", titleColor = "#336699",
            frame = { color = "#336699", width = 6, placement = "inner", padding = 2 },
            input = false, pause = false })
        inner:text("row")
        inner:show()
        local frameBox = inner._frameBox
        T.truthy(frameBox and frameBox._cls == "CanvasPanel")
        eq(#frameBox._children, 5, "four strips plus the content box")
        for i = 1, 4 do
            local strip = frameBox._children[i]
            eq(strip._cls, "Border"); eq(strip._visibility, 3)
            eq(strip._brush.R, srgbByte(0x33)); eq(strip._brush.B, srgbByte(0x99))
        end
        local content = frameBox._children[5]
        eq(content, inner._content)
        eq(content._slot.Anchors.Minimum.X, 0); eq(content._slot.Anchors.Maximum.X, 1)
        eq(content._slot.Offsets.Left, 8); eq(content._slot.Offsets.Top, 8)
        eq(content._slot.Offsets.Right, 8); eq(content._slot.Offsets.Bottom, 8)
        eq(inner._layout.hostW, 320); eq(inner._layout.contentW, 268)
        eq(inner._rowWidth, 252)
        -- Title is managed outside the framed area and lives on the layout root.
        eq(inner._themeTitleManaged, true)
        local layoutRoot = inner._border._content
        eq(layoutRoot._children[1]._cls, "TextBlock")
        eq(layoutRoot._children[1]._text, "Inner")
        eq(layoutRoot._children[2], frameBox)
        eq(content._children[1]._cls, "ScrollBox")
        local outerTitle = layoutRoot._children[1]
        local firstStrip = frameBox._children[1]
        inner:hide(); inner:show()
        eq(inner._frameBox, frameBox, "hide/show reuses the frame box")
        eq(inner._border._content._children[1], outerTitle, "hide/show reuses the managed title")
        eq(inner._frameBox._children[1], firstStrip, "hide/show reuses the frame strips")
        eq(#inner._frameBox._children, 5, "no extra strips or content wrappers on show")
        eq(inner._themeFrame, nil)
        inner:destroy()

        -- Solid outer frame grows the host box so content keeps its unstyled width.
        local outer = U.panel({ title = "Outer", x = 10, y = 20, width = 320, height = 240,
            frame = { width = 4, placement = "outer" }, input = false, pause = false })
        outer:text("row")
        outer:show()
        eq(outer._layout.hostW, 328); eq(outer._layout.hostH, 288)
        eq(outer._layout.contentW, 284); eq(outer._rowWidth, 268)
        eq(outer._layout.contentW, plain._layout.contentW)
        eq(outer._border._slot.Size.X, 328); eq(outer._border._slot.Size.Y, 288)
        outer:destroy()

        -- frame=true falls back to a solid frame when the native asset is unavailable.
        local fallback = U.panel({ title = "Fallback", x = 10, y = 20, width = 320, height = 200,
            frame = true, input = false, pause = false })
        fallback:text("row")
        fallback:show()
        eq(fallback._layout.assetFrame, false); eq(fallback._themeFrame, nil)
        eq(#fallback._frameBox._children, 5)
        T.truthy(#logs >= 1 and logs[1]:find("solid frame", 1, true))
        fallback:destroy()

        nativeAvailable = true
        _G.FindFirstOf = function(cls)
            if cls == "WB_Title_C" then return newWidget(cls) end
            if cls == "World" then return world end
            if cls == "PlayerController" then return pc end
        end
        local native = U.panel({title="A long custom heading", frame=true, input=false})
        native:hide():show()
        eq(native._themeFrame.heading, "A long custom heading")
        eq(native._themeOuterTitle, nil)
        eq(native._content._children[1], native._scroll, "no duplicate title inside the frame")
        eq(native._frameBox._children[2], native._content, "no overlay on the native plaque")
        native:destroy()

        for _, opts in ipairs({{frame=true}, {frame=true, title=" "}, {frame=true, title=""}}) do
            local blank = U.panel(opts)
            blank:show()
            eq(blank._themeFrame.heading, "")
            eq(blank._themeOuterTitle, nil)
            eq(blank._frameBox._children[2], blank._content)
            eq(blank._content._children[1], blank._scroll)
            blank:destroy()
        end

        local inset = U.panel({title="Inset", frame=true, titlePlacement="inside", input=false})
        inset:show()
        eq(inset._themeFrame.heading, "Inset")
        eq(inset._content._children[1], inset._scroll)
        inset:destroy()

        -- Outside title can be placed inside the frame opening with titlePlacement="inside".
        local inside = U.panel({ title = "Inside", x = 10, y = 20, width = 320, height = 240,
            titlePlacement = "inside", frame = { width = 2 }, input = false, pause = false })
        inside:text("row")
        inside:show()
        eq(inside._themeTitleManaged, false)
        local innerContent = inside._content
        eq(innerContent._children[1]._cls, "TextBlock")
        eq(innerContent._children[1]._text, "Inside")
        eq(inside._layout.titleManaged, false)
        inside:destroy()
    end)
    package.loaded["api.ui_widgets"] = previousWidgets
    for _, name in ipairs(globals) do rawset(_G, name, saved[name]) end
    assert(okTest, errTest)
end)

test("ui widgets: button options override panel defaults per field and persist", function()
    local style, warnings = W.normalizeButtonOptions({
        background = "#ff0000", color = { R = 0, G = 1, B = 0 }, ignoredName = true,
    })
    eq(style.background.R, 1); eq(style.background.A, 1)
    eq(style.color.G, 1); eq(style.color.A, 1)
    eq(#warnings, 1); eq(warnings[1].key, "button_option_ignoredName")

    local badStyle, badWarnings = W.normalizeButtonOptions({
        background = "#12345", color = "#112233", unknownField = 2,
    })
    eq(badStyle.background, nil); T.truthy(badStyle.color)
    local keys = {}
    for _, item in ipairs(badWarnings) do keys[item.key] = item end
    T.truthy(keys.button_background); T.truthy(keys.button_option_unknownField)
    eq(#badWarnings, 2)

    local nonTable, ntWarnings = W.normalizeButtonOptions("#ffffff")
    eq(nonTable.background, nil); eq(nonTable.color, nil); eq(#ntWarnings, 1)

    local st = W.newState({
        width = 320, buttonBackground = "#202020", buttonColor = "#f0f0f0",
    })
    local caller = { background = "#ff0000" }
    local row = W.addButton(st, "Go", function() end, caller)
    T.truthy(row); eq(row.kind, "button"); eq(row.label, "Go")
    eq(row.style.background.R, 1); eq(row.style.background.G, 0)
    eq(row.style.color, nil) -- missing row field inherits the panel default
    eq(st.rows[1], row)
    caller.background = { R = 0, G = 1, B = 0, A = 1 }
    eq(row.style.background.R, 1, "caller mutation after add does not leak")

    local second = W.addButton(st, "Two", function() end, { color = "#00ff00" })
    T.truthy(second.style ~= row.style)
    eq(second.style.background, nil); eq(second.style.color.G, 1)
    row.style.color = { R = 0.25, G = 0.25, B = 0.25, A = 1 }

    local firstEffective = W.resolveButtonStyle(st.opts, row.style)
    eq(firstEffective.background.R, 1); eq(firstEffective.color.R, 0.25)
    local secondEffective = W.resolveButtonStyle(st.opts, second.style)
    eq(secondEffective.background.R, srgbByte(0x20)); eq(secondEffective.color.G, 1)
    eq(firstEffective.background.R, row.style.background.R)
    secondEffective.color.R = 0.9; T.truthy(second.style.color.G == 1)
    T.truthy(row.style.color.R ~= 0.9)

    -- Missing or invalid row fields fall to the valid panel default.
    local validSt = W.newState({ buttonBackground = "#010203", buttonColor = "#aabbcc" })
    local invalidRow = W.addButton(validSt, "Bad", function() end, {
        background = "bad", color = { R = 2, G = 0, B = 0 }, other = true,
    })
    eq(invalidRow.style.background, nil); eq(invalidRow.style.color, nil)
    local fallback = W.resolveButtonStyle(validSt.opts, invalidRow.style)
    eq(fallback.background.R, srgbByte(0x01)); eq(fallback.background.B, srgbByte(0x03))
    eq(fallback.color.R, srgbByte(0xaa)); eq(fallback.color.A, 1)

    -- Without options no row/panel style is synthesised and legacy calls still work.
    local plainSt = W.newState({ title = "Plain" })
    local plain = W.addButton(plainSt, "Plain", function() end)
    eq(plain.style.background, nil); eq(plain.style.color, nil)
    eq(plainSt.opts.buttonBackground, nil); eq(plainSt.opts.buttonColor, nil)
    local plainEffective = W.resolveButtonStyle(plainSt.opts, plain.style)
    eq(plainEffective.background, nil); eq(plainEffective.color, nil)

    local legacySt = W.newState({})
    local legacyText = W.addText(legacySt, "hello")
    local legacyCheckbox = W.addCheckbox(legacySt, "Enabled", true, function() end)
    local legacySlider = W.addSlider(legacySt, "Volume", 0, 10, 5, function() end)
    eq(legacyText.style, nil); eq(legacyCheckbox.style, nil); eq(legacySlider.style, nil)
end)

test("ui widgets: panel colour warnings emit once at ingestion and state survives lifecycle", function()
    local logs = {}
    local fakeMod = { log = { warn = function(fmt, ...)
        local ok, s = pcall(string.format, tostring(fmt), ...)
        logs[#logs + 1] = ok and s or tostring(fmt)
    end } }
    local rec = { id = "UiTheme", enabled = true, cleanups = {} }
    local U = W.forMod(rec, {}, fakeMod)

    local p = U.panel({
        hidden = true, buttonBackground = "bad", bogusPanel = true,
        buttonColor = "#112233",
    })
    T.truthy(p); T.truthy(not p:isDestroyed())
    eq(p._state.opts.buttonBackground, nil)
    eq(p._state.opts.buttonColor.R, srgbByte(0x11))
    eq(#logs, 2, "one warning for invalid panel field, one for unknown option")

    p:button("Good", function() end, { background = "#445566", unknownRow = 1 })
    eq(#logs, 3, "unknown row option warns; valid background applies")
    eq(p._state.rows[1].style.background.R, srgbByte(0x44))

    p:button("Bad", function() end, { background = "nope", color = "#778899" })
    eq(#logs, 4, "invalid row background warns and falls to panel default/native")
    eq(p._state.rows[2].style.background, nil)
    eq(p._state.rows[2].style.color.R, srgbByte(0x77))

    -- Another row is a distinct context and warns once for that row.
    p:button("Bad2", function() end, { background = "still-bad" })
    eq(#logs, 5)
    eq(p._state.rows[3].style.background, nil)
    -- Re-adding a row with the same bad context (same generated id path) still applies, and
    -- the panel explicitly deduplicates only identical context keys through inst:warn.
    p:button("Bad2b", function() end, { background = "still-bad", color = "also-bad" })
    eq(#logs, 7)

    -- Hide/show preserve defaults/rows; destroy retains row state but stops using it.
    p:hide(); eq(p:isVisible(), false)
    p:show(); eq(p:isVisible(), true)
    eq(#p._state.rows, 4)
    eq(p._state.opts.buttonColor.R, srgbByte(0x11))
    p:destroy()
    eq(#p._state.rows, 4, "destroy retains row state but stops using it")
    eq(p._state.opts.buttonColor.R, srgbByte(0x11))
    p:button("AfterDestroy", function() end, { color = "#ffffff" })
    eq(#p._state.rows, 4)

    -- A second panel starts with fresh defaults and does not share row tables.
    local q = U.panel({ hidden = true, buttonBackground = "#010101" })
    eq(q._state.opts.buttonBackground.R, srgbByte(0x01))
    T.truthy(q._state.opts.buttonBackground ~= p._state.opts.buttonColor)
    q:destroy()
end)

-- H30: native style helper mocks (fresh reflected style, setters, warnings, fail-soft).
test("ui widgets: native style helpers mutate fresh reflected style and reject raw Button Style", function()
    local sentinel = { texture = true }
    local template = {
        Normal = { ResourceObject = sentinel, DrawAs = 3, TintColor = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 } },
        Hovered = { ResourceObject = sentinel, DrawAs = 3, TintColor = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 } },
        Pressed = { ResourceObject = sentinel, DrawAs = 3, TintColor = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 } },
        NormalForeground = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 },
        HoveredForeground = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 },
        PressedForeground = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 },
        NormalPadding = { Left = 8, Top = 0, Right = 8, Bottom = 0 },
        PressedPadding = { Left = 8, Top = 2, Right = 8, Bottom = 0 },
    }
    local function deepcopy(v)
        if type(v) ~= "table" then return v end
        local o = {}
        for k, x in pairs(v) do o[k] = deepcopy(x) end
        return o
    end
    local stored = deepcopy(template)
    local setStyleCalls = 0
    local rawButtonStyleWrites = 0
    local widget = setmetatable({
        IsValid = function() return true end,
        SetStyle = function(_, st) setStyleCalls = setStyleCalls + 1; stored = deepcopy(st) end,
        SetBackgroundColor = function() error("SetBackgroundColor fallback must not run") end,
        SetColorAndOpacity = function() error("SetColorAndOpacity fallback must not run") end,
    }, {
        __index = function(_, k)
            if k == "WidgetStyle" then return deepcopy(stored) end
            if k == "Button Style" then return template end
        end,
        __newindex = function(_, k, v) if k == "Button Style" then rawButtonStyleWrites = rawButtonStyleWrites + 1 end end,
    })
    local bg = { R = 0.2, G = 0.4, B = 0.6, A = 0.8 }
    eq(W.applyButtonStyle(widget, { background = bg }), true)
    eq(setStyleCalls, 1)
    eq(rawButtonStyleWrites, 0)
    -- Template and caller colour are untouched; the stored reflected style has solid tinted states.
    T.truthy(template.Normal.ResourceObject == sentinel)
    eq(template.Normal.DrawAs, 3)
    eq(template.PressedPadding.Top, 2)
    eq(template.Normal.TintColor.SpecifiedColor.R, 1)
    eq(bg.R, 0.2)
    -- Normal keeps the requested colour exactly; Hovered/Pressed are visibly distinct
    -- derived solid fills with the requested alpha preserved.
    local normal = stored.Normal
    eq(normal.DrawAs, 1); eq(normal.ResourceObject, nil)
    eq(normal.TintColor.SpecifiedColor.R, 0.2); eq(normal.TintColor.SpecifiedColor.G, 0.4)
    eq(normal.TintColor.SpecifiedColor.B, 0.6); eq(normal.TintColor.SpecifiedColor.A, 0.8)
    eq(normal.TintColor.ColorUseRule, 0)
    for _, name in ipairs({ "Hovered", "Pressed" }) do
        local b = stored[name]
        eq(b.DrawAs, 1); eq(b.ResourceObject, nil)
        eq(b.TintColor.ColorUseRule, 0)
        eq(b.TintColor.SpecifiedColor.A, 0.8)
        local d = math.abs(b.TintColor.SpecifiedColor.R - normal.TintColor.SpecifiedColor.R)
            + math.abs(b.TintColor.SpecifiedColor.G - normal.TintColor.SpecifiedColor.G)
            + math.abs(b.TintColor.SpecifiedColor.B - normal.TintColor.SpecifiedColor.B)
        T.truthy(d > 0.01, "styled state must be visibly distinct from normal: " .. name)
    end
    local hd = math.abs(stored.Hovered.TintColor.SpecifiedColor.R - stored.Pressed.TintColor.SpecifiedColor.R)
        + math.abs(stored.Hovered.TintColor.SpecifiedColor.G - stored.Pressed.TintColor.SpecifiedColor.G)
        + math.abs(stored.Hovered.TintColor.SpecifiedColor.B - stored.Pressed.TintColor.SpecifiedColor.B)
    T.truthy(hd > 0.01, "hover and pressed brushes must differ")
    -- Native button-style padding is preserved (including pressed top padding so the label
    -- keeps vanilla press movement); no zero-padding override is assumed.
    eq(stored.NormalPadding.Top, 0); eq(stored.NormalPadding.Bottom, 0)
    eq(stored.NormalPadding.Left, 8); eq(stored.NormalPadding.Right, 8)
    eq(stored.PressedPadding.Top, 2); eq(stored.PressedPadding.Bottom, 0)
    eq(stored.PressedPadding.Left, 8); eq(stored.PressedPadding.Right, 8)

    stored = deepcopy(template)
    local options = W.normalizeOptions({buttonBackground="#000000", buttonHoverTint="#FF0000"})
    local tint = W.resolveButtonStyle(options, W.normalizeButtonOptions({tint="#00FFFF", color="#FFFFFF"}))
    eq(tint.background, nil)
    eq(W.applyButtonStyle(widget, tint), true)
    for _, state in ipairs({"Normal", "Hovered", "Pressed"}) do
        eq(stored[state].ResourceObject.texture, true)
        eq(stored[state].DrawAs, 3)
        eq(stored[state].TintColor.SpecifiedColor.R, state == "Hovered" and 1 or 0)
    end
    eq(stored.Normal.TintColor.SpecifiedColor.G, 1)
    eq(stored.Hovered.TintColor.SpecifiedColor.G, 0)

    -- Direct pure helper changes only the requested brush.
    local style = deepcopy(template)
    eq(W.setBrushSolidColor(style, "Normal", { R = 1, G = 0, B = 0, A = 1 }), true)
    eq(style.Normal.TintColor.SpecifiedColor.R, 1); eq(style.Normal.TintColor.SpecifiedColor.G, 0)
    eq(style.Normal.DrawAs, 1); eq(style.Normal.ResourceObject, nil)
    eq(style.Hovered.DrawAs, 3)

    -- Missing or failing style/setter is reported false and does not run text-tinting fallbacks.
    local noStyle = { IsValid = function() return true end, WidgetStyle = nil,
        SetStyle = function() error("unexpected") end }
    eq(W.applyButtonStyle(noStyle, { background = bg }), false)
    local rejectStyle = { IsValid = function() return true end, WidgetStyle = deepcopy(stored),
        SetStyle = function() error("rejected") end }
    eq(W.applyButtonStyle(rejectStyle, { background = bg }), false)

    -- Text setters use fresh LinearColor/SlateColor tables and preserve all fields.
    local outerCalls, labelCalls = {}, {}
    local outer = setmetatable({}, {
        __index = function(_, k) return nil end,
        __newindex = function(t, k, v) rawset(t, k, v); outerCalls[k] = v end,
    })
    function outer:SwitchTextColorToDefault() outerCalls.switch = true end
    local label = {}
    function label:SetColorAndOpacity(v) labelCalls.color = v end
    local textColor = { R = 1, G = 0.8, B = 0.2, A = 1 }
    eq(W.applyButtonText(outer, label, textColor), true)
    eq(outerCalls.bUseTextColor, true)
    eq(outerCalls.TextDefaultColor.R, 1); eq(outerCalls.TextDefaultColor.G, 0.8)
    T.truthy(outerCalls.TextDefaultColor ~= textColor)
    T.truthy(outerCalls.TextDefaultColor ~= outerCalls.TextNavigatedColor)
    eq(outerCalls.switch, true)
    eq(labelCalls.color.ColorUseRule, 0); eq(labelCalls.color.SpecifiedColor.B, 0.2)
    -- A failing label setter is reported false.
    local badLabel = {}
    eq(W.applyButtonText(outer, badLabel, textColor), false)
end)

-- H30 triage: a failed foreground-style assignment is a partial style failure.
-- applyButtonStyle must report it and applyAttachedButtonStyle must warn once with
-- nav_style_fill, while still applying the working fields and calling SetStyle fail-soft.
test("ui widgets: foreground style failure is reported and warns through attached style", function()
    local function brush()
        return { ResourceObject = { texture = true }, DrawAs = 3,
            TintColor = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 } }
    end
    local function foreground()
        return { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 }
    end
    local function setup(failPressed)
        local current = {
            Normal = brush(), Hovered = brush(), Pressed = brush(),
            NormalForeground = foreground(), HoveredForeground = foreground(),
            NormalPadding = { Left = 8, Top = 0, Right = 8, Bottom = 0 },
            PressedPadding = { Left = 8, Top = 2, Right = 8, Bottom = 0 },
        }
        if failPressed then
            setmetatable(current, {
                __index = function(_, k)
                    if k == "PressedForeground" then return foreground() end
                end,
                __newindex = function(_, k, v)
                    if k == "PressedForeground" then error("foreground style setter rejected") end
                    rawset(_, k, v)
                end,
            })
        else
            current.PressedForeground = foreground()
        end
        local setStyleCalls, stored = 0, nil
        local widget = setmetatable({
            IsValid = function() return true end,
            SetStyle = function(_, st) setStyleCalls = setStyleCalls + 1; stored = st end,
        }, {
            __index = function(_, k)
                if k == "WidgetStyle" then return current end
            end,
        })
        return widget, current, function() return setStyleCalls, stored end
    end
    local color = { R = 1, G = 0.8, B = 0.2, A = 0.7 }

    -- Partial failure: PressedForeground rejects both assignment paths; the other
    -- foregrounds and the background states are still applied and SetStyle still runs.
    local widget, current, calls = setup(true)
    eq(W.applyButtonStyle(widget, { background = { R = 0.2, G = 0.4, B = 0.6, A = 1 }, color = color }), false,
        "a failed foreground style setter must be reported")
    local styleCalls, stored = calls()
    eq(styleCalls, 1, "SetStyle still runs fail-soft")
    T.truthy(stored == current)
    eq(current.NormalForeground.SpecifiedColor.R, 1)
    eq(current.NormalForeground.SpecifiedColor.G, 0.8)
    eq(current.NormalForeground.SpecifiedColor.B, 0.2)
    eq(current.NormalForeground.SpecifiedColor.A, 0.7)
    eq(current.HoveredForeground.SpecifiedColor.A, 0.7)
    eq(current.Normal.TintColor.SpecifiedColor.R, 0.2)
    eq(current.Normal.TintColor.SpecifiedColor.G, 0.4)
    eq(current.Normal.TintColor.SpecifiedColor.B, 0.6)
    eq(current.Normal.DrawAs, 1); eq(current.Normal.ResourceObject, nil)
    for _, name in ipairs({ "Hovered", "Pressed" }) do
        local applied = current[name].TintColor.SpecifiedColor
        eq(current[name].DrawAs, 1); eq(current[name].ResourceObject, nil)
        eq(applied.A, 1)
        T.truthy(applied.R ~= 1 or applied.G ~= 1 or applied.B ~= 1,
            name .. " background must still be applied after the foreground failure")
    end

    -- applyAttachedButtonStyle propagates the false result and warns once with the
    -- existing stable nav_style_fill key; it does not hide the failure.
    local inst = { warnings = {} }
    function inst:warn(key, fmt, ...) self.warnings[#self.warnings + 1] = { key = key, fmt = fmt, args = { ... } } end
    local btn = { NavButton = widget }
    eq(W.applyAttachedButtonStyle(inst, btn, { color = color }), false)
    eq(#inst.warnings, 1)
    eq(inst.warnings[1].key, "nav_style_fill")
    eq(calls(), 2, "the attached pass still calls SetStyle fail-soft")

    -- Complete foreground fields still succeed with no warning.
    local okWidget, okCurrent, okCalls = setup(false)
    eq(W.applyButtonStyle(okWidget, { color = color }), true)
    eq(okCalls(), 1)
    eq(okCurrent.NormalForeground.SpecifiedColor.G, 0.8)
    eq(okCurrent.HoveredForeground.SpecifiedColor.B, 0.2)
    eq(okCurrent.PressedForeground.SpecifiedColor.A, 0.7)
    local okInst = { warnings = {} }
    function okInst:warn(key) self.warnings[#self.warnings + 1] = { key = key } end
    eq(W.applyAttachedButtonStyle(okInst, { NavButton = okWidget }, { color = color }), true)
    eq(#okInst.warnings, 0)
end)

test("ui widgets: derived hover/pressed colours are readable and preserve requested alpha", function()
    local function deepcopy(v)
        if type(v) ~= "table" then return v end
        local o = {}
        for k, x in pairs(v) do o[k] = deepcopy(x) end
        return o
    end
    local function apply(background, color)
        local stored = {
            Normal = {}, Hovered = {}, Pressed = {},
            NormalForeground = {}, HoveredForeground = {}, PressedForeground = {},
            NormalPadding = { Left = 8, Top = 0, Right = 8, Bottom = 0 },
            PressedPadding = { Left = 8, Top = 2, Right = 8, Bottom = 0 },
        }
        local widget = {
            IsValid = function() return true end,
            SetStyle = function(_, st) stored = deepcopy(st) end,
        }
        setmetatable(widget, { __index = function(_, k) if k == "WidgetStyle" then return deepcopy(stored) end end })
        local style = { background = background }
        if color ~= nil then style.color = color end
        eq(W.applyButtonStyle(widget, style), true)
        return stored
    end
    local function srgbToLinear(c)
        if c <= 0.04045 then return c / 12.92 end
        return ((c + 0.055) / 1.055) ^ 2.4
    end
    local function lum(c) return 0.2126 * c.R + 0.7152 * c.G + 0.0722 * c.B end
    local function contrast(a, b)
        local la, lb = lum(a), lum(b)
        local hi, lo = math.max(la, lb), math.min(la, lb)
        return (hi + 0.05) / (lo + 0.05)
    end
    local function rgb(t) return t.TintColor.SpecifiedColor end
    local function diff(a, b)
        return math.abs(a.R - b.R) + math.abs(a.G - b.G) + math.abs(a.B - b.B)
    end
    local dark = { R = srgbToLinear(0x1e / 255), G = srgbToLinear(0x1e / 255), B = srgbToLinear(0x1e / 255), A = 1 }
    local whiteText = { R = 1, G = 1, B = 1, A = 1 }
    local s = apply(dark, whiteText)
    eq(rgb(s.Normal).R, dark.R); eq(rgb(s.Normal).G, dark.G); eq(rgb(s.Normal).B, dark.B)
    T.truthy(diff(rgb(s.Hovered), rgb(s.Normal)) > 0.05)
    T.truthy(diff(rgb(s.Pressed), rgb(s.Normal)) > 0.05)
    T.truthy(diff(rgb(s.Hovered), rgb(s.Pressed)) > 0.05)
    T.truthy(rgb(s.Hovered).R > dark.R and rgb(s.Pressed).R > rgb(s.Hovered).R)
    T.truthy(contrast(rgb(s.Hovered), whiteText) >= 3.0)
    T.truthy(contrast(rgb(s.Pressed), whiteText) >= 3.0)
    eq(s.NormalForeground.SpecifiedColor.R, 1); eq(s.PressedForeground.SpecifiedColor.B, 1)
    eq(rgb(s.Hovered).A, 1); eq(rgb(s.Pressed).A, 1)

    -- Light background with dark text darkens for hover/press and keeps the text readable.
    local white = { R = 1, G = 1, B = 1, A = 1 }
    local blackText = { R = 0, G = 0, B = 0, A = 1 }
    local l = apply(white, blackText)
    eq(rgb(l.Normal).R, 1)
    T.truthy(rgb(l.Hovered).R < 1 and rgb(l.Pressed).R < rgb(l.Hovered).R)
    T.truthy(contrast(rgb(l.Hovered), blackText) >= 3.0)
    T.truthy(contrast(rgb(l.Pressed), blackText) >= 3.0)

    -- Explicit alpha zero remains zero in all states and alpha is never treated as missing.
    local transparent = { R = 0.2, G = 0.4, B = 0.6, A = 0 }
    local z = apply(transparent, whiteText)
    eq(rgb(z.Normal).A, 0); eq(rgb(z.Hovered).A, 0); eq(rgb(z.Pressed).A, 0)
    eq(rgb(z.Normal).R, 0.2); eq(rgb(z.Normal).G, 0.4); eq(rgb(z.Normal).B, 0.6)
    T.truthy(diff(rgb(z.Hovered), rgb(z.Normal)) > 0.05)
    T.truthy(diff(rgb(z.Pressed), rgb(z.Normal)) > 0.05)
end)

test("ui widgets: stock 1.3.2 label default and native padding are preserved", function()
    local savedFName = rawget(_G, "FName")
    rawset(_G, "FName", function(s) return s end)
    local function makeSlot()
        local s = { padding = { Left = 4, Top = 2, Right = 4, Bottom = 2 }, valign = 0, halign = 0, calls = 0,
            IsValid = function() return true end }
        function s:SetPadding(m) self.padding = m; self.calls = self.calls + 1 end
        function s:SetVerticalAlignment(v) self.valign = v; self.calls = self.calls + 1 end
        function s:SetHorizontalAlignment(v) self.halign = v; self.calls = self.calls + 1 end
        return s
    end
    local function makeLabel(text, size)
        local l = { text = text, IsValid = function() return true end, justification = 9,
            Font = { Size = size or 28, TypefaceFontName = "Default", FontObject = "Font_Main" } }
        function l:SetFont(f) self._fontSet = true; self.Font = { Size = f.Size, TypefaceFontName = f.TypefaceFontName, FontObject = f.FontObject } end
        function l:SetJustification(v) self.justification = v end
        function l:GetClass() return { GetName = function() return "TextBlock" end } end
        function l:GetText() return { ToString = function() return self.text end } end
        return l
    end
    local function makeInner(slot)
        local b = { IsValid = function() return true end, children = {} }
        function b:GetClass() return { GetName = function() return "UINavButtonBase" end } end
        function b:GetContentSlot() return slot end
        function b:GetChildrenCount() return #self.children end
        function b:GetChildAt(i) return self.children[i + 1] end
        return b
    end
    local slot = makeSlot()
    local label = makeLabel("Pause", 28)
    local inner = makeInner(slot)
    local outer = { IsValid = function() return true end, NavText = label, NavButton = inner }
    -- The stock 1.3.2 default is 20 pt in the 48-unit row; do not force the 28 pt template font.
    local ok, why = W.styleNavButton(outer, nil, nil)
    eq(ok, true); eq(why, nil)
    eq(label.Font.Size, 20); eq(label.Font.TypefaceFontName, "Default")
    eq(label.justification, 1)
    -- Native content-slot padding is not overwritten to zero; alignment is set to centre.
    eq(slot.calls, 2)
    eq(slot.padding.Left, 4); eq(slot.padding.Right, 4)
    eq(slot.padding.Top, 2); eq(slot.padding.Bottom, 2)
    eq(slot.valign, 2); eq(slot.halign, 2)
    -- Explicit sizes (slider steppers/callers) still override.
    local ok2 = W.styleNavButton(outer, 18, nil)
    eq(ok2, true); eq(label.Font.Size, 18); eq(label._fontSet, true)
    rawset(_G, "FName", savedFName)
end)

test("ui widgets: nav label/button preference, fallback, fail-soft and warning keys", function()
    local savedFName = rawget(_G, "FName")
    rawset(_G, "FName", function(s) return s end)
    local function makeSlot()
        local s = { padding = { Left = 9, Top = 9, Right = 9, Bottom = 9 }, valign = 0, halign = 0, calls = 0,
            IsValid = function() return true end }
        function s:SetPadding(m) self.padding = m; self.calls = self.calls + 1 end
        function s:SetVerticalAlignment(v) self.valign = v; self.calls = self.calls + 1 end
        function s:SetHorizontalAlignment(v) self.halign = v; self.calls = self.calls + 1 end
        return s
    end
    local function makeLabel(text, withSetter)
        local l = { text = text, IsValid = function() return true end, justification = 9, shadow = "untouched",
            Font = { Size = 20 } }
        function l:SetFont(f) self._fontSet = true end
        function l:GetClass() return { GetName = function() return "TextBlock" end } end
        function l:GetText() return { ToString = function() return self.text end } end
        if withSetter then function l:SetJustification(v) self.justification = v end end
        return l
    end
    local function makeInner(slot, child)
        local b = { IsValid = function() return true end, children = child and { child } or {} }
        function b:GetClass() return { GetName = function() return "UINavButtonBase" end } end
        function b:GetContentSlot() return slot end
        function b:GetChildrenCount() return #self.children end
        function b:GetChildAt(i) return self.children[i + 1] end
        return b
    end
    -- Outer NavText is preferred over a decoy TextBlock in the button tree.
    local slot = makeSlot()
    local navText = makeLabel("Preferred", true)
    local decoy = makeLabel("Decoy", true)
    local inner = makeInner(slot, decoy)
    local treeRoot = { IsValid = function() return true end, children = { inner } }
    function treeRoot:GetClass() return { GetName = function() return "CanvasPanel" end } end
    function treeRoot:GetChildrenCount() return #self.children end
    function treeRoot:GetChildAt(i) return self.children[i + 1] end
    local outer = { IsValid = function() return true end, NavText = navText, NavButton = inner,
        WidgetTree = { RootWidget = treeRoot } }
    local ok, why = W.styleNavButton(outer, 20, nil)
    eq(ok, true); eq(why, nil)
    eq(slot.calls, 2); eq(slot.padding.Left, 9); eq(slot.padding.Top, 9)
    eq(slot.valign, 2); eq(slot.halign, 2)
    eq(navText.justification, 1); eq(decoy.justification, 9)
    eq(navText.Font.Size, 20); eq(decoy.Font.Size, 20)

    -- Native NavButton missing: verified tree fallback finds the inner UINavButtonBase.
    local fallbackText = makeLabel("Fallback", true)
    local fallbackInner = makeInner(makeSlot(), fallbackText)
    local root2 = { IsValid = function() return true end, children = { fallbackInner } }
    function root2:GetClass() return { GetName = function() return "CanvasPanel" end } end
    function root2:GetChildrenCount() return #self.children end
    function root2:GetChildAt(i) return self.children[i + 1] end
    local outer2 = { IsValid = function() return true end, WidgetTree = { IsValid = function() return true end, RootWidget = root2 } }
    local ok2, why2 = W.styleNavButton(outer2, 20, nil)
    T.truthy(ok2, tostring(why2)); eq(fallbackText.justification, 1)

    -- Missing label/button/slot or a missing slot setter is not confirmed.
    local okNoLabel, whyNoLabel = W.styleNavButton({ IsValid = function() return true end, NavButton = makeInner(makeSlot(), nil) }, 20, nil)
    eq(okNoLabel, false); T.truthy(type(whyNoLabel) == "string")
    local okNoButton, whyNoButton = W.styleNavButton({ IsValid = function() return true end, NavText = makeLabel("x", true) }, 20, nil)
    eq(okNoButton, false); T.truthy(type(whyNoButton) == "string")
    local badSlot = { IsValid = function() return true end }
    local okBadSlot, whyBadSlot = W.styleNavButton({ IsValid = function() return true end, NavText = makeLabel("x", true),
        NavButton = makeInner(badSlot, nil) }, 20, nil)
    eq(okBadSlot, false); T.truthy(type(whyBadSlot) == "string")
    local okBadLabel, whyBadLabel = W.styleNavButton({ IsValid = function() return true end,
        NavText = makeLabel("x", false), NavButton = makeInner(makeSlot(), nil) }, 20, nil)
    eq(okBadLabel, false); T.truthy(type(whyBadLabel) == "string")

    -- applyAttachedButtonStyle warns once for missing/failing inner button and does not touch raw Button Style.
    local warned = {}
    local fakeInst = { warn = function(_, key, fmt, ...) warned[key] = true end }
    local rawWrites = 0
    local bare = setmetatable({ IsValid = function() return true end }, {
        __newindex = function(_, k) if k == "Button Style" then rawWrites = rawWrites + 1 end end,
    })
    local bgStyle = { background = { R = 0.2, G = 0.2, B = 0.2, A = 1 } }
    eq(W.applyAttachedButtonStyle(fakeInst, bare, bgStyle), false)
    eq(warned.nav_style_fill, true); eq(rawWrites, 0)
    -- Present fallback inner button applies after attach with no warning.
    local slot2 = makeSlot()
    local inner2 = makeInner(slot2, makeLabel("Tree", true))
    local applied = 0
    function inner2:SetStyle(st) applied = applied + 1; self.style = st end
    inner2.WidgetStyle = { Normal = {}, Hovered = {}, Pressed = {},
        NormalPadding = { Left = 8, Top = 0, Right = 8, Bottom = 0 },
        PressedPadding = { Left = 8, Top = 2, Right = 8, Bottom = 0 } }
    local root3 = { IsValid = function() return true end, children = { inner2 } }
    function root3:GetClass() return { GetName = function() return "CanvasPanel" end } end
    function root3:GetChildrenCount() return #self.children end
    function root3:GetChildAt(i) return self.children[i + 1] end
    local attached = { IsValid = function() return true end,
        WidgetTree = { IsValid = function() return true end, RootWidget = root3 } }
    warned = {}
    eq(W.applyAttachedButtonStyle(fakeInst, attached, bgStyle), true)
    eq(applied, 1); eq(warned.nav_style_fill, nil)
    rawset(_G, "FName", savedFName)
end)

test("ui widgets: makeNavButton warns nav/nav_style/nav_style_text and stays usable", function()
    local globals = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf", "FName", "FText",
        "__PNDM_UI_WIDGET_CLICKHOOK" }
    local saved = {}
    for _, name in ipairs(globals) do saved[name] = rawget(_G, name) end
    local okTest, errTest = pcall(function()
        rawset(_G, "__PNDM_UI_WIDGET_CLICKHOOK", true)
        _G.FName = function(s) return s end
        _G.FText = function(s) return { ToString = function() return s end } end
        _G.FindAllOf = function() return {} end
        _G.FindFirstOf = function() return nil end
        local function newWidget(cls)
            local w = { _cls = cls, IsValid = function() return true end, _children = {}, Font = { Size = 20 } }
            function w:SetFont() end
            function w:GetClass() return { GetName = function() return self._cls end } end
            function w:GetName() return self._cls end
            function w:GetFullName() return "Mock." .. self._cls end
            function w:PreConstruct() end
            function w:SetText(t) self._text = t end
            function w:GetChildrenCount() return #self._children end
            function w:GetChildAt(i) return self._children[i + 1] end
            return w
        end
        local library = { IsValid = function() return true end }
        local navClass = { IsValid = function() return true end }
        local makeButton
        function library:Create()
            if not makeButton then error("button create failed") end
            return makeButton()
        end
        _G.StaticFindObject = function(path)
            if path:find("WidgetBlueprintLibrary", 1, true) then return library end
            if path:find("UINavButton_Text", 1, true) then return navClass end
            return nil
        end
        _G.StaticConstructObject = function(cls) return newWidget("Widget") end

        local function fakeInst()
            return { mod = { enabled = true }, warned = {}, buttons = {},
                warn = function(self, key) self.warned[key] = true end }
        end
        -- Missing navigation asset: warns nav and returns nil.
        makeButton = nil
        _G.StaticFindObject = function() return nil end
        local inst1 = fakeInst()
        eq(W.makeNavButton(inst1, {}, "NoAsset", 100, 48, nil, 20, nil), nil)
        eq(inst1.warned.nav, true)

        -- Usable button with no label/slot: warns nav_style + nav_style_text, still returns widget.
        _G.StaticFindObject = function(path)
            if path:find("WidgetBlueprintLibrary", 1, true) then return library end
            if path:find("UINavButton_Text", 1, true) then return navClass end
            return nil
        end
        makeButton = function() return newWidget("WB_UINavButton_Text_C") end
        local inst2 = fakeInst()
        local empty = W.makeNavButton(inst2, {}, "Empty", 100, 48, nil, 20,
            { color = { R = 1, G = 0, B = 0, A = 1 }, background = nil })
        T.truthy(empty)
        eq(inst2.warned.nav_style, true)
        eq(inst2.warned.nav_style_text, true)
        eq(empty.bUseTextColor, nil) -- text colour was not applied because no label exists

        -- Complete native tree: no style warnings and text colour is applied.
        local label = newWidget("TextBlock")
        label.SetJustification = function(self, v) self._just = v end
        label.SetColorAndOpacity = function(self, c) self._color = c end
        local slot = newWidget("UINavButtonSlot")
        slot.SetPadding = function(self, m) self._pad = m end
        slot.SetVerticalAlignment = function(self, v) self._va = v end
        slot.SetHorizontalAlignment = function(self, v) self._ha = v end
        local inner = newWidget("UINavButtonBase")
        inner.WidgetStyle = { Normal = {}, Hovered = {}, Pressed = {},
            NormalForeground = {}, HoveredForeground = {}, PressedForeground = {},
            NormalPadding = { Left = 8, Top = 0, Right = 8, Bottom = 0 },
            PressedPadding = { Left = 8, Top = 2, Right = 8, Bottom = 0 } }
        inner.SetStyle = function(self, st) self._styleSet = (self._styleSet or 0) + 1 end
        inner.GetContentSlot = function() return slot end
        inner.NavText = nil
        local outer = newWidget("WB_UINavButton_Text_C")
        outer.NavText = label; outer.NavButton = inner; outer.SetText = function(self, t) self._text = t; end
        outer.SwitchTextColorToDefault = function() end
        -- makeNavButton pcall sets FText(tostring(...)) then btn:SetText; keep field simple.
        makeButton = function() return outer end
        local inst3 = fakeInst()
        local style = { color = { R = 1, G = 0.8, B = 0.2, A = 1 },
            background = { R = 0.2, G = 0.1, B = 0.1, A = 1 } }
        local btn = W.makeNavButton(inst3, {}, "Ready", 100, 48, nil, 20, style)
        T.truthy(btn)
        eq(inst3.warned.nav, nil); eq(inst3.warned.nav_style, nil); eq(inst3.warned.nav_style_text, nil)
        eq(btn.bUseTextColor, true)
        eq(btn.TextDefaultColor.R, 1); eq(btn.TextDefaultColor.G, 0.8)
        eq(label._just, 1)
        eq(label._color.SpecifiedColor.B, 0.2)
        eq(slot._pad, nil, "native content slot padding must not be overwritten to zero")
        eq(slot._va, 2); eq(slot._ha, 2)
        -- Background is applied after attachment (makeNavButton itself does not SetStyle pre-attach).
        eq(inner._styleSet, nil)
        eq(W.applyAttachedButtonStyle(inst3, btn, style), true)
        eq(inner._styleSet, 1)
    end)
    for _, name in ipairs(globals) do rawset(_G, name, saved[name]) end
    assert(okTest, errTest)
end)

-- H30 triage: tint-only mode must fall back to style.tint for Hovered when hoverTint is
-- absent; hoverTint alone overrides only Hovered and leaves Normal/Pressed on the native
-- texture. This is the regression test for the withdrawn "tint-only hover skipped" claim.
test("ui widgets: tint-only hover falls back to tint and hoverTint alone overrides only hover", function()
    local function deepcopy(v)
        if type(v) ~= "table" then return v end
        local o = {}
        for k, x in pairs(v) do o[k] = deepcopy(x) end
        return o
    end
    local sentinel = { texture = true }
    local function makeTemplate()
        local function brush(r, g, b, a)
            return { ResourceObject = sentinel, DrawAs = 3,
                TintColor = { SpecifiedColor = { R = r, G = g, B = b, A = a }, ColorUseRule = 0 } }
        end
        return {
            Normal = brush(1, 1, 1, 1),
            Hovered = brush(1, 1, 1, 1),
            Pressed = brush(1, 1, 1, 1),
            NormalForeground = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 },
            HoveredForeground = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 },
            PressedForeground = { SpecifiedColor = { R = 1, G = 1, B = 1, A = 1 }, ColorUseRule = 0 },
            NormalPadding = { Left = 8, Top = 0, Right = 8, Bottom = 0 },
            PressedPadding = { Left = 8, Top = 2, Right = 8, Bottom = 0 },
        }
    end
    local function apply(style)
        local stored = deepcopy(makeTemplate())
        local widget = setmetatable({
            IsValid = function() return true end,
            SetStyle = function(_, st) stored = deepcopy(st) end,
        }, {
            __index = function(_, k)
                if k == "WidgetStyle" then return deepcopy(stored) end
            end,
        })
        eq(W.applyButtonStyle(widget, style), true)
        return stored
    end
    local function rgb(state) return state.TintColor.SpecifiedColor end
    local function checkNativeTexture(brush, r, g, b, a)
        T.truthy(brush.ResourceObject and brush.ResourceObject.texture == true, "tint must keep the native texture")
        eq(brush.DrawAs, 3, "tint must keep the native DrawAs")
        eq(brush.TintColor.ColorUseRule, 0)
        eq(rgb(brush).R, r); eq(rgb(brush).G, g); eq(rgb(brush).B, b); eq(rgb(brush).A, a)
    end

    -- tint alone: Normal, Hovered and Pressed all get the requested tint, with no hoverTint.
    local tint = { R = 0.2, G = 0.4, B = 0.6, A = 0.8 }
    local tintOnly = apply({ tint = tint })
    T.truthy(tintOnly.Hovered.TintColor.SpecifiedColor.R == tint.R,
        "Hovered must fall back to style.tint when hoverTint is absent")
    for _, name in ipairs({ "Normal", "Hovered", "Pressed" }) do
        checkNativeTexture(tintOnly[name], tint.R, tint.G, tint.B, tint.A)
    end
    -- tint alone through panel/row option resolution reaches the same three states.
    local opts = W.normalizeOptions({ buttonTint = "#336699" })
    local resolved = W.resolveButtonStyle(opts, W.normalizeButtonOptions({}))
    eq(resolved.background, nil)
    eq(resolved.tint.R, srgbByte(0x33))
    eq(resolved.hoverTint, nil)
    local fromOptions = apply(resolved)
    for _, name in ipairs({ "Normal", "Hovered", "Pressed" }) do
        eq(rgb(fromOptions[name]).R, srgbByte(0x33)); eq(rgb(fromOptions[name]).G, srgbByte(0x66))
        eq(rgb(fromOptions[name]).B, srgbByte(0x99))
        T.truthy(fromOptions[name].ResourceObject and fromOptions[name].ResourceObject.texture == true)
        eq(fromOptions[name].DrawAs, 3)
    end

    -- hoverTint alone: only Hovered changes; Normal/Pressed keep their native texture colour.
    local hover = { R = 0.9, G = 0.1, B = 0.3, A = 0.5 }
    local hoverOnly = apply({ hoverTint = hover })
    checkNativeTexture(hoverOnly.Hovered, hover.R, hover.G, hover.B, hover.A)
    checkNativeTexture(hoverOnly.Normal, 1, 1, 1, 1)
    checkNativeTexture(hoverOnly.Pressed, 1, 1, 1, 1)
    -- hoverTint alone through panel defaults resolves without tint/background.
    local hoverOpts = W.normalizeOptions({ buttonHoverTint = "#ffcb73" })
    local hoverResolved = W.resolveButtonStyle(hoverOpts, W.normalizeButtonOptions({}))
    eq(hoverResolved.background, nil); eq(hoverResolved.tint, nil)
    eq(hoverResolved.hoverTint.R, srgbByte(0xff)); eq(hoverResolved.hoverTint.G, srgbByte(0xcb))
    eq(hoverResolved.hoverTint.B, srgbByte(0x73))
    local hoverFromOptions = apply(hoverResolved)
    eq(rgb(hoverFromOptions.Hovered).R, srgbByte(0xff)); eq(rgb(hoverFromOptions.Hovered).G, srgbByte(0xcb))
    eq(rgb(hoverFromOptions.Hovered).B, srgbByte(0x73))
    eq(hoverFromOptions.Normal.TintColor.SpecifiedColor.R, 1)
    eq(hoverFromOptions.Normal.TintColor.SpecifiedColor.G, 1)
    eq(hoverFromOptions.Normal.TintColor.SpecifiedColor.B, 1)
    eq(hoverFromOptions.Pressed.TintColor.SpecifiedColor.R, 1)
    eq(hoverFromOptions.Pressed.TintColor.SpecifiedColor.A, 1)
end)

test("ui widgets: banner pool reuses WidgetTree across calls and destroys on closeAll", function()
    local globals = { "StaticFindObject", "StaticConstructObject", "FindFirstOf", "FindAllOf", "ExecuteWithDelay" }
    local saved = {}
    for _, name in ipairs(globals) do saved[name] = _G[name] end

    local treeConstructs = 0
    local removedFromViewport = 0
    local pcFindCalls = 0
    local function widget()
        local w = {
            vis = 0,
            IsValid = function() return true end,
            IsInViewport = function() return true end,
            SetVisibility = function(self, v) self.vis = v end,
            RemoveFromViewport = function() removedFromViewport = removedFromViewport + 1 end,
            RemoveFromParent = function() end,
        }
        return setmetatable(w, { __index = function()
            return function() return setmetatable({}, { __index = function() return function() end end }) end
        end })
    end
    local pc = {
        IsValid = function() return true end,
        GetFullName = function() return "BP_PlayerController_MainGame_C /Game/LV_Sandbox_MainGame.PC" end,
    }
    local world = {
        IsValid = function() return true end,
        GetFullName = function() return "World /Game/LV_Sandbox_MainGame.LV_Sandbox_MainGame" end,
    }
    local library = { IsValid = function() return true end, Create = widget }
    _G.StaticFindObject = function(path)
        if path:find("WidgetBlueprintLibrary", 1, true) then return library end
        return widget()
    end
    _G.StaticConstructObject = function(cls, outer, name)
        if tostring(name or ""):find("PNDM_UIBanner_Tree_", 1, true) then
            treeConstructs = treeConstructs + 1
        end
        return widget()
    end
    _G.FindFirstOf = function(class)
        if class == "PlayerController" then pcFindCalls = pcFindCalls + 1; return pc end
        if class == "World" then return world end
    end
    _G.FindAllOf = function() return {} end
    _G.ExecuteWithDelay = function() end

    local ok, err = pcall(function()
        local rec = { id = "BannerPoolTest", name = "BannerPoolTest", enabled = true, dir = T.tmpdir(), cleanups = {} }
        local U = W.forMod(rec, {}, { id = rec.id, name = rec.name })

        local b1 = U.banner({ title = "One", text = "First", seconds = 2 })
        eq(treeConstructs, 1)
        b1:close()
        eq(b1:isOpen(), false)
        eq(removedFromViewport, 0, "closing banner should hide and return to pool instead of destroying")

        local b2 = U.banner({ title = "Two", text = "Second", seconds = 2 })
        eq(treeConstructs, 1, "second banner must reuse pooled WidgetTree")
        eq(pcFindCalls, 1, "PlayerController must be cached on instance")
        b2:close()

        U.closeAll()
        eq(removedFromViewport, 1, "closeAll must destroy pooled banner host")
    end)
    for _, name in ipairs(globals) do _G[name] = saved[name] end
    if not ok then error(err, 0) end
end)
