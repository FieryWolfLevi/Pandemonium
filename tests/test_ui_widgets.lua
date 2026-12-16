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
        local fakeMod = {
            id = rec.id, name = rec.name,
            config = {
                get = function(k) return stored[k] end,
                set = function(k, v) stored[k] = v; return true end,
            },
            game = {
                player = {
                    getCoins = function() return 50 end,
                    addCoins = function() return true end,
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

        local c = U.confirm({ title = "Sure?", text = "Proceed?" })
        truthy(c:isOpen()); c:close(); falsy(c:isOpen())

        local okSpend, spHandle = U.spendPrompt({ cost = 20 })
        truthy(okSpend); truthy(spHandle:isOpen()); spHandle:close(); falsy(spHandle:isOpen())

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

test("ui widgets: slider steppers and drag update in place; teardown removes delegated handlers", function()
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
            function w:SetIsChecked(v) self._checked = v end
            function w:SetMinValue(v) self._minValue = v end
            function w:SetMaxValue(v) self._maxValue = v end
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
            w.OnValueChanged = {
                Remove = function(_, handle)
                    local entry = (w._bindings or {})[handle]
                    if not entry or entry.removed then return false end
                    entry.removed = true
                    w._removedHandles = w._removedHandles or {}
                    w._removedHandles[#w._removedHandles + 1] = handle
                    return true
                end,
            }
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
            eq(property, "OnValueChanged")
            nextBind = nextBind + 1
            obj._bindings = obj._bindings or {}
            obj._bindings[nextBind] = { cb = cb, removed = false }
            obj._bindingsList = obj._bindingsList or {}
            obj._bindingsList[#obj._bindingsList + 1] = nextBind
            return nextBind
        end

        local rec = { id = "UiInPlace", enabled = true, cleanups = {} }
        local U = Wd.forMod(rec, {}, nil)
        local changesA, changesB = {}, {}
        local p = U.panel({ title = "QA Panel", x = 40, y = 40, width = 460, height = 360 })
        p:text("QA Text")
        p:button("QA Choice: A", function() end)
        p:checkbox("QA Toggle", false, function() end)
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
        -- drag through the bound OnValueChanged callback snaps to step and keeps identity
        local entry = slider._bindings[slider._bindingsList[1]]
        entry.cb({ get = function() return 8.4 end })
        eq(sliderRow.value, 8); eq(slider._value, 8); eq(valueText._text, "8")
        eq(changesA[#changesA], 8)
        eq(#changesA, 4, "internal SetValue does not re-enter the drag callback")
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

        -- boundary values clamp and keep the label/slider synchronised
        entry.cb({ get = function() return -5 end })
        eq(sliderRow.value, 0); eq(valueText._text, "0"); eq(slider._value, 0)

        -- an independent button row still performs a full redraw and replaces slider widgets/delegates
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
        eq(content._clearCount, beforeRedraw + 1, "button clicks still redraw the panel")
        T.truthy(oldSlider._bindings[oldHandle].removed, "old slider delegate removed on redraw")
        T.truthy(p._rowRefs[sliderRow.id].slider ~= oldSlider, "redraw builds fresh slider widget")
        eq(p._rowRefs[sliderRow.id].slider._value, sliderRow.value)

        -- explicit destroy tears down the new delegate and button registration
        local newSlider = p._rowRefs[sliderRow.id].slider
        local newHandle = newSlider._bindingsList[1]
        local newMinusKey = p._rowRefs[sliderRow.id].minus:GetFullName()
        eq(type(map[newMinusKey]), "function")
        p:destroy()
        T.truthy(newSlider._bindings[newHandle].removed)
        eq(map[newMinusKey], nil)
        eq(p._host, nil); eq(p._root, nil)
        eq(#p._sliderBinds, 0)

        -- automatic mod-disable cleanup destroys a reopened panel and its delegate
        local p2 = U.panel({ title = "Cleanup Panel" })
        p2:slider("Cleanup", 0, 5, 2, function() end, 1)
        local cleanupSlider = p2._rowRefs[p2._state.rows[1].id].slider
        local cleanupHandle = cleanupSlider._bindingsList[1]
        rec.enabled = false
        T.truthy(require("core.ownership").drain(rec.cleanups))
        T.truthy(p2:isDestroyed())
        T.truthy(cleanupSlider._bindings[cleanupHandle].removed)
    end)
    package.loaded["api.ui_widgets"] = previousWidgets
    for _, name in ipairs(globals) do _G[name] = saved[name] end
    assert(okTest, errTest)
end)
