-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.ui_focus: Mod.ui.focus (CommonUI/UINavigation focus stack) and Mod.ui.buttonGuide
-- (BCS_ButtonGuideLibrary / BCS_ButtonGuideGlyph) for gamepad and Steam Deck UI.
local ownership = require("core.ownership")
local inputOwnership = require("core.input_ownership")

local M = {}

local PATHS = {
    buttonGuide = "/Script/Bacchus.Default__BCS_ButtonGuideLibrary",
    widgetBlueprintLibrary = "/Script/UMG.Default__WidgetBlueprintLibrary",
}

local S = {
    leases = {},
}

local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function fullName(o)
    if not valid(o) then return nil end
    local ok, n = pcall(function() return o:GetFullName() end)
    if ok and type(n) == "string" and n ~= "" then return n end
    return nil
end

local function address(o)
    if not valid(o) then return nil end
    local ok, a = pcall(function() return o:GetAddress() end)
    if ok and type(a) == "number" then return a end
    return nil
end

local function sameObject(a, b)
    if a == nil or b == nil then return false end
    local aa, ba = address(a), address(b)
    if aa ~= nil and ba ~= nil then return aa == ba end
    local af, bf = fullName(a), fullName(b)
    return af ~= nil and bf ~= nil and af == bf
end

local function isDefault(o)
    local okN, n = pcall(function() return o:GetName() end)
    if okN and type(n) == "string" and n:match("^Default__") then return true end
    local f = fullName(o)
    return f ~= nil and f:find("Default__", 1, true) ~= nil
end

local function findAll(className)
    local fao = rawget(_G, "FindAllOf")
    if type(fao) ~= "function" then return {} end
    local ok, list = pcall(fao, className)
    if ok and type(list) == "table" then return list end
    return {}
end

local function findLive(className)
    for _, o in ipairs(findAll(className)) do
        if valid(o) and not isDefault(o) then return o end
    end
    local ffo = rawget(_G, "FindFirstOf")
    if type(ffo) == "function" then
        local ok, o = pcall(ffo, className)
        if ok and valid(o) and not isDefault(o) then return o end
    end
    return nil
end

local function findObject(path)
    local sf = rawget(_G, "StaticFindObject")
    if type(sf) ~= "function" then return nil end
    local ok, o = pcall(sf, path)
    if ok and valid(o) then return o end
    return nil
end

local function navComponent() return findLive("UINavPCComponent") end

local function playerController()
    local pc = findLive("PlayerController")
    if valid(pc) then return pc end
    local nav = navComponent()
    if valid(nav) then
        local ok, found = pcall(function() return nav:GetPC() end)
        if ok and valid(found) then return found end
        local okP, prop = pcall(function() return nav.PC end)
        if okP and valid(prop) then return prop end
    end
    return nil
end

local function worldContext()
    local pc = playerController()
    if valid(pc) then return pc end
    for _, cls in ipairs({ "World", "GameInstance" }) do
        local o = findLive(cls)
        if valid(o) then return o end
    end
    return nil
end

local function buttonGuideLibrary()
    local lib = findObject(PATHS.buttonGuide)
    if valid(lib) then return lib end
    lib = findLive("BCS_ButtonGuideLibrary")
    if valid(lib) then return lib end
    return nil
end

local function resolveEnum(enumName, value, label)
    if type(value) == "number" then
        if value ~= value or value == math.huge or value == -math.huge or value ~= math.floor(value) then
            return nil, label .. " must be an integer enum value"
        end
        return math.floor(value)
    end
    if type(value) ~= "string" or value == "" then
        return nil, label .. " must be an enum name or integer"
    end
    local get = rawget(_G, "GetEnum")
    if type(get) ~= "function" then return nil, "GetEnum is unavailable" end
    local ok, entries = pcall(get, enumName)
    if not ok then return nil, "GetEnum(" .. enumName .. "): " .. tostring(entries) end
    if type(entries) ~= "table" then
        return nil, tostring(entries or ("unknown enum '" .. enumName .. "'"))
    end
    if type(entries[value]) == "number" then return entries[value] end
    local lower = value:lower()
    for k, v in pairs(entries) do
        if type(k) == "string" and type(v) == "number" and k:lower() == lower then return v end
    end
    return nil, "unknown " .. enumName .. " entry '" .. value .. "'"
end

local function enumEntryName(enumName, value)
    local get = rawget(_G, "GetEnum")
    if type(get) ~= "function" then return nil end
    local ok, entries = pcall(get, enumName)
    if not ok or type(entries) ~= "table" then return nil end
    local entry = entries[value]
    if type(entry) == "string" then return entry end
    return nil
end

local function textString(value, label)
    if type(value) == "string" then return value end
    if value == nil then return nil, label .. " returned nil" end
    local ok, s = pcall(function() return value:ToString() end)
    if ok and type(s) == "string" then return s end
    return nil, label .. " returned " .. type(value)
end

local function currentFocus()
    -- A widget that explicitly owns keyboard focus (for example a custom panel host outside UINav)
    -- wins over the UINav current component. Title-screen UINav buttons report HasKeyboardFocus()
    -- false, so the UINav component below remains the normal source there.
    for _, w in ipairs(findAll("UserWidget")) do
        if valid(w) then
            local ok, has = pcall(function() return w:HasKeyboardFocus() end)
            if ok and has == true then return w end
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
        for _, w in ipairs(findAll("UINavWidget")) do
            if valid(w) then
                local okA, isActive = pcall(function() return nav:IsWidgetActive(w) end)
                if okA and isActive == true then
                    local okC, comp = pcall(function() return w.CurrentComponent end)
                    if okC and valid(comp) then return comp end
                    return w
                end
            end
        end
    end
    for _, w in ipairs(findAll("UINavWidget")) do
        if valid(w) then
            local okC, comp = pcall(function() return w.CurrentComponent end)
            if okC and valid(comp) then return comp end
        end
    end
    for _, w in ipairs(findAll("UserWidget")) do
        if valid(w) then
            local ok, has = pcall(function() return w:HasKeyboardFocus() end)
            if ok and has == true then return w end
        end
    end
    return nil
end

local function focusWidget(widget)
    if not valid(widget) then return false, "widget is not a valid UObject" end
    local pc = playerController()
    local okFocusable, wasFocusable = pcall(function() return widget.bIsFocusable end)
    if okFocusable and wasFocusable == false then
        pcall(function() widget.bIsFocusable = true end)
    end
    local errors = {}
    local function attempt(label, fn)
        local ok, res = pcall(fn)
        if not ok then errors[#errors + 1] = label .. ": " .. tostring(res); return false end
        return true
    end
    if valid(pc) and type(widget.SetUserFocus) == "function" then
        attempt("SetUserFocus", function() return widget:SetUserFocus(pc) end)
    end
    if type(widget.SetKeyboardFocus) == "function" then
        attempt("SetKeyboardFocus", function() return widget:SetKeyboardFocus() end)
    end
    if type(widget.SetFocus) == "function" then
        attempt("SetFocus", function() return widget:SetFocus() end)
    end
    local focused = currentFocus()
    if sameObject(focused, widget) then return true end
    local okH, has = pcall(function() return widget:HasKeyboardFocus() end)
    if okH and has == true then return true end
    local okA, any = pcall(function() return widget:HasAnyUserFocus() end)
    if okA and any == true then return true end
    if #errors > 0 then return false, table.concat(errors, "; ") end
    local got = fullName(focused)
    if got == nil then return false, "focus did not move to the widget" end
    return false, "focus is on " .. got
end

local function restoreViewportFocus()
    local wbl = findObject(PATHS.widgetBlueprintLibrary)
    if not valid(wbl) then return false, "WidgetBlueprintLibrary is not available" end
    local ok, err = pcall(function() return wbl:SetFocusToGameViewport() end)
    if not ok then return false, tostring(err) end
    return true
end

local function restoreLease(entry)
    if not entry.active then return true end
    entry.active = false
    local index
    for i, item in ipairs(S.leases) do
        if item == entry then index = i; break end
    end
    local later = false
    if index then
        for i = index + 1, #S.leases do
            local item = S.leases[i]
            if item.active then
                later = true
                -- A nested push recorded this lease's widget as its previous focus; when that
                -- intermediate lease is removed out of order, link it to the earlier target.
                if sameObject(item.previous, entry.widget) then
                    item.previous = entry.previous
                end
            end
        end
        table.remove(S.leases, index)
    end
    if entry.cleanup then
        pcall(ownership.removeCleanup, entry.mod, entry.cleanup)
        entry.cleanup = nil
    end
    if later then return true end
    local target = entry.previous
    if valid(target) then
        local ok, err = focusWidget(target)
        if not ok then return false, "could not restore focus: " .. tostring(err) end
        return true
    end
    if target ~= nil then
        -- The previous widget was destroyed; return focus to the game viewport.
        local ok, err = restoreViewportFocus()
        if not ok then return false, "previous focus widget is invalid and " .. tostring(err) end
        return true
    end
    restoreViewportFocus()
    return true
end

-- forMod(m, api, Mod) -> { focus = Mod.ui.focus, buttonGuide = Mod.ui.buttonGuide }
function M.forMod(m, api, Mod)
    local id = m.id
    local F, B = {}, {}

    -- get() -> focused widget|nil. Returns the CommonUI/UINavigation current component, or the
    -- active UINavWidget, or a UMG widget reporting keyboard focus.
    function F.get()
        return currentFocus()
    end

    -- push(widget) -> handle { widget, previous, restore(), isActive() }|nil, err.
    -- Remembers the current focused widget, focuses `widget`, and restores the previous focus on
    -- restore() or automatically when the mod is disabled.
    function F.push(widget)
        if m.enabled == false then return nil, "mod is disabled" end
        if not valid(widget) then return nil, "Mod.ui.focus.push: widget must be a valid UObject" end
        local previous = currentFocus()
        local ok, err = focusWidget(widget)
        if not ok then return nil, "Mod.ui.focus.push: " .. tostring(err) end
        local entry = {
            mod = m, modId = id, widget = widget, previous = previous, active = true,
        }
        entry.cleanup = ownership.defer(m, "UI focus", function() return restoreLease(entry) end)
        S.leases[#S.leases + 1] = entry
        local handle = { widget = widget, previous = previous }
        function handle.restore() return restoreLease(entry) end
        function handle.isActive() return entry.active end
        return handle
    end

    -- navigate(direction) -> true, or nil, err. Sends EUINavigation to UINavPCComponent.
    function F.navigate(direction)
        local handled, rerr = inputOwnership.shared:routeNavigate(direction)
        if handled == true then return true end
        if handled == nil then return nil, rerr end
        local nav = navComponent()
        if not nav then return nil, "UINavPCComponent is not available" end
        local value, err = resolveEnum("EUINavigation", direction, "Mod.ui.focus.navigate: direction")
        if value == nil then return nil, err end
        local ok, res = pcall(function() return nav:NavigateInDirection(value, 0) end)
        if not ok then return nil, "NavigateInDirection: " .. tostring(res) end
        return true
    end

    -- select() -> true, or nil, err. Sends SimulateSelect() to UINavPCComponent.
    function F.select()
        if inputOwnership.shared:routeSelect() == true then return true end
        local nav = navComponent()
        if not nav then return nil, "UINavPCComponent is not available" end
        local ok, res = pcall(function() return nav:SimulateSelect() end)
        if not ok then return nil, "SimulateSelect: " .. tostring(res) end
        return true
    end

    -- back() -> true, or nil, err. Sends SimulateReturn() to UINavPCComponent.
    function F.back()
        if inputOwnership.shared:routeBack() == true then return true end
        local nav = navComponent()
        if not nav then return nil, "UINavPCComponent is not available" end
        local ok, res = pcall(function() return nav:SimulateReturn() end)
        if not ok then return nil, "SimulateReturn: " .. tostring(res) end
        return true
    end

    -- text(action, family?) -> guide text string, or nil, err. Wraps BCS_ButtonGuideLibrary.
    function B.text(action, family)
        local lib = buttonGuideLibrary()
        if not lib then return nil, "BCS_ButtonGuideLibrary is not available" end
        local ctx = worldContext()
        if not ctx then return nil, "world context object is not available" end
        local actionValue, err = resolveEnum("EBCS_ButtonGuideAction", action, "Mod.ui.buttonGuide.text: action")
        if actionValue == nil then return nil, err end
        local result
        if family ~= nil then
            local familyValue; familyValue, err = resolveEnum("EBCS_ButtonGuideDeviceFamily", family,
                "Mod.ui.buttonGuide.text: family")
            if familyValue == nil then return nil, err end
            local ok, value = pcall(function() return lib:GetButtonGuideTextForFamily(actionValue, familyValue) end)
            if not ok then return nil, "GetButtonGuideTextForFamily: " .. tostring(value) end
            result = value
        else
            local ok, value = pcall(function() return lib:GetButtonGuideText(ctx, actionValue) end)
            if not ok then return nil, "GetButtonGuideText: " .. tostring(value) end
            result = value
        end
        return textString(result, "BCS_ButtonGuideLibrary")
    end

    -- family() -> { name, value }, or nil, err. Current button-guide device family.
    function B.family()
        local lib = buttonGuideLibrary()
        if not lib then return nil, "BCS_ButtonGuideLibrary is not available" end
        local ctx = worldContext()
        if not ctx then return nil, "world context object is not available" end
        local ok, value = pcall(function() return lib:GetCurrentDeviceFamily(ctx) end)
        if not ok then return nil, "GetCurrentDeviceFamily: " .. tostring(value) end
        if type(value) ~= "number" then return nil, "GetCurrentDeviceFamily returned " .. type(value) end
        local familyValue = math.floor(value)
        return { name = enumEntryName("EBCS_ButtonGuideDeviceFamily", familyValue), value = familyValue }
    end

    -- moveKeys(presetId) -> glyph string, or nil, err. Wraps MakeMoveKeysGlyph.
    function B.moveKeys(presetId)
        if type(presetId) ~= "string" or presetId:match("^%s*$") then
            return nil, "Mod.ui.buttonGuide.moveKeys: presetId must be a non-empty string"
        end
        local lib = buttonGuideLibrary()
        if not lib then return nil, "BCS_ButtonGuideLibrary is not available" end
        local fname = rawget(_G, "FName")
        local okN, preset = pcall(function()
            if type(fname) == "function" then return fname(presetId) end
            return presetId
        end)
        if not okN or preset == nil then return nil, "could not create FName: " .. tostring(preset) end
        local ok, value = pcall(function() return lib:MakeMoveKeysGlyph(preset) end)
        if not ok then return nil, "MakeMoveKeysGlyph: " .. tostring(value) end
        if type(value) == "string" then return value end
        return textString(value, "MakeMoveKeysGlyph")
    end

    -- setAction(glyph, action) -> true, or nil, err. Sets action on a BCS_ButtonGuideGlyph and refreshes it.
    function B.setAction(glyph, action)
        if not valid(glyph) then return nil, "Mod.ui.buttonGuide.setAction: glyph must be a valid UObject" end
        local value, err = resolveEnum("EBCS_ButtonGuideAction", action, "Mod.ui.buttonGuide.setAction: action")
        if value == nil then return nil, err end
        local ok, res = pcall(function() return glyph:SetAction(value) end)
        if not ok then return nil, "SetAction: " .. tostring(res) end
        local okR, refreshErr = pcall(function()
            if type(glyph.RefreshGlyph) == "function" then return glyph:RefreshGlyph() end
        end)
        if not okR then return nil, "RefreshGlyph: " .. tostring(refreshErr) end
        return true
    end

    return { focus = F, buttonGuide = B }
end

return M
