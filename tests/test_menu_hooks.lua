-- H07: Pause Menu / Growth Screen injection helpers, callback dispatch and A5 cleanup.
local W = require("api.ui_widgets")
local ownership = require("core.ownership")
local test, eq, truthy, falsy = T.test, T.eq, T.truthy, T.falsy

local function makeHost()
    local globals = { "RegisterHook", "NotifyOnNewObject", "ExecuteWithDelay", "ExecuteInGameThread",
        "FindAllOf", "FindFirstOf", "StaticFindObject", "StaticConstructObject", "FName", "FText" }
    local saved = {}
    for _, n in ipairs(globals) do saved[n] = rawget(_G, n) end
    local oldClick, oldMap, oldWatch = rawget(_G, "__PNDM_UI_WIDGET_CLICKHOOK"),
        rawget(_G, "__PNDM_UI_WIDGET_BUTTONS"), rawget(_G, "__PNDM_UI_MENU_WATCH")
    rawset(_G, "__PNDM_UI_WIDGET_CLICKHOOK", nil)
    rawset(_G, "__PNDM_UI_WIDGET_BUTTONS", nil)
    package.loaded["api.ui_widgets"] = nil
    W = require("api.ui_widgets")
    W._resetMenuInjection()
    local H = { widgets = {}, hooks = {}, notify = {}, delayed = {}, failRemoval = false, counter = 0 }
    local function newWidget(cname, outer, fname)
        H.counter = H.counter + 1
        local id = H.counter
        local w = { __class = cname, __id = id, __name = fname or (cname .. "_" .. id),
            children = {}, parent = nil, valid = true, text = "" }
        function w:IsValid() return self.valid end
        function w:GetName() return self.__name end
        function w:GetFullName() return self.__name .. "@" .. self.__id end
        function w:GetAddress() return self.__id end
        function w:GetClass()
            return { IsValid = function() return true end,
                GetFName = function() return { ToString = function() return w.__class end } end,
                GetName = function() return w.__class end,
                GetPathName = function() return "/Game/Test." .. w.__class end }
        end
        function w:GetParent() return self.parent end
        function w:GetChildrenCount() return #self.children end
        function w:GetChildAt(i) return self.children[i + 1] end
        function w:RemoveFromParent()
            if H.failRemoval and self.__class == "Border" then error("removal refused") end
            if self.parent then
                local list = self.parent.children
                for i = #list, 1, -1 do if list[i] == self then table.remove(list, i) end end
                self.parent = nil
            end
        end
        function w:SetText(value)
            if type(value) == "table" and type(value.ToString) == "function" then self.text = value:ToString()
            else self.text = tostring(value or "") end
        end
        function w:SetContent(child)
            self.content = child
            if child then child.parent = self end
        end
        function w:AddChildToVerticalBox(child)
            if H.failAdd then return nil end
            if child then child.parent = self; self.children[#self.children + 1] = child end
            return newWidget("Slot", self)
        end
        w.AddChildToHorizontalBox = w.AddChildToVerticalBox
        w.AddChildToCanvas = w.AddChildToVerticalBox
        w.AddChild = w.AddChildToVerticalBox
        function w:IsInViewport() return self.__inViewport ~= false end
        H.widgets[#H.widgets + 1] = w
        return setmetatable(w, { __index = function(_, key)
            if type(key) == "string" and key:match("^[A-Z]") then
                return function() return nil end
            end
        end })
    end
    H.newWidget = newWidget
    _G.FName = function(s) return { ToString = function() return tostring(s) end } end
    _G.FText = function(s) return { text = s, ToString = function() return tostring(s) end } end
    _G.ExecuteWithDelay = function(ms, fn) H.delayed[#H.delayed + 1] = { ms = ms, fn = fn } end
    _G.ExecuteInGameThread = function(fn) fn() end
    _G.RegisterHook = function(path, cb) H.hooks[path] = cb; return 1, 2 end
    _G.NotifyOnNewObject = function(cls, cb) H.notify[cls] = cb; return 7 end
    _G.StaticConstructObject = function(cls, outer, fname)
        local name = type(cls) == "table" and type(cls.__name) == "string" and cls.__name or "Widget"
        local fnameText = type(fname) == "table" and type(fname.ToString) == "function" and fname:ToString() or fname
        return newWidget(name, outer, fnameText)
    end
    _G.StaticFindObject = function(path)
        if path:find(".__nav", 1, true) then return nil end
        if path:find("WidgetBlueprintLibrary", 1, true) then
            return { IsValid = function() return true end, Create = function(_, owner, cls)
                return newWidget(cls and cls.__name or "Widget", owner)
            end }
        end
        local name = path:match("%.([%w_]+)$") or path
        return { __name = name, IsValid = function() return true end }
    end
    H.findAllCalls = 0
    H.findAllClasses = {}
    _G.FindAllOf = function(className)
        H.findAllCalls = H.findAllCalls + 1
        H.findAllClasses[#H.findAllClasses + 1] = className
        local out = {}
        for _, w in ipairs(H.widgets) do
            if w:IsValid() and w.__class == className then out[#out + 1] = w end
        end
        return out
    end
    _G.FindFirstOf = function() return nil end
    function H.pumpMs(ms)
        local pending = H.delayed
        H.delayed = {}
        for i = 1, #pending do
            local d = pending[i]
            if d.ms == ms then d.fn() else H.delayed[#H.delayed + 1] = d end
        end
    end
    function H.pump()
        local pending = H.delayed
        H.delayed = {}
        for i = 1, #pending do
            local d = pending[i]
            if type(d) == "table" then d.fn() else d() end
        end
    end
    function H.click(button)
        truthy(button, "click target exists")
        local hook = assert(H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"], "click hook missing")
        hook({ get = function() return button end })
        H.pump()
    end
    function H.close()
        W._resetMenuInjection()
        for _, n in ipairs(globals) do rawset(_G, n, saved[n]) end
        rawset(_G, "__PNDM_UI_WIDGET_CLICKHOOK", oldClick)
        rawset(_G, "__PNDM_UI_WIDGET_BUTTONS", oldMap)
        rawset(_G, "__PNDM_UI_MENU_WATCH", oldWatch)
    end
    function H.newMenu(classClass, menuClass)
        local container = newWidget(menuClass or "VerticalBox", nil, "Container")
        local target = newWidget(classClass, nil, classClass .. "_0")
        container.parent = target
        target.children[#target.children + 1] = container
        if classClass == "WB_GameMenu_C" then
            target.SettingButton = newWidget("WB_UINavButton_Text_C", target, "SettingButton")
            target.SettingButton.parent = container
            container.children[#container.children + 1] = target.SettingButton
        else
            target.VerticalBox_StatusUpRoot = container
        end
        target.WidgetTree = { RootWidget = container, IsValid = function() return true end }
        return target, container
    end
    function H.buttonsByText(text, menu)
        local out = {}
        for _, w in ipairs(H.widgets) do
            if w.__class == "WB_UINavButton_Text_C" and w.text == text and w:IsValid() then
                local p = w
                local inside = menu == nil
                while p do if p == menu then inside = true end; p = p.parent end
                if inside then out[#out + 1] = w end
            end
        end
        return out
    end
    return H
end

test("menus: entry normalization validates buttons/sections and preserves inputs", function()
    local opts = { text = "Go", order = 4, onClick = function() end }
    local entry, err = W.normalizeMenuEntry("button", opts)
    truthy(entry, err)
    eq(entry.kind, "button"); eq(entry.text, "Go"); eq(entry.order, 4)
    eq(opts.text, "Go"); eq(opts.order, 4)
    local bad, why = W.normalizeMenuEntry("button", { text = "Missing", order = 1 })
    eq(bad, nil); truthy(why)
    bad, why = W.normalizeMenuEntry("button", { text = "", onClick = function() end })
    eq(bad, nil); truthy(why)
    bad = W.normalizeMenuEntry("wrap", { text = "x", onClick = function() end })
    eq(bad, nil)
    local sec = W.normalizeMenuEntry("section", { title = "S", order = 0 / 0,
        buttons = { { text = "A", onClick = function() end } } })
    truthy(sec); eq(sec.title, "S"); eq(sec.order, 0)
    bad, why = W.normalizeMenuEntry("section", {})
    eq(bad, nil); truthy(why)
    bad = W.normalizeMenuEntry("section", { title = "S", buttons = "nope" })
    eq(bad, nil)
    bad = W.normalizeMenuEntry("section", { title = "S", build = true })
    eq(bad, nil)
end)

test("menus: Pause and Growth controls inject, dispatch once and preserve other owners", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local pauseTarget, pauseContainer = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local growthTarget, growthContainer = H.newMenu("WB_GameOver_C", "VerticalBox")
        local beforePause = #pauseContainer.children
        local beforeGrowth = #growthContainer.children
        eq(beforePause, 1) -- SettingButton only before injection
        eq(beforeGrowth, 0)
        local mA = { id = "MenuA", enabled = true, cleanups = {} }
        local mB = { id = "MenuB", enabled = true, cleanups = {} }
        local UA = W.forMod(mA, {}, nil)
        local UB = W.forMod(mB, {}, nil)
        local calls = { a = 0, aSec = 0, b = 0, g = 0, bSec = 0 }
        local ha, handleA = UA.pause.addButton({ text = "Pause Action A", order = 2, onClick = function() calls.a = calls.a + 1 end })
        truthy(ha, tostring(handleA))
        local hs, handleAS = UA.pause.addSection({ title = "Pause Section A", order = 1,
            buttons = { { text = "Pause Sec Btn", onClick = function() calls.aSec = calls.aSec + 1 end } } })
        truthy(hs, tostring(handleAS))
        local hb, handleB = UB.pause.addButton({ text = "Pause Action B", order = 3, onClick = function() calls.b = calls.b + 1 end })
        truthy(hb, tostring(handleB))
        local hg, handleG = UA.growth.addButton({ text = "Growth Action A", order = 1, onClick = function() calls.g = calls.g + 1 end })
        truthy(hg, tostring(handleG))
        local hgs, handleGS = UB.growth.addSection({ title = "Growth Section B", order = 2,
            build = function(section)
                section:text("Growth Section Text")
                section:button("Growth Build Btn", function() calls.bSec = (calls.bSec or 0) + 1 end)
            end })
        truthy(hgs, tostring(handleGS))
        local function buttons(text, menu)
            local list = H.buttonsByText(text, menu)
            eq(#list, 1, "expected exactly one control labelled " .. text .. ", got " .. #list)
            return list[1]
        end
        local pauseA = buttons("Pause Action A", pauseTarget)
        local pauseAS = buttons("Pause Sec Btn", pauseTarget)
        local pauseB = buttons("Pause Action B", pauseTarget)
        local growthA = buttons("Growth Action A", growthTarget)
        local growthB = buttons("Growth Build Btn", growthTarget)
        eq(#H.buttonsByText("Pause Action A", pauseTarget), 1)
        eq(#pauseContainer.children, beforePause + 3)
        eq(#growthContainer.children, beforeGrowth + 2)
        H.click(pauseA); H.click(pauseAS); H.click(pauseB)
        H.click(growthA); H.click(growthB)
        eq(calls.a, 1); eq(calls.aSec, 1); eq(calls.b, 1); eq(calls.g, 1); eq(calls.bSec, 1)
        -- Repeated registration with the same mod/kind/label/order updates callback, no duplicate control
        local oldCalls = 0
        local again, sameHandle = UA.pause.addButton({ text = "Pause Action A", order = 2,
            onClick = function() oldCalls = oldCalls + 1 end })
        truthy(again); truthy(sameHandle); truthy(sameHandle == handleA)
        eq(#H.buttonsByText("Pause Action A", pauseTarget), 1)
        eq(#pauseContainer.children, beforePause + 3)
        H.click(pauseA)
        eq(oldCalls, 1)
        eq(calls.a, 1)
    end)
    H.close()
    if not ok then error(err, 0) end
end)


test("menus: reopening injects fresh controls, explicit removal and disable preserve other owners", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local target1, container1 = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local mA = { id = "ReopenA", enabled = true, cleanups = {} }
        local UA = W.forMod(mA, {}, nil)
        local count = 0
        local okAdd, handle = UA.pause.addButton({ text = "Reopen Btn", order = 1,
            onClick = function() count = count + 1 end })
        truthy(okAdd, tostring(handle))
        local function oneButton(target, text)
            local list = H.buttonsByText(text, target)
            eq(#list, 1, "expected one " .. text .. ", got " .. #list)
            return list[1]
        end
        local first = oneButton(target1, "Reopen Btn")
        H.click(first)
        eq(count, 1)
        -- Close/destroy the old menu widget, reopen with a new instance via the UserWidget notification.
        target1.valid = false
        local target2, container2 = H.newMenu("WB_GameMenu_C", "VerticalBox")
        truthy(H.notify["/Script/UMG.UserWidget"], "menu watcher must subscribe to UserWidget creation")
        H.notify["/Script/UMG.UserWidget"](target2)
        local second = oneButton(target2, "Reopen Btn")
        truthy(second ~= first, "reopened menu must build a fresh control")
        H.click(second)
        eq(count, 2, "one callback per click after reopening")
        -- A repeated notification for the same live widget must not duplicate controls.
        H.notify["/Script/UMG.UserWidget"](target2)
        eq(#H.buttonsByText("Reopen Btn", target2), 1)
        -- Stale button from the closed menu must not call back.
        H.click(first)
        eq(count, 2)
        -- Explicit removal.
        truthy(handle:off())
        falsy(handle:isActive())
        eq(#H.buttonsByText("Reopen Btn", target2), 0)
        H.click(second)
        eq(count, 2)
        falsy(handle:off())

        -- Automatic disable vs another owner on the same Growth widget.
        local growth, growthContainer = H.newMenu("WB_GameOver_C", "VerticalBox")
        local mB = { id = "KeepB", enabled = true, cleanups = {} }
        local mC = { id = "DropC", enabled = true, cleanups = {} }
        local UB, UC = W.forMod(mB, {}, nil), W.forMod(mC, {}, nil)
        local bCalls, cCalls = 0, 0
        truthy(UB.growth.addButton({ text = "Keep Growth", onClick = function() bCalls = bCalls + 1 end }))
        truthy(UC.growth.addButton({ text = "Drop Growth", onClick = function() cCalls = cCalls + 1 end }))
        local keepBtn = oneButton(growth, "Keep Growth")
        local dropBtn = oneButton(growth, "Drop Growth")
        local keepId = keepBtn:GetFullName()
        mC.enabled = false
        local drained, derr = ownership.drain(mC.cleanups)
        truthy(drained, tostring(derr))
        eq(#H.buttonsByText("Drop Growth", growth), 0)
        local keptAfter = oneButton(growth, "Keep Growth")
        eq(keptAfter:GetFullName(), keepId, "other owner control identity must be preserved")
        H.click(dropBtn); eq(cCalls, 0, "removed callback must not fire")
        H.click(keptAfter); eq(bCalls, 1, "other owner callback must still fire")
        -- Re-register after teardown works (reload path).
        mC.enabled = true
        truthy(UC.growth.addButton({ text = "Drop Growth", onClick = function() cCalls = cCalls + 10 end }))
        H.click(oneButton(growth, "Drop Growth"))
        eq(cCalls, 10)
    end)
    H.close()
    if not ok then error(err, 0) end
end)

test("menus: missed notification scan, rejected inputs and cleanup failure reporting", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local target, container = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local before = #container.children
        local m = { id = "ScanMod", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        local bad, why = U.pause.addSection({ title = "Bad", buttons = { { text = "No callback" } } })
        falsy(bad); truthy(why)
        bad, why = U.pause.addButton({ text = "", onClick = function() end })
        falsy(bad); truthy(why)
        eq(#container.children, before, "rejected entries must not inject controls")
        local calls = 0
        truthy(U.pause.addButton({ text = "Scanned Btn", onClick = function() calls = calls + 1 end }))
        local list = H.buttonsByText("Scanned Btn", target)
        eq(#list, 1)
        H.click(list[1]); eq(calls, 1)
        -- Automatic cleanup failure is reported and keeps the registration retryable.
        local handle = U.pause and nil
        H.failRemoval = true
        local drained, derr = ownership.drain(m.cleanups)
        falsy(drained)
        truthy(tostring(derr):find("menu registration", 1, true))
        H.failRemoval = false
    end)
    H.close()
    if not ok then error(err, 0) end
end)


test("menus: controls attach only to a live viewport and re-inject after a tree rebuild", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local target, container = H.newMenu("WB_GameMenu_C", "VerticalBox")
        target.__inViewport = false
        local m = { id = "LiveMenu", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        local calls = 0
        truthy(U.pause.addButton({ text = "Live Btn", order = 1,
            onClick = function() calls = calls + 1 end }))
        eq(#H.buttonsByText("Live Btn", target), 0,
            "a screen object that is not in the viewport yet must not receive controls")
        target.__inViewport = true
        H.pump()
        local first = H.buttonsByText("Live Btn", target)
        eq(#first, 1, "the visible screen gets the control on the next refresh")
        -- Construct rebuilding the container detaches the old control without invalidating it.
        for _, child in ipairs(container.children) do child.parent = nil end
        container.children = {}
        H.pump()
        local rebuilt = H.buttonsByText("Live Btn", target)
        eq(#rebuilt, 1, "a stale control must be replaced on the rebuilt tree")
        truthy(rebuilt[1] ~= first[1], "rebuilt control is a fresh instance")
        H.click(rebuilt[1])
        eq(calls, 1, "exactly one callback per click after the rebuild")
    end)
    H.close()
    if not ok then error(err, 0) end
end)

test("menus: getWidget returns the live Pause and Growth screen", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local pauseTarget = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local growthTarget = H.newMenu("WB_GameOver_C", "VerticalBox")
        local m = { id = "LiveWidgets", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        H.pump()
        truthy(U.pause.getWidget() == pauseTarget, "Pause getWidget returns the live Pause screen")
        truthy(U.growth.getWidget() == growthTarget, "Growth getWidget returns the live Growth screen")
        eq(U.pause.getWidget():GetName(), pauseTarget:GetName())
        eq(U.growth.getWidget():GetName(), growthTarget:GetName())
    end)
    H.close()
    if not ok then error(err, 0) end
end)

test("menus: a fresh wrapper for the same live menu object does not duplicate controls", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local target, container = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local m = { id = "WrapperMenu", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        local calls = 0
        truthy(U.pause.addButton({ text = "Wrapper Btn", order = 1,
            onClick = function() calls = calls + 1 end }))
        eq(#H.buttonsByText("Wrapper Btn", target), 1)
        -- FindAllOf may return a new Lua table for the same UObject on a later scan.
        local proxy = setmetatable({}, { __index = function(_, key)
            local value = target[key]
            if type(value) == "function" then
                return function(_, ...) return value(target, ...) end
            end
            return value
        end })
        local original = _G.FindAllOf
        _G.FindAllOf = function(className)
            if className == "WB_GameMenu_C" then return { proxy } end
            return original(className)
        end
        H.pump()
        H.pump()
        _G.FindAllOf = original
        eq(#H.buttonsByText("Wrapper Btn", target), 1, "same object identity must not be injected twice")
        H.click(H.buttonsByText("Wrapper Btn", target)[1])
        eq(calls, 1)
    end)
    H.close()
    if not ok then error(err, 0) end
end)


test("menus: repeated container rebuilds keep one fresh Pause and Growth control and stale clicks inert", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local pauseTarget = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local growthTarget = H.newMenu("WB_GameOver_C", "VerticalBox")
        local m = { id = "RebuildMulti", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        local calls = { pause = 0, growth = 0 }
        truthy(U.pause.addButton({ text = "Pause Cycle", order = 1, onClick = function() calls.pause = calls.pause + 1 end }))
        truthy(U.growth.addButton({ text = "Growth Cycle", order = 1, onClick = function() calls.growth = calls.growth + 1 end }))
        local function one(target, text)
            local list = H.buttonsByText(text, target)
            eq(#list, 1, "expected exactly one " .. text .. ", got " .. #list)
            return list[1]
        end
        local oldPause, oldGrowth = one(pauseTarget, "Pause Cycle"), one(growthTarget, "Growth Cycle")
        H.click(oldPause); H.click(oldGrowth)
        eq(calls.pause, 1); eq(calls.growth, 1)
        local function replaceContainer(target, name)
            local old = target.WidgetTree.RootWidget
            local new = H.newWidget("VerticalBox", target, name)
            new.parent = target
            target.children[#target.children + 1] = new
            target.WidgetTree = { RootWidget = new, IsValid = function() return true end }
            if target.__class == "WB_GameMenu_C" then target.ButtonBox = new
            else target.VerticalBox_StatusUpRoot = new end
            truthy(old:IsValid(), "old container remains valid")
            truthy(old:GetParent() == target, "old container keeps its valid parent")
            return new
        end
        for cycle = 1, 5 do
            local pauseContainer = replaceContainer(pauseTarget, "PauseContainer" .. cycle)
            local growthContainer = replaceContainer(growthTarget, "GrowthContainer" .. cycle)
            H.pump(); H.pump(); H.pump()
            local pauseNow = one(pauseTarget, "Pause Cycle")
            local growthNow = one(growthTarget, "Growth Cycle")
            truthy(pauseNow ~= oldPause, "Pause control must be rebuilt in cycle " .. cycle)
            truthy(growthNow ~= oldGrowth, "Growth control must be rebuilt in cycle " .. cycle)
            eq(#pauseContainer.children, 1, "old spurious Pause controls must be removed")
            eq(#growthContainer.children, 1, "old spurious Growth controls must be removed")
            H.click(oldPause); H.click(oldGrowth)
            eq(calls.pause, cycle, "stale Pause control must not call back")
            eq(calls.growth, cycle, "stale Growth control must not call back")
            H.click(pauseNow); H.click(growthNow)
            eq(calls.pause, cycle + 1, "one Pause callback per click after rebuild")
            eq(calls.growth, cycle + 1, "one Growth callback per click after rebuild")
            oldPause, oldGrowth = pauseNow, growthNow
        end
    end)
    H.close()
    if not ok then error(err, 0) end
end)

test("menus: getWidget ignores hidden screens and prefers a hidden-before-active live screen for both menus", function()
    local hiddenOnly = makeHost()
    local ok, err = pcall(function()
        local hp = hiddenOnly.newMenu("WB_GameMenu_C", "VerticalBox"); hp.__inViewport = false
        local hg = hiddenOnly.newMenu("WB_GameOver_C", "VerticalBox"); hg.__inViewport = false
        local m = { id = "HiddenOnly", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        eq(U.pause.getWidget(), nil, "hidden-only Pause screen must not be returned")
        eq(U.growth.getWidget(), nil, "hidden-only Growth screen must not be returned")
    end)
    hiddenOnly.close()
    if not ok then error(err, 0) end
    local H = makeHost()
    ok, err = pcall(function()
        local hiddenPause = H.newMenu("WB_GameMenu_C", "VerticalBox"); hiddenPause.__inViewport = false
        local hiddenGrowth = H.newMenu("WB_GameOver_C", "VerticalBox"); hiddenGrowth.__inViewport = false
        local livePause = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local liveGrowth = H.newMenu("WB_GameOver_C", "VerticalBox")
        local m = { id = "VisibleLookup", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        truthy(U.pause.getWidget() == livePause, "hidden Pause screen before an active one must be skipped")
        truthy(U.growth.getWidget() == liveGrowth, "hidden Growth screen before an active one must be skipped")
    end)
    H.close()
    if not ok then error(err, 0) end
end)

test("menus: delayed injection retries respect a screen closed before the retry for both menus", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local pauseTarget = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local growthTarget = H.newMenu("WB_GameOver_C", "VerticalBox")
        local m = { id = "RetryViewport", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        local calls = { pause = 0, growth = 0 }
        H.failAdd = true
        truthy(U.pause.addButton({ text = "Pause Retry", order = 1, onClick = function() calls.pause = calls.pause + 1 end }))
        truthy(U.growth.addButton({ text = "Growth Retry", order = 1, onClick = function() calls.growth = calls.growth + 1 end }))
        eq(#H.buttonsByText("Pause Retry", pauseTarget), 0)
        eq(#H.buttonsByText("Growth Retry", growthTarget), 0)
        H.failAdd = false
        pauseTarget.__inViewport = false
        growthTarget.__inViewport = false
        H.pump(); H.pump(); H.pump()
        eq(#H.buttonsByText("Pause Retry", pauseTarget), 0, "retry must not attach after Pause closed")
        eq(#H.buttonsByText("Growth Retry", growthTarget), 0, "retry must not attach after Growth closed")
        pauseTarget.__inViewport = true
        growthTarget.__inViewport = true
        H.pump(); H.pump(); H.pump()
        local pList = H.buttonsByText("Pause Retry", pauseTarget)
        local gList = H.buttonsByText("Growth Retry", growthTarget)
        eq(#pList, 1, "one Pause control after the screen returns")
        eq(#gList, 1, "one Growth control after the screen returns")
        H.click(pList[1]); H.click(gList[1])
        eq(calls.pause, 1); eq(calls.growth, 1)
        H.pump(); H.pump()
        eq(#H.buttonsByText("Pause Retry", pauseTarget), 1)
        eq(#H.buttonsByText("Growth Retry", growthTarget), 1)
    end)
    H.close()
    if not ok then error(err, 0) end
end)


test("menus: failed explicit removal keeps retryable ownership and recovers across live class variants", function()
    local variants = {
        { "WB_GameMenu_C", "VerticalBox", "pause", "Pause Root" },
        { "BCS_GameMenuWidget", "CanvasPanel", "pause", "Pause Variant" },
        { "WB_GameOver_C", "VerticalBox", "growth", "Growth Root" },
        { "BCS_GrowthScreenWidget", "CanvasPanel", "growth", "Growth Variant" },
    }
    for _, v in ipairs(variants) do
        local H = makeHost()
        local ok, err = pcall(function()
            local target, container = H.newMenu(v[1], v[2])
            if v[3] == "growth" then
                target.VerticalBox_StatusUpRoot = nil -- exercise WidgetTree.RootWidget
            end
            local m = { id = "FailOff" .. v[1], enabled = true, cleanups = {} }
            local U = W.forMod(m, {}, nil)
            local calls = 0
            local added, handle = U[v[3]].addButton({ text = v[4], order = 1,
                onClick = function() calls = calls + 1 end })
            truthy(added, tostring(handle))
            local function one()
                local list = H.buttonsByText(v[4], target)
                eq(#list, 1, v[1] .. ": expected one control, got " .. #list)
                return list[1]
            end
            local first = one()
            H.click(first); eq(calls, 1)
            H.failRemoval = true
            local offOk, offErr = handle:off()
            falsy(offOk, v[1] .. ": failed removal must return false")
            truthy(offErr, v[1] .. ": failed removal must report an error")
            truthy(handle:isActive(), v[1] .. ": failed removal must keep the registration active")
            H.pump(); H.pump(); H.pump()
            local held = one()
            truthy(held == first, v[1] .. ": failure must retain the original control")
            H.click(first); eq(calls, 1, v[1] .. ": unregister during failed removal keeps stale click inert")
            H.failRemoval = false
            H.pump(); H.pump(); H.pump()
            eq(#H.buttonsByText(v[4], target), 0, v[1] .. ": retry must remove the control")
            falsy(handle:isActive(), v[1] .. ": successful retry deactivates the registration")
            H.click(first); eq(calls, 1, v[1] .. ": removed control callback stays inert")
            truthy(first.parent.parent.parent ~= container, v[1] .. ": control root must be detached after recovery")
        end)
        H.failRemoval = false
        H.close()
        if not ok then error(err, 0) end
    end
end)

test("menus: failed removal during container rebuild prevents duplicates and recovers with a fresh control", function()
    local variants = {
        { "WB_GameMenu_C", "VerticalBox", "pause", "Pause Rebuild Fail" },
        { "BCS_GameMenuWidget", "CanvasPanel", "pause", "Pause Variant Rebuild" },
        { "WB_GameOver_C", "VerticalBox", "growth", "Growth Rebuild Fail" },
        { "BCS_GrowthScreenWidget", "CanvasPanel", "growth", "Growth Variant Rebuild" },
    }
    for _, v in ipairs(variants) do
        local H = makeHost()
        local ok, err = pcall(function()
            local target, oldContainer = H.newMenu(v[1], v[2])
            local m = { id = "RebuildFail" .. v[1], enabled = true, cleanups = {} }
            local U = W.forMod(m, {}, nil)
            local calls = 0
            local added, handle = U[v[3]].addButton({ text = v[4], order = 1,
                onClick = function() calls = calls + 1 end })
            truthy(added, tostring(handle))
            local function one()
                local list = H.buttonsByText(v[4], target)
                eq(#list, 1, v[1] .. ": expected exactly one control, got " .. #list)
                return list[1]
            end
            local oldBtn = one()
            H.click(oldBtn); eq(calls, 1)
            local newContainer = H.newWidget(v[2], target, "ReplacementContainer")
            newContainer.parent = target
            target.children[#target.children + 1] = newContainer
            target.WidgetTree = { RootWidget = newContainer, IsValid = function() return true end }
            if v[3] == "pause" and v[1] == "WB_GameMenu_C" then target.ButtonBox = newContainer end
            if v[3] == "growth" then
                if v[1] == "WB_GameOver_C" then target.VerticalBox_StatusUpRoot = newContainer
                else target.VerticalBox_StatusUpRoot = nil end
            end
            H.failRemoval = true
            H.pump(); H.pump(); H.pump()
            local held = one()
            truthy(held == oldBtn, v[1] .. ": failed cleanup must retain the old control")
            eq(#newContainer.children, 0, v[1] .. ": no duplicate may be injected before cleanup recovers")
            H.click(oldBtn); eq(calls, 1, v[1] .. ": old control must stay inert while cleanup retries")
            H.failRemoval = false
            H.pump(); H.pump(); H.pump()
            local fresh = one()
            truthy(fresh ~= oldBtn, v[1] .. ": recovery must inject a fresh control")
            eq(#newContainer.children, 1, v[1] .. ": new container must hold exactly one control")
            truthy(oldBtn.parent ~= oldContainer, v[1] .. ": old control must be removed from old container")
            H.click(oldBtn); eq(calls, 1, v[1] .. ": stale old click stays inert")
            H.click(fresh); eq(calls, 2, v[1] .. ": fresh control calls once")
        end)
        H.failRemoval = false
        H.close()
        if not ok then error(err, 0) end
    end
end)

test("menus: failed section replacement retains ownership and recovers with one fresh section", function()
    local variants = {
        { "WB_GameMenu_C", "VerticalBox", "pause", "Pause Section Replace" },
        { "BCS_GameMenuWidget", "CanvasPanel", "pause", "Pause Variant Section" },
        { "WB_GameOver_C", "VerticalBox", "growth", "Growth Section Replace" },
        { "BCS_GrowthScreenWidget", "CanvasPanel", "growth", "Growth Variant Section" },
    }
    for _, v in ipairs(variants) do
        local H = makeHost()
        local ok, err = pcall(function()
            local target = H.newMenu(v[1], v[2])
            local m = { id = "SectionFail" .. v[1], enabled = true, cleanups = {} }
            local U = W.forMod(m, {}, nil)
            local oldCalls, newCalls = 0, 0
            local firstOk, firstHandle = U[v[3]].addSection({ title = v[4], order = 1,
                buttons = { { text = "Old Section Btn", onClick = function() oldCalls = oldCalls + 1 end } } })
            truthy(firstOk, tostring(firstHandle))
            local oldBtn = assert(H.buttonsByText("Old Section Btn", target)[1])
            eq(#H.buttonsByText("Old Section Btn", target), 1)
            H.click(oldBtn); eq(oldCalls, 1)
            H.failRemoval = true
            local replaced, sameHandle = U[v[3]].addSection({ title = v[4], order = 1,
                buttons = { { text = "New Section Btn", onClick = function() newCalls = newCalls + 1 end } } })
            truthy(replaced, tostring(sameHandle))
            H.pump(); H.pump(); H.pump()
            eq(#H.buttonsByText("Old Section Btn", target) + #H.buttonsByText("New Section Btn", target), 1,
                v[1] .. ": failed section replacement must not duplicate controls")
            H.click(oldBtn); eq(oldCalls, 1, v[1] .. ": stale section callback stays inert")
            H.failRemoval = false
            H.pump(); H.pump(); H.pump()
            eq(#H.buttonsByText("Old Section Btn", target), 0, v[1] .. ": old section must be removed")
            local newList = H.buttonsByText("New Section Btn", target)
            eq(#newList, 1, v[1] .. ": new section must have exactly one control")
            H.click(oldBtn); eq(oldCalls, 1)
            H.click(newList[1]); eq(newCalls, 1, v[1] .. ": new section callback calls once")
            truthy(firstHandle:isActive(), v[1] .. ": replacement keeps the same section registration")
        end)
        H.failRemoval = false
        H.close()
        if not ok then error(err, 0) end
    end
end)

test("menus: failed disable cleanup retains registration and recovers without duplicates", function()
    for _, mode in ipairs({ "disable" }) do
        for _, cls in ipairs({ "WB_GameMenu_C", "WB_GameOver_C" }) do
            local H = makeHost()
            local ok, err = pcall(function()
                local menu = cls == "WB_GameMenu_C" and "pause" or "growth"
                local target, container = H.newMenu(cls, "VerticalBox")
                local m = { id = "Recover" .. mode .. cls, enabled = true, cleanups = {} }
                local U = W.forMod(m, {}, nil)
                local calls = 0
                local added, handle = U[menu].addButton({ text = "Recover Btn", order = 1,
                    onClick = function() calls = calls + 1 end })
                truthy(added, tostring(handle))
                local btn = assert(H.buttonsByText("Recover Btn", target)[1])
                H.click(btn); eq(calls, 1)
                H.failRemoval = true
                local removed, remErr
                if mode == "disable" then
                    m.enabled = false
                    removed, remErr = ownership.drain(m.cleanups)
                else
                    removed, remErr = W._resetMenuInjection()
                end
                falsy(removed, mode .. ": failed cleanup must report failure")
                truthy(remErr, mode .. ": failed cleanup must include an error")
                truthy(handle:isActive(), mode .. ": failed cleanup must keep registration active")
                H.pump(); H.pump(); H.pump()
                eq(#H.buttonsByText("Recover Btn", target), 1, mode .. ": no duplicate while cleanup fails")
                H.click(btn); eq(calls, 1, mode .. ": stale callback stays inert during failed cleanup")
                H.failRemoval = false
                H.pump(); H.pump(); H.pump()
                eq(#H.buttonsByText("Recover Btn", target), 0, mode .. ": retry must remove the control")
                falsy(handle:isActive(), mode .. ": successful retry deactivates the registration")
                H.click(btn); eq(calls, 1, mode .. ": removed callback stays inert")
                m.enabled = true
                truthy(U[menu].addButton({ text = "Recover Btn", order = 1,
                    onClick = function() calls = calls + 10 end }))
                H.pump(); H.pump()
                local freshList = H.buttonsByText("Recover Btn", target)
                eq(#freshList, 1, mode .. ": re-registration must create one control")
                H.click(freshList[1]); eq(calls, 11)
            end)
            H.failRemoval = false
            H.close()
            if not ok then error(err, 0) end
        end
    end
end)


test("menus: re-register during pending removal gets independent ownership and survives old cleanup", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local target, container = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local m = { id = "PendingReregister", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        local oldCalls, newCalls = 0, 0
        local added, oldHandle = U.pause.addButton({ text = "Pending Label", order = 1,
            onClick = function() oldCalls = oldCalls + 1 end })
        truthy(added, tostring(oldHandle))
        local oldBtn = assert(H.buttonsByText("Pending Label", target)[1])
        H.click(oldBtn); eq(oldCalls, 1)
        H.failRemoval = true
        local offOk, offErr = oldHandle:off()
        falsy(offOk, "failed cleanup must return false")
        truthy(offErr)
        truthy(oldHandle:isActive())
        -- Same mod/kind/label/order is re-registered while the old record is pending removal.
        local again, newHandle = U.pause.addButton({ text = "Pending Label", order = 1,
            onClick = function() newCalls = newCalls + 1 end })
        truthy(again, tostring(newHandle))
        truthy(newHandle ~= oldHandle, "re-register must create independent ownership")
        local controls = H.buttonsByText("Pending Label", target)
        local newBtn
        for _, b in ipairs(controls) do if b ~= oldBtn then newBtn = b end end
        truthy(newBtn, "independent fresh control must exist while old cleanup is pending")
        H.click(oldBtn); eq(oldCalls, 1, "old control callback stays inert")
        H.click(newBtn); eq(newCalls, 1, "fresh control callback works before recovery")
        H.failRemoval = false
        H.pump(); H.pump(); H.pump()
        local after = H.buttonsByText("Pending Label", target)
        eq(#after, 1, "old cleanup must leave exactly one fresh control")
        truthy(after[1] == newBtn, "fresh control must survive old cleanup")
        falsy(oldHandle:isActive(), "old registration completes")
        truthy(newHandle:isActive(), "new registration stays active")
        H.click(oldBtn); eq(oldCalls, 1, "old callback stays inert after cleanup")
        H.click(after[1]); eq(newCalls, 2, "fresh callback still works after recovery")
        truthy(oldBtn.parent.parent.parent ~= container, "old injected root must be detached")
        eq(#container.children, 2, "SettingButton plus exactly one fresh injected root")
    end)
    H.failRemoval = false
    H.close()
    if not ok then error(err, 0) end
end)

test("menus: actual Registry.reload cleans and refreshes menu controls without private reset", function()
    local H = makeHost()
    local Registry = require("core.registry")
    local json = require("core.json")
    local ok, err = pcall(function()
        local root = T.tmpdir()
        local mods, pak, cfg = root .. "Mods/", root .. "Paks/", root .. "config/"
        os.execute("mkdir -p '" .. mods .. "' '" .. pak .. "' '" .. cfg .. "'")
        local function writeMod(code)
            T.write(mods .. "MenuReloadMod/mod.json", json.encode({
                format = 1, id = "MenuReloadMod", name = "MenuReloadMod",
                version = "1.0.0", api = "^1.0", lua = "main.lua" }))
            T.write(mods .. "MenuReloadMod/main.lua", code)
        end
        local target, container = H.newMenu("WB_GameMenu_C", "VerticalBox")
        _G.__H07_RELOAD_MENU = { calls = 0 }
        writeMod([[
            Mod.ui.pause.addButton({ text = "Registry Reload Btn", order = 1,
                onClick = function() __H07_RELOAD_MENU.calls = __H07_RELOAD_MENU.calls + 1 end })
        ]])
        local reg = Registry.new({
            modsRoot = mods, pakDir = pak, steamManifest = false,
            paths = { mods = mods, pak = pak, config = cfg, state = cfg .. "state.json",
                savebackup = root .. "savebackup/", dump = root .. "dump/" },
        })
        reg.boot()
        local first = H.buttonsByText("Registry Reload Btn", target)
        eq(#first, 1, "Registry boot installs one control")
        H.click(first[1]); eq(_G.__H07_RELOAD_MENU.calls, 1)
        -- Actual Registry.reload path (same cleanup/scan/loadAll path as Ctrl+R).
        local res = reg.reload()
        eq(res.ok, true, tostring(res.reason))
        eq(res.status, "reloaded")
        H.pump(); H.pump()
        local refreshed = H.buttonsByText("Registry Reload Btn", target)
        eq(#refreshed, 1, "Registry.reload leaves one fresh control")
        truthy(refreshed[1] ~= first[1], "Registry.reload rebuilds the menu control")
        H.click(first[1]); eq(_G.__H07_RELOAD_MENU.calls, 1, "stale control is inert after reload")
        H.click(refreshed[1]); eq(_G.__H07_RELOAD_MENU.calls, 2, "fresh control calls once after reload")
        -- Failed Registry.reload cleanup retains ownership and retries on refresh.
        H.failRemoval = true
        local failed = reg.reload()
        eq(failed.ok, false)
        eq(failed.restartRequired, true)
        H.pump(); H.pump()
        local held = H.buttonsByText("Registry Reload Btn", target)
        eq(#held, 1, "failed reload cleanup must not duplicate controls")
        truthy(held[1] == refreshed[1], "failed reload retains the existing control")
        H.click(refreshed[1]); eq(_G.__H07_RELOAD_MENU.calls, 2, "old control is inert after failed reload")
        H.failRemoval = false
        H.pump(); H.pump(); H.pump()
        eq(#H.buttonsByText("Registry Reload Btn", target), 0,
            "refresh completes deferred pending-removal cleanup after reload failure")
    end)
    H.failRemoval = false
    _G.__H07_RELOAD_MENU = nil
    H.close()
    if not ok then error(err, 0) end
end)


test("menus: nested UserWidget full-name parent path does not classify a child as the menu screen", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local target, container = H.newMenu("WB_GameOver_C", "VerticalBox")
        local nestedContainer = H.newWidget("VerticalBox", target, "NestedContainer")
        local child = H.newWidget("WB_UINavButton_Text_C", target, "NestedChild")
        child.parent = target
        child.__inViewport = true
        child.GetFullName = function()
            return "/Engine/Transient.GameInstance.WB_GameOver_C_0.WidgetTree_1.NestedChild_99"
        end
        child.VerticalBox_67 = nestedContainer
        child.WidgetTree = { RootWidget = nestedContainer, IsValid = function() return true end }
        target.children[#target.children + 1] = child
        local m = { id = "NestedFullName", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        truthy(U.growth.addButton({ text = "Nested Guard Btn", order = 1, onClick = function() end }))
        H.notify["/Script/UMG.UserWidget"](child)
        H.pump()
        eq(#H.buttonsByText("Nested Guard Btn", target), 1,
            "only the real WB_GameOver_C screen receives the injected control")
        eq(#H.buttonsByText("Nested Guard Btn", child), 0,
            "a nested child with parent WB_GameOver_C path must not be classified/injected as the screen")
        H.notify["/Script/UMG.UserWidget"](target)
        H.pump()
        eq(#H.buttonsByText("Nested Guard Btn", target), 1, "refresh does not duplicate the screen control")
    end)
    H.close()
    if not ok then error(err, 0) end
end)

test("menus: UserWidget watcher classifies before viewport checks on unrelated widgets", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local target, container = H.newMenu("WB_GameMenu_C", "VerticalBox")
        target.__inViewport = false
        local m = { id = "WatcherWork", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        truthy(U.pause.addButton({ text = "Watcher Menu Btn", order = 1, onClick = function() end }))
        local viewportCalls = 0
        local unrelated = H.newWidget("UserWidget", nil, "Unrelated")
        unrelated.IsInViewport = function() viewportCalls = viewportCalls + 1; return true end
        H.notify["/Script/UMG.UserWidget"](unrelated)
        eq(viewportCalls, 0, "unrelated UserWidget must not get per-widget viewport reflection")
        eq(#H.buttonsByText("Watcher Menu Btn", target), 0)
        target.__inViewport = true
        H.notify["/Script/UMG.UserWidget"](target)
        eq(#H.buttonsByText("Watcher Menu Btn", target), 1,
            "targeted menu class detection still opens menus via notifications")
    end)
    H.close()
    if not ok then error(err, 0) end
end)


local function clickNow(H, button)
    local hook = assert(H.hooks["/Script/UINavigation.UINavComponent:OnButtonClicked"], "click hook missing")
    hook({ get = function() return button end })
    H.pumpMs(150)
end

local TARGET_MENU_CLASSES = {
    ["WB_GameMenu_C"] = true, ["BCS_GameMenuWidget"] = true,
    ["WB_GameOver_C"] = true, ["BCS_GrowthScreenWidget"] = true,
}

test("menus: periodic refresh only rechecks known screens between bounded targeted discovery scans", function()
    local H = makeHost()
    local ok, err = pcall(function()
        local target, container = H.newMenu("WB_GameMenu_C", "VerticalBox")
        local m = { id = "KnownTarget", enabled = true, cleanups = {} }
        local U = W.forMod(m, {}, nil)
        local calls = 0
        truthy(U.pause.addButton({ text = "Known Btn", order = 1,
            onClick = function() calls = calls + 1 end }))
        local first = assert(H.buttonsByText("Known Btn", target)[1])
        clickNow(H, first); eq(calls, 1)
        H.findAllCalls = 0
        H.pump(); H.pump(); H.pump()
        eq(H.findAllCalls, 0, "periodic refresh must not rescan menu classes on every tick")
        eq(#H.buttonsByText("Known Btn", target), 1)
        H.pump() -- bounded targeted discovery every fourth 500 ms refresh tick
        truthy(H.findAllCalls > 0, "bounded targeted discovery runs eventually")
        for _, cls in ipairs(H.findAllClasses) do
            truthy(TARGET_MENU_CLASSES[cls], "discovery may only scan target menu classes, got " .. tostring(cls))
        end
        eq(#H.buttonsByText("Known Btn", target), 1, "discovery must not duplicate a live control")
        -- The remembered target still notices a rebuilt container between discovery scans.
        local newContainer = H.newWidget("VerticalBox", target, "KnownReplacement")
        newContainer.parent = target
        target.children[#target.children + 1] = newContainer
        target.WidgetTree = { RootWidget = newContainer, IsValid = function() return true end }
        target.ButtonBox = newContainer
        H.findAllCalls = 0
        H.pump()
        eq(H.findAllCalls, 0, "container rebuild refresh stays targeted between discovery scans")
        local fresh = assert(H.buttonsByText("Known Btn", target)[1])
        truthy(fresh ~= first, "targeted refresh rebuilds the control after container replacement")
        H.click(fresh); eq(calls, 2)
    end)
    H.close()
    if not ok then error(err, 0) end
end)

test("menus: bounded targeted discovery finds late-created screens with missed or unavailable notifications", function()
    for _, unavailable in ipairs({ false, true }) do
        local H = makeHost()
        local ok, err = pcall(function()
            if unavailable then _G.NotifyOnNewObject = nil end
            local m = { id = "LateScreen" .. tostring(unavailable), enabled = true, cleanups = {} }
            local U = W.forMod(m, {}, nil)
            local calls = 0
            truthy(U.pause.addButton({ text = "Late Btn", order = 1,
                onClick = function() calls = calls + 1 end }))
            -- No menu screen existed during the initial scan. Create one afterwards
            -- without firing the UserWidget notification.
            local target = H.newMenu("WB_GameMenu_C", "VerticalBox")
            eq(#H.buttonsByText("Late Btn", target), 0)
            H.findAllCalls = 0
            H.findAllClasses = {}
            H.pump(); H.pump(); H.pump()
            eq(H.findAllCalls, 0, "late discovery stays bounded rather than scanning every tick")
            eq(#H.buttonsByText("Late Btn", target), 0)
            H.pump()
            truthy(H.findAllCalls > 0, "the bounded targeted scan discovers the late screen")
            for _, cls in ipairs(H.findAllClasses) do
                truthy(TARGET_MENU_CLASSES[cls], "late discovery may only scan target menu classes, got " .. tostring(cls))
            end
            local late = assert(H.buttonsByText("Late Btn", target)[1])
            clickNow(H, late); eq(calls, 1)
            -- Once remembered, it is refreshed on every tick without another broad scan.
            H.findAllCalls = 0
            H.pump(); H.pump(); H.pump()
            eq(H.findAllCalls, 0)
            eq(#H.buttonsByText("Late Btn", target), 1)
        end)
        H.close()
        if not ok then error(err, 0) end
    end
end)
