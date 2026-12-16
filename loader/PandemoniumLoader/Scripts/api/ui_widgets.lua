local ownership = require("core.ownership")
local json = require("core.json")
local settingsMod = require("core.settings")
-- Public PandemoniumAPI -- semver + deprecation policy apply.
-- api.ui_widgets: simple UMG panels, subtitles and modal messages for mods (Mod.ui.panel/subtitle/message).
--
-- The widgets are built from the engine's own UMG classes through reflection, inside a standalone
-- UserWidget added to the viewport (the same pattern as api/ui_toast.lua). Buttons are the game's native
-- navigation buttons (WB_UINavButton_Text_C), because UMG Button.OnClicked delegates cannot be bound from
-- Lua yet. Clicks are observed with one RegisterHook on UINavComponent:OnButtonClicked (the mechanism the
-- loader's own Mods menu uses) and dispatched by the button's full object name. Handlers run on a later
-- tick so a callback may freely add/remove widgets.
--
-- Everything here is fail-soft: if a class/asset is missing or the engine refuses a call, the error is
-- logged once through the mod's logger and the API keeps returning valid (but inert) panel objects.
local log = require("core.log")

local M = {}
-- The title menu installs this narrow adapter when a title widget is ready. Keeping it
-- optional lets Mod.ui.title registration remain safe when the optional UI module is absent.
local titleAdapter = nil
local titleRegistrations = {}
local titleCustomizations = {}
local currentTitleWidget = nil

local function activeTitleEntries()
    local entries = {}
    for _, record in ipairs(titleRegistrations) do
        if record.active and record.mod.enabled ~= false then entries[#entries + 1] = record.entry end
    end
    local position = {}
    for i, entry in ipairs(entries) do position[entry] = i end
    table.sort(entries, function(x, y)
        if x.order ~= y.order then return x.order < y.order end
        return position[x] < position[y]
    end)
    return entries
end

local function refreshTitleAdapter()
    if not titleAdapter or type(titleAdapter.replace) ~= "function" then return true end
    return ownership.run(function() return titleAdapter.replace(activeTitleEntries()) end)
end

local function removeTitleRecord(record)
    for i = #titleRegistrations, 1, -1 do
        if titleRegistrations[i] == record then table.remove(titleRegistrations, i) end
    end
end

local function applyTitleCustomizations(widget)
    if widget == nil then return end
    for _, rec in ipairs(titleCustomizations) do
        if rec.active and rec.mod.enabled ~= false and type(rec.apply) == "function" then
            pcall(rec.apply, widget)
        end
    end
end

function M.setTitleAdapter(adapter)
    titleAdapter = type(adapter) == "table" and adapter or nil
    if adapter == nil then
        currentTitleWidget = nil
    elseif type(adapter) == "table" and adapter.widget ~= nil then
        currentTitleWidget = adapter.widget
        applyTitleCustomizations(currentTitleWidget)
    end
    refreshTitleAdapter()
end

function M.getTitleWidget()
    if currentTitleWidget ~= nil then
        local ok, v = pcall(function() return currentTitleWidget:IsValid() end)
        if ok and v == true then return currentTitleWidget end
    end
    local f = rawget(_G, "FindFirstOf")
    if type(f) == "function" then
        local ok, w = pcall(f, "WB_Title_C")
        if ok and w ~= nil then
            local okV, v = pcall(function() return w:IsValid() end)
            local okN, n = pcall(function() return w:GetName() end)
            if okV and v == true and (not okN or n ~= "Default__WB_Title_C") then
                currentTitleWidget = w
                return w
            end
        end
    end
    return nil
end

function M.normalizeTitleEntry(kind, opts)
    if kind ~= "button" and kind ~= "screen" then return nil, "unsupported title entry" end
    if type(opts) ~= "table" then return nil, "options must be a table" end
    if kind == "button" and type(opts.onClick) ~= "function" then return nil, "onClick must be a function" end
    if kind == "screen" and type(opts.build) ~= "function" then return nil, "build must be a function" end
    local textKey = opts.text or opts.title
    if type(textKey) ~= "string" or textKey == "" then return nil, "text/title must be a non-empty string or localization key" end
    local order = tonumber(opts.order) or 0
    if order ~= order or order == math.huge or order == -math.huge then order = 0 end
    return { kind = kind, text = tostring(textKey), title = tostring(textKey), order = order,
        onClick = opts.onClick, build = opts.build }
end

-- Engine assumptions. The UMG namespace and WidgetBlueprintLibrary path are exercised by api/ui_toast.lua
-- and ui/title_menu.lua; the navigation button asset is the one the loader's Mods menu uses. Input-mode and
-- pause helpers below are best effort (see the report for live probes).
local PATHS = {
    umg = "/Script/UMG.",
    userWidget = "/Script/UMG.UserWidget",
    widgetTree = "/Script/UMG.WidgetTree",
    widgetBlueprintLibrary = "/Script/UMG.Default__WidgetBlueprintLibrary",
    gameplayStatics = "/Script/Engine.Default__GameplayStatics", -- untested
    navButtonAsset = "/Game/Bacchus/Art/UI/UINav/WB_UINavButton_Text",
    navButtonClass = "/Game/Bacchus/Art/UI/UINav/WB_UINavButton_Text.WB_UINavButton_Text_C",
    navClickHook = "/Script/UINavigation.UINavComponent:OnButtonClicked",
}

-- ESlateVisibility
local VIS_VISIBLE, VIS_COLLAPSED, VIS_HITINVIS, VIS_SELFHITINVIS = 0, 1, 3, 4
-- EHorizontalAlignment / EVerticalAlignment
local HA_FILL, HA_CENTER = 0, 2
local VA_FILL, VA_CENTER, VA_BOTTOM = 0, 2, 3

local WHITE = { R = 1, G = 1, B = 1, A = 1 }
local LIGHT = { R = 0.86, G = 0.86, B = 0.9, A = 1 }
local GREY = { R = 0.66, G = 0.66, B = 0.7, A = 1 }
local PINK = { R = 1, G = 0.55, B = 0.8, A = 1 }

local DEFAULTS = { x = 80, y = 100, width = 460, height = 360 }

local CLASS = {}
local HOST_NO = 0

local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function findObject(path)
    local sf = rawget(_G, "StaticFindObject")
    if type(sf) ~= "function" or type(path) ~= "string" then return nil end
    local ok, obj = pcall(sf, path)
    if ok and valid(obj) then return obj end
    return nil
end

local function findClass(name)
    local c = CLASS[name]
    if valid(c) then return c end
    c = findObject(PATHS.umg .. name)
    if valid(c) then CLASS[name] = c end
    return c
end

local function firstOf(className)
    local f = rawget(_G, "FindFirstOf")
    if type(f) ~= "function" then return nil end
    local ok, o = pcall(f, className)
    if ok and valid(o) then return o end
    return nil
end

local function finite(v, fallback)
    v = tonumber(v)
    if v == nil or v ~= v or v == math.huge or v == -math.huge then return fallback end
    return v
end

local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function margin(l, t, r, b)
    return { Left = l or 0, Top = t or 0, Right = r or 0, Bottom = b or 0 }
end

local function setText(tb, s)
    local ok = pcall(function() tb:SetText(FText(tostring(s or ""))) end)
    return ok
end

local function fmtNumber(v)
    if type(v) ~= "number" then return tostring(v) end
    return (string.format("%.6g", v))
end

---------------------------------------------------------------------------------------------------
-- pure state helpers (unit tested without the engine)
---------------------------------------------------------------------------------------------------

---Normalises panel options. Returns a new table; never throws.
function M.normalizeOptions(opts)
    if type(opts) == "string" then opts = { title = opts } end
    if type(opts) ~= "table" then opts = {} end
    local title = opts.title
    if title ~= nil then title = tostring(title); if title == "" then title = nil end end
    local o = {
        title = title,
        x = finite(opts.x, DEFAULTS.x),
        y = finite(opts.y, DEFAULTS.y),
        width = math.max(80, finite(opts.width, DEFAULTS.width)),
        height = math.max(48, finite(opts.height, DEFAULTS.height)),
        hidden = opts.hidden == true or opts.visible == false,
        pause = opts.pause == true,
        input = opts.input ~= false,
        z = finite(opts.z, 1000),
    }
    return o
end

---Creates the headless panel state used by the real panel object.
function M.newState(opts)
    local o = M.normalizeOptions(opts)
    return { opts = o, rows = {}, nextId = 1, visible = not o.hidden, destroyed = false }
end

local function addRow(st, row)
    if type(st) ~= "table" or st.destroyed then return nil end
    row.id = st.nextId
    st.nextId = st.nextId + 1
    st.rows[#st.rows + 1] = row
    return row
end

function M.addText(st, text)
    return addRow(st, { kind = "text", text = tostring(text or "") })
end

function M.addButton(st, label, fn)
    return addRow(st, { kind = "button", label = tostring(label or ""), fn = fn })
end

function M.addCheckbox(st, label, value, fn)
    return addRow(st, { kind = "checkbox", label = tostring(label or ""), value = value == true, fn = fn })
end

---A reasonable increment for a slider range (1, 2 or 5 times a power of ten).
function M.niceStep(min, max)
    local span = math.abs((tonumber(max) or 1) - (tonumber(min) or 0))
    if span <= 0 then return 0 end
    local raw = span / 20
    local mag = 10 ^ math.floor(math.log(raw, 10))
    local n = raw / mag
    local mult = 1
    if n >= 1.5 and n < 3 then mult = 2
    elseif n >= 3 and n < 7 then mult = 5
    elseif n >= 7 then mult = 10 end
    return mult * mag
end

function M.addSlider(st, label, min, max, value, fn, step)
    min = finite(min, 0)
    max = finite(max, min + 1)
    if max < min then min, max = max, min end
    if max == min then max = min + 1 end
    step = finite(step, M.niceStep(min, max))
    if step <= 0 then step = (max - min) / 20 end
    value = clamp(finite(value, min), min, max)
    return addRow(st, { kind = "slider", label = tostring(label or ""), min = min, max = max,
                        step = step, value = value, fn = fn })
end

local function rowById(st, id)
    for _, row in ipairs(st.rows or {}) do
        if row.id == id then return row end
    end
end

---Flips a checkbox row. Returns the new value, or nil when the row is gone/wrong kind.
function M.toggleCheckbox(st, id)
    local row = rowById(st, id)
    if not row or row.kind ~= "checkbox" then return nil end
    row.value = not row.value
    return row.value
end

---Sets a slider row, clamped to its range. Returns the stored value or nil.
function M.setSlider(st, id, value)
    local row = rowById(st, id)
    if not row or row.kind ~= "slider" then return nil end
    value = finite(value, row.value)
    row.value = clamp(value, row.min, row.max)
    return row.value
end

---Moves a slider by n steps (usually -1/+1). Returns the stored value or nil.
function M.bumpSlider(st, id, n)
    local row = rowById(st, id)
    if not row or row.kind ~= "slider" then return nil end
    return M.setSlider(st, id, row.value + (tonumber(n) or 0) * row.step)
end

---Clamps a subtitle duration to 0.5..30 seconds.
function M.clampSeconds(seconds, fallback)
    seconds = finite(seconds, fallback or 4)
    return clamp(seconds, 0.5, 30)
end

-- Pure transaction helper used by confirmSpend and its headless tests.
function M.spend(price, readBalance, deduct)
    if type(price) ~= "number" or price ~= price or price == math.huge or price == -math.huge or price ~= math.floor(price) or price < 0 then
        return false, "invalid price"
    end
    if type(readBalance) ~= "function" or type(deduct) ~= "function" then
        return false, "coin API unavailable"
    end
    local ok, balance = pcall(readBalance)
    balance = ok and tonumber(balance) or nil
    if not balance or balance ~= balance or balance == math.huge or balance == -math.huge or balance < 0 then return false, "balance unavailable" end
    if balance < price then return false, "insufficient funds", balance end
    local okDebit, result, err = pcall(deduct, balance - price)
    if not okDebit then return false, tostring(result), balance end
    if result == false or result == nil then return false, err or "coin deduction failed", balance end
    return true, nil, balance - price
end

function M.spendButtons(price, balance)
    if type(balance) == "number" and balance == balance and balance ~= math.huge and balance ~= -math.huge and balance < price then
        return { "Cancel" }
    end
    return { "Cancel", "Buy" }
end

---Normalises the buttons argument of Mod.ui.message (array of strings/tables, or a map).
function M.normalizeButtons(buttons)
    local list = {}
    if type(buttons) == "string" or type(buttons) == "number" then
        list = { buttons }
    elseif type(buttons) == "table" then
        if buttons.label ~= nil or buttons.text ~= nil then
            list = { buttons }
        elseif #buttons > 0 then
            for i = 1, #buttons do list[#list + 1] = buttons[i] end
        else
            local keys = {}
            for k in pairs(buttons) do keys[#keys + 1] = k end
            table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
            for _, k in ipairs(keys) do
                list[#list + 1] = { label = tostring(k), value = buttons[k] }
            end
        end
    end
    local out = {}
    for i = 1, #list do
        local e = list[i]
        local label, value
        if type(e) == "table" then
            label = e.label
            if label == nil then label = e.text end
            if label == nil then label = e.value end
            value = e.value
            if value == nil then value = label end
        else
            label = e
            value = e
        end
        if label ~= nil then
            label = tostring(label)
            if label ~= "" then out[#out + 1] = { label = label, value = value } end
        end
        if #out >= 8 then break end
    end
    if #out == 0 then out[1] = { label = "OK", value = "OK" } end
    return out
end

---Parses and validates a JSON settings specification (JSON string, manifest object with .settings, or array of defs).
---Returns { title = string|nil, defs = SettingDef[], values = table }, err.
function M.parseSettingsSpec(raw, initialValues)
    local decoded = raw
    if type(raw) == "string" then
        local ok, res, derr = pcall(json.decode, raw)
        if not ok then return nil, tostring(res) end
        if res == nil then return nil, tostring(derr or "invalid JSON") end
        decoded = res
    end
    if type(decoded) ~= "table" then
        return nil, "settings specification must be a JSON string or table"
    end
    local title = type(decoded.title) == "string" and decoded.title ~= "" and decoded.title or nil
    local list = decoded.settings ~= nil and decoded.settings or decoded
    if type(list) ~= "table" then
        return nil, "settings specification must contain a settings array"
    end
    local defs, seen = {}, {}
    for i, item in ipairs(list) do
        local def, err = settingsMod.validateDef(item)
        if not def then
            return nil, string.format("setting #%d: %s", i, tostring(err))
        end
        if seen[def.key] then
            return nil, "duplicate setting key '" .. def.key .. "'"
        end
        seen[def.key] = true
        defs[#defs + 1] = def
    end
    local values = settingsMod.resolve(defs, type(initialValues) == "table" and initialValues or {})
    return { title = title, defs = defs, values = values }
end

---------------------------------------------------------------------------------------------------
-- engine helpers
---------------------------------------------------------------------------------------------------

local function mk(className, outer, fname)
    local c = findClass(className)
    if not valid(c) then error("class not found: " .. className) end
    local sc = rawget(_G, "StaticConstructObject")
    if type(sc) ~= "function" then error("StaticConstructObject unavailable") end
    local fn = rawget(_G, "FName")
    local ok, w
    if fname and type(fn) == "function" then ok, w = pcall(sc, c, outer, fn(fname))
    else ok, w = pcall(sc, c, outer) end
    if not ok or not valid(w) then error("construct failed: " .. className) end
    return w
end

-- Game font: only the reflected FontObject pointer is ever copied; the
-- FSlateFontInfo struct itself (which has native, refcounted members) is never
-- kept or re-assigned wholesale.
local FONT_ASSET_PATH = "/Game/Bacchus/Gameplay/Font/Composite/Font_Main.Font_Main"
local fontAsset
local function gameFontObject()
    if valid(fontAsset) then return fontAsset end
    local ok, a = pcall(StaticFindObject, FONT_ASSET_PATH)
    if ok and valid(a) then fontAsset = a; return a end
    local f = rawget(_G, "FindAllOf")
    if type(f) == "function" then
        local okl, list = pcall(f, "TextBlock")
        if okl and type(list) == "table" then
            for _, tb in ipairs(list) do
                if valid(tb) then
                    local ok2, o = pcall(function() return tb.Font.FontObject end)
                    if ok2 and valid(o) then fontAsset = o; return o end
                end
            end
        end
    end
    return nil
end

local function applyFont(tb, size, typeface)
    local fo = gameFontObject()
    pcall(function()
        local f = tb.Font
        if fo ~= nil then f.FontObject = fo end
        f.TypefaceFontName = FName(typeface or "Default")
        f.Size = size
    end)
    pcall(function() tb:SetFont(tb.Font) end)
end

local function makeText(tree, text, size, color, opts)
    opts = opts or {}
    local tb = mk("TextBlock", tree)
    applyFont(tb, size or 22)
    setText(tb, text)
    pcall(function() tb:SetColorAndOpacity({ SpecifiedColor = color or WHITE, ColorUseRule = 0 }) end)
    if opts.wrap then pcall(function() tb:SetAutoWrapText(true) end) end
    if opts.center then pcall(function() tb:SetJustification(1) end) end
    if opts.minWidth then pcall(function() tb:SetMinDesiredWidth(opts.minWidth) end) end
    if opts.shadow ~= false then
        pcall(function()
            tb:SetShadowOffset({ X = 1, Y = 1 })
            tb:SetShadowColorAndOpacity({ R = 0, G = 0, B = 0, A = 0.8 })
        end)
    end
    return tb
end

local function addV(box, widget, padB, fill, halign)
    local slot = box:AddChildToVerticalBox(widget)
    if slot then
        slot:SetPadding(margin(0, 0, 0, padB or 0))
        if fill then slot:SetSize({ Value = 1, SizeRule = 1 }) end
        if halign then slot:SetHorizontalAlignment(halign) end
    end
    return slot
end

local function addH(box, widget, padR, fill, valign)
    local slot = box:AddChildToHorizontalBox(widget)
    if slot then
        slot:SetPadding(margin(0, 0, padR or 0, 0))
        if fill then slot:SetSize({ Value = 1, SizeRule = 1 }) end
        slot:SetVerticalAlignment(valign or VA_CENTER)
    end
    return slot
end

local function makeHost(tag)
    local wbl = findObject(PATHS.widgetBlueprintLibrary)
    local cls = findObject(PATHS.userWidget)
    if not (valid(wbl) and valid(cls)) then return nil, nil, nil, "UserWidget/WidgetBlueprintLibrary not found" end
    local world = firstOf("World")
    local pc = firstOf("PlayerController")
    local ok, w = pcall(function() return wbl:Create(world, cls, pc) end)
    if not ok or not valid(w) then return nil, nil, nil, "WidgetBlueprintLibrary:Create failed" end
    HOST_NO = HOST_NO + 1
    local tree
    ok, tree = pcall(function() return mk("WidgetTree", w, tag .. "_Tree_" .. HOST_NO) end)
    if not ok or not valid(tree) then return nil, nil, nil, "WidgetTree creation failed" end
    pcall(function() w.WidgetTree = tree end)
    local root
    ok, root = pcall(function() return mk("CanvasPanel", tree) end)
    if not ok or not valid(root) then return nil, nil, nil, "root CanvasPanel creation failed" end
    pcall(function() tree.RootWidget = root end)
    return w, tree, root
end

local function addToViewport(host, z)
    if not valid(host) then return false end
    local ok = pcall(function() host:AddToViewport(z) end)
    if not ok then return false end
    local okv, inVp = pcall(function() return host:IsInViewport() end)
    if okv then return inVp == true end
    return true
end

local function navClass()
    local c = findClass("__nav")
    if valid(c) then return c end
    c = findObject(PATHS.navButtonClass)
    if not valid(c) then
        local la = rawget(_G, "LoadAsset")
        if type(la) == "function" then
            pcall(la, PATHS.navButtonAsset)
            c = findObject(PATHS.navButtonClass)
        end
    end
    if valid(c) then CLASS["__nav"] = c end
    return c
end

local function ensureClickHook()
    if rawget(_G, "__PNDM_UI_WIDGET_CLICKHOOK") == true then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return false end
    local ok = pcall(reg, PATHS.navClickHook, function(self)
        local oks, name = pcall(function() return self:get():GetFullName() end)
        if not oks or type(name) ~= "string" then return end
        local map = rawget(_G, "__PNDM_UI_WIDGET_BUTTONS")
        local fn = type(map) == "table" and map[name] or nil
        if not fn then return end
        local function run()
            -- the button may have been destroyed/rebuilt during the delay
            if type(map) == "table" and map[name] ~= fn then return end
            local okc, err = pcall(fn)
            if not okc then log.warn("[ui] button handler failed: %s", tostring(err)) end
        end
        local delay = rawget(_G, "ExecuteWithDelay")
        local thread = rawget(_G, "ExecuteInGameThread")
        if type(delay) == "function" then
            delay(150, function() if type(thread) == "function" then thread(run) else run() end end)
        elseif type(thread) == "function" then thread(run)
        else run() end
    end)
    if ok then rawset(_G, "__PNDM_UI_WIDGET_CLICKHOOK", true) end
    return ok
end

local function registerButton(inst, btn, fn)
    local ok, name = pcall(function() return btn:GetFullName() end)
    if not ok or type(name) ~= "string" or name == "" then return nil end
    local map = rawget(_G, "__PNDM_UI_WIDGET_BUTTONS")
    if type(map) ~= "table" then map = {}; rawset(_G, "__PNDM_UI_WIDGET_BUTTONS", map) end
    local function wrapped()
        if inst.mod.enabled == false then return end
        local okc, err = pcall(fn)
        if not okc then inst:warn("callback", "UI callback failed: %s", tostring(err)) end
    end
    map[name] = wrapped
    inst.buttons[name] = wrapped
    return name
end

local function unregisterButton(inst, name)
    if not name then return end
    inst.buttons[name] = nil
    local map = rawget(_G, "__PNDM_UI_WIDGET_BUTTONS")
    if type(map) == "table" then map[name] = nil end
end

local function widgetClassName(w)
    local ok, name = pcall(function() return w:GetClass():GetName() end)
    return ok and type(name) == "string" and name or nil
end

local function walkWidgets(root, fn, depth)
    if root == nil or depth > 8 then return false end
    if fn(root) == true then return true end
    local ok, count = pcall(function() return root:GetChildrenCount() end)
    if ok and type(count) == "number" then
        for i = 0, count - 1 do
            local okC, child = pcall(function() return root:GetChildAt(i) end)
            if okC and child and walkWidgets(child, fn, depth + 1) then return true end
        end
    end
    return false
end

local function navWidgetRoot(btn)
    local ok, tree = pcall(function() return btn.WidgetTree end)
    if ok and valid(tree) then
        local okR, root = pcall(function() return tree.RootWidget end)
        if okR and valid(root) then return root end
    end
    local okS, sizeBox = pcall(function() return btn.SizeBox_0 end)
    if okS and valid(sizeBox) then return sizeBox end
    return nil
end

-- Fit a native nav button's label inside its bounds: smaller measured glyph height plus a
-- zero-padded, vertically/horizontally centred content slot (the asset default adds a
-- bottom-only 4px pad, which pushes taller labels past the button edge).
local function styleNavButton(btn, fontSize)
    local root = navWidgetRoot(btn)
    if not root then return false end
    local label, buttonWidget
    walkWidgets(root, function(w)
        local cls = widgetClassName(w)
        if cls == "UINavButtonBase" then buttonWidget = w
        elseif cls == "TextBlock" then label = w end
        return false
    end, 0)
    if buttonWidget then
        pcall(function()
            local slot = buttonWidget:GetContentSlot()
            if slot then
                slot:SetPadding(margin(0, 0, 0, 0))
                slot:SetVerticalAlignment(VA_CENTER)
                slot:SetHorizontalAlignment(HA_CENTER)
            end
        end)
    end
    if label then
        pcall(function() label:SetJustification(1) end)
        applyFont(label, fontSize or 20, "Default")
    end
    return label ~= nil or buttonWidget ~= nil
end

local function makeNavButton(inst, host, text, w, h, handler, fontSize)
    local cls = navClass()
    local wbl = findObject(PATHS.widgetBlueprintLibrary)
    if not (valid(cls) and valid(wbl)) then
        inst:warn("nav", "navigation button asset unavailable; interactive controls are disabled")
        return nil
    end
    ensureClickHook()
    local ok, btn = pcall(function() return wbl:Create(host, cls, nil) end)
    if not ok or not valid(btn) then
        inst:warn("nav_create", "navigation button creation failed")
        return nil
    end
    pcall(function()
        btn["In Width Override"] = w
        btn["In Height Override"] = h
    end)
    pcall(function() btn:PreConstruct(false) end)
    pcall(function() btn:SetText(FText(tostring(text or ""))) end)
    pcall(styleNavButton, btn, fontSize)
    pcall(function()
        btn.bUseTextColor = true
        btn.TextDefaultColor = WHITE
        btn.TextNavigatedColor = WHITE
    end)
    pcall(function() btn:SwitchTextColorToDefault() end)
    local key = handler and registerButton(inst, btn, handler) or nil
    return btn, key
end

---------------------------------------------------------------------------------------------------
-- input / pause (best effort)
---------------------------------------------------------------------------------------------------

local INPUT = { leases = {} }
local PAUSE = { count = 0, prev = false, changed = false, world = nil }

local function titleVisible()
    local f = rawget(_G, "FindAllOf")
    if type(f) ~= "function" then return false end
    local ok, list = pcall(f, "WB_Title_C")
    if not ok or type(list) ~= "table" then return false end
    for _, w in ipairs(list) do
        if valid(w) then
            local oki, inVp = pcall(function() return w:IsInViewport() end)
            if oki and inVp then return true end
        end
    end
    return false
end

local function setInputModeGameAndUI(wbl, pc, host)
    if type(wbl.SetInputMode_GameAndUIEx) == "function" then
        return wbl:SetInputMode_GameAndUIEx(pc, host, 0, false, false)
    end
    return wbl:SetInputModeGameAndUI(pc, host, 0, false)
end

local function setInputModeGameOnly(wbl, pc)
    if type(wbl.SetInputMode_GameOnly) == "function" then
        return wbl:SetInputMode_GameOnly(pc, false)
    end
    return wbl:SetInputModeGameOnly(pc)
end

local function focusWidget(host, pc)
    if not valid(host) then return end
    -- UserWidget defaults to non-focusable, which makes SetUserFocus/SetKeyboardFocus no-ops.
    pcall(function() host.bIsFocusable = true end)
    if valid(pc) and type(host.SetUserFocus) == "function" then
        pcall(function() host:SetUserFocus(pc) end)
    end
    if type(host.SetKeyboardFocus) == "function" then
        pcall(function() host:SetKeyboardFocus() end)
    end
end

local function setMouseCursor(pc, show)
    if type(pc.SetShowMouseCursor) == "function" then
        local ok, res, err = pcall(pc.SetShowMouseCursor, pc, show)
        if ok and res ~= false then return true end
        if ok and res == false then return false, err end
    end
    local ok, err = pcall(function() pc.bShowMouseCursor = show end)
    if not ok then return false, tostring(err) end
    return true
end

local function acquireInput(host)
    local pc = firstOf("PlayerController")
    if not valid(pc) then return nil end
    local leases = INPUT.leases
    if #leases == 0 then
        INPUT.pc = pc
        local ok, cursor = pcall(function() return pc.bShowMouseCursor end)
        INPUT.cursor = ok and cursor
        INPUT.cursorKnown = ok and type(cursor) == "boolean"
        INPUT.cursorChanged = ownership.run(function() return setMouseCursor(pc, true) end)
        INPUT.modeSet = false
    end
    local lease = { host = host }
    leases[#leases + 1] = lease
    if not titleVisible() then
        local wbl = findObject(PATHS.widgetBlueprintLibrary)
        if valid(wbl) then
            local ok = ownership.run(function() return setInputModeGameAndUI(wbl, pc, host) end)
            INPUT.modeSet = INPUT.modeSet or ok
        end
    end
    focusWidget(host, pc)
    return lease
end

local function releaseInput(lease)
    local leases = INPUT.leases
    local top = leases[#leases] == lease
    for i = #leases, 1, -1 do
        if leases[i] == lease then table.remove(leases, i); break end
    end
    if not top then return true end
    local pc, nextLease = INPUT.pc, leases[#leases]
    local undo = {}
    if valid(pc) then
        if not nextLease and INPUT.cursorChanged then
            undo[#undo + 1] = function()
                if not INPUT.cursorKnown then return false, "original mouse cursor visibility is unknown" end
                return setMouseCursor(pc, INPUT.cursor)
            end
        end
        if INPUT.modeSet then
            undo[#undo + 1] = function()
                local wbl = findObject(PATHS.widgetBlueprintLibrary)
                if not valid(wbl) then return false, "input mode library is unavailable" end
                if nextLease and valid(nextLease.host) then
                    local ok, err = setInputModeGameAndUI(wbl, pc, nextLease.host)
                    focusWidget(nextLease.host, pc)
                    return ok, err
                end
                return setInputModeGameOnly(wbl, pc)
            end
        end
    end
    local ok, err = ownership.drain(undo)
    if nextLease and valid(nextLease.host) then focusWidget(nextLease.host, pc) end
    if not nextLease then INPUT.pc, INPUT.modeSet = nil, false end
    return ok, err
end

local function ownUiState(inst, label, release)
    local active = true
    local function undo()
        if not active then return true end
        active = false
        return ownership.run(release)
    end
    ownership.defer(inst.mod, label, undo)
    return function()
        local ok, err = undo()
        if not ok then ownership.failed(inst.mod, label, err) end
        return ok, err
    end
end

local function holdInput(inst, host)
    local lease = acquireInput(host)
    if not lease then return nil end
    return ownUiState(inst, "UI focus", function() return releaseInput(lease) end)
end

local function acquirePause()
    local world = firstOf("World")
    local gs = findObject(PATHS.gameplayStatics)
    if not (valid(world) and valid(gs)) then return false end
    if PAUSE.count == 0 then
        local ok, was = pcall(function() return gs:IsGamePaused(world) end)
        if not ok or type(was) ~= "boolean" then return false end
        PAUSE.prev = was
        local okp = ownership.run(function() return gs:SetGamePaused(world, true) end)
        PAUSE.changed = okp
        PAUSE.world = world
    end
    if not PAUSE.changed then return false end
    PAUSE.count = PAUSE.count + 1
    return true
end

local function releasePause()
    if PAUSE.count <= 0 then return end
    PAUSE.count = PAUSE.count - 1
    if PAUSE.count > 0 or not PAUSE.changed then return end
    local world, gs = PAUSE.world, findObject(PATHS.gameplayStatics)
    PAUSE.changed = false
    PAUSE.world = nil
    if not valid(world) then return true end
    if not valid(gs) then return false, "gameplay statics unavailable" end
    return gs:SetGamePaused(world, PAUSE.prev)
end

local function holdPause(inst)
    if not acquirePause() then return nil end
    return ownUiState(inst, "UI pause", releasePause)
end

---------------------------------------------------------------------------------------------------
-- panel rendering
---------------------------------------------------------------------------------------------------

local renderPanel

local function buildPanelHost(inst, p)
    local o = p._state.opts
    local host, tree, root, err = makeHost("PNDM_UIPanel")
    if not host then return false, err end
    p._host, p._tree, p._root = host, tree, root
    local border = mk("Border", tree)
    border:SetBrushColor({ R = 0.018, G = 0.006, B = 0.028, A = 0.94 })
    border:SetPadding(margin(18, 14, 18, 14))
    local slot = root:AddChildToCanvas(border)
    slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 0, Y = 0 } })
    slot:SetAlignment({ X = 0, Y = 0 })
    slot:SetPosition({ X = o.x, Y = o.y })
    slot:SetSize({ X = o.width, Y = o.height })
    slot:SetAutoSize(false)
    local content = mk("VerticalBox", tree)
    border:SetContent(content)
    p._border, p._content = border, content
    local scroll = mk("ScrollBox", tree)
    local rows = mk("VerticalBox", tree)
    scroll:AddChild(rows)
    p._scroll, p._rows = scroll, rows
    if not addToViewport(host, o.z) then return false, "AddToViewport failed" end
    return true
end

local function clearButtons(p)
    for _, key in ipairs(p._buttonKeys or {}) do unregisterButton(p._inst, key) end
    p._buttonKeys = {}
end

local function clearSliderBinds(p)
    for _, binding in ipairs(p._sliderBinds or {}) do
        if type(binding.handle) == "number" and binding.slider then
            pcall(function()
                if valid(binding.slider) then binding.slider.OnValueChanged:Remove(binding.handle) end
            end)
        end
    end
    p._sliderBinds = {}
end

local function newButton(p, text, w, h, fn, fontSize)
    local btn, key = makeNavButton(p._inst, p._host, text, w, h, fn, fontSize)
    if key then p._buttonKeys[#p._buttonKeys + 1] = key end
    return btn
end

local function rowFailure(p, row, err)
    p._inst:warn("row_" .. tostring(row.kind), "could not build %s row: %s", tostring(row.kind), tostring(err))
    local ok, tb = pcall(makeText, p._tree, tostring(row.label or row.text or row.kind), 20, GREY, { wrap = true })
    if ok and valid(tb) then addV(p._rows, tb, 6) end
end

local function buildTextRow(p, row)
    addV(p._rows, makeText(p._tree, row.text, 22, LIGHT, { wrap = true }), 8)
end

local function buildButtonRow(p, row)
    local o = p._state.opts
    local width = math.max(120, o.width - 52)
    local btn = newButton(p, row.label, width, 48, function()
        if type(row.fn) == "function" then
            local ok, err = pcall(row.fn)
            if not ok then p._inst:warn("callback", "button '%s' handler failed: %s", row.label, tostring(err)) end
        end
        if not p._state.destroyed and p._state.visible then renderPanel(p) end
    end)
    if btn then addV(p._rows, btn, 8)
    else addV(p._rows, makeText(p._tree, "[ " .. row.label .. " ]", 20, LIGHT), 8) end
end

local function buildCheckboxRow(p, row)
    local o = p._state.opts
    local width = math.max(120, o.width - 52)
    local ov = mk("Overlay", p._tree)
    local bg = newButton(p, "", width, 48, function()
        local v = M.toggleCheckbox(p._state, row.id)
        if v ~= nil and type(row.fn) == "function" then
            local ok, err = pcall(row.fn, v)
            if not ok then p._inst:warn("callback", "checkbox '%s' handler failed: %s", row.label, tostring(err)) end
        end
        if not p._state.destroyed and p._state.visible then renderPanel(p) end
    end)
    if bg then ov:AddChildToOverlay(bg) end
    local hb = mk("HorizontalBox", p._tree)
    hb:SetVisibility(VIS_HITINVIS)
    local cb = mk("CheckBox", p._tree)
    pcall(function() cb:SetIsChecked(row.value) end)
    addH(hb, cb, 10)
    addH(hb, makeText(p._tree, row.label, 20, LIGHT), 0, true)
    local cs = ov:AddChildToOverlay(hb)
    if cs then
        cs:SetPadding(margin(14, 0, 10, 0))
        cs:SetHorizontalAlignment(HA_FILL)
        cs:SetVerticalAlignment(VA_CENTER)
    end
    if not bg then ov:SetVisibility(VIS_HITINVIS) end
    addV(p._rows, ov, 8)
end

local function updateSliderWidgets(p, row)
    local ref = p._rowRefs and p._rowRefs[row.id]
    if not ref or ref.row ~= row then return end
    if valid(ref.valueText) then setText(ref.valueText, fmtNumber(row.value)) end
    if valid(ref.slider) then
        local previous = p._updatingSliders[row.id] or 0
        p._updatingSliders[row.id] = previous + 1
        pcall(function() ref.slider:SetValue(row.value) end)
        if previous == 0 then p._updatingSliders[row.id] = nil
        else p._updatingSliders[row.id] = previous end
    end
end

local function bindSliderValue(p, row, slider)
    local bind = rawget(_G, "BindDelegate")
    if type(bind) ~= "function" then return end
    local ok, handle = pcall(bind, slider, "OnValueChanged", function(param)
        if p._state.destroyed then return end
        if (p._updatingSliders[row.id] or 0) > 0 then return end
        local okGet, rawValue = pcall(function() return param:get() end)
        if not okGet then return end
        local value = tonumber(rawValue)
        if value == nil or value ~= value then return end
        if row.step and row.step > 0 then
            value = row.min + math.floor((value - row.min) / row.step + 0.5) * row.step
            value = tonumber(string.format("%.12g", value)) or value
        end
        local stored = M.setSlider(p._state, row.id, value)
        if stored == nil then return end
        if type(row.fn) == "function" then
            local okCb, err = pcall(row.fn, stored)
            if not okCb then p._inst:warn("callback", "slider '%s' handler failed: %s", row.label, tostring(err)) end
        end
        if not p._state.destroyed and p._state.visible then updateSliderWidgets(p, row) end
    end)
    if ok and type(handle) == "number" then
        p._sliderBinds[#p._sliderBinds + 1] = { slider = slider, handle = handle }
    else
        p._inst:warn("slider_bind", "slider drag binding failed: %s", tostring(handle))
    end
end

local function buildSliderRow(p, row)
    local hb = mk("HorizontalBox", p._tree)
    addH(hb, makeText(p._tree, row.label, 20, LIGHT), 10, true)

    local function applyValue(stored)
        if stored == nil then return end
        if type(row.fn) == "function" then
            local ok, err = pcall(row.fn, stored)
            if not ok then p._inst:warn("callback", "slider '%s' handler failed: %s", row.label, tostring(err)) end
        end
        if not p._state.destroyed and p._state.visible then updateSliderWidgets(p, row) end
    end

    local function change(n)
        applyValue(M.bumpSlider(p._state, row.id, n))
    end

    local minus = newButton(p, "<", 50, 44, function() change(-1) end, 18) or
        makeText(p._tree, "<", 18, GREY)
    addH(hb, minus, 6)
    local sl = mk("Slider", p._tree)
    pcall(function()
        sl:SetMinValue(row.min)
        sl:SetMaxValue(row.max)
        sl:SetValue(row.value)
    end)
    pcall(function() sl:SetVisibility(VIS_VISIBLE) end)
    local ss = addH(hb, sl, 8)
    if ss then pcall(function() ss:SetSize({ Value = 1, SizeRule = 1 }) end) end
    local valueText = makeText(p._tree, fmtNumber(row.value), 20, WHITE, { center = true, minWidth = 54 })
    addH(hb, valueText, 6)
    local plus = newButton(p, ">", 50, 44, function() change(1) end, 18) or
        makeText(p._tree, ">", 18, GREY)
    addH(hb, plus)
    addV(p._rows, hb, 8)
    p._rowRefs[row.id] = { row = row, kind = "slider", hb = hb, slider = sl,
                           valueText = valueText, minus = minus, plus = plus }
    bindSliderValue(p, row, sl)
end

local function renderPanelUnsafe(p)
    local st = p._state
    if st.destroyed then return false end
    if not valid(p._host) then
        local ok, built, err = pcall(buildPanelHost, p._inst, p)
        if not ok then built, err = false, built end
        if not built then
            if valid(p._host) then pcall(function() p._host:RemoveFromViewport() end) end
            p._host, p._tree, p._root = nil, nil, nil
            p._border, p._content, p._scroll, p._rows = nil, nil, nil, nil
            p._inst:warn("build_panel", "Mod.ui.panel could not be built: %s", tostring(err))
            return false
        end
    end
    local okv, inVp = pcall(function() return p._host:IsInViewport() end)
    if okv and not inVp then addToViewport(p._host, st.opts.z) end
    pcall(function() p._host:SetVisibility(st.visible and VIS_SELFHITINVIS or VIS_COLLAPSED) end)
    if not st.visible then return true end

    clearSliderBinds(p)
    clearButtons(p)
    p._rowRefs = {}
    pcall(function() p._content:ClearChildren() end)
    local o = st.opts
    if o.title then
        addV(p._content, makeText(p._tree, o.title, 28, WHITE), 10)
    end
    addV(p._content, p._scroll, 0, true)
    pcall(function() p._rows:ClearChildren() end)

    for _, row in ipairs(st.rows) do
        local ok, err
        if row.kind == "text" then ok, err = pcall(buildTextRow, p, row)
        elseif row.kind == "button" then ok, err = pcall(buildButtonRow, p, row)
        elseif row.kind == "checkbox" then ok, err = pcall(buildCheckboxRow, p, row)
        elseif row.kind == "slider" then ok, err = pcall(buildSliderRow, p, row) end
        if ok == false then rowFailure(p, row, err) end
    end
    return true
end

renderPanel = function(p)
    local ok, built, err = pcall(renderPanelUnsafe, p)
    if not ok then
        p._inst:warn("render", "Mod.ui.panel rendering failed: %s", tostring(built))
        return false
    end
    return built, err
end

local function createPanel(inst, opts)
    local st = M.newState(opts)
    local p = { _state = st, _inst = inst, _buttonKeys = {}, _sliderBinds = {}, _rowRefs = {}, _updatingSliders = {} }

    function p:text(s)
        if not st.destroyed then
            M.addText(st, s)
            if st.visible then renderPanel(p) end
        end
        return p
    end

    function p:button(label, fn)
        if not st.destroyed then
            M.addButton(st, label, fn)
            if st.visible then renderPanel(p) end
        end
        return p
    end

    function p:checkbox(label, value, fn)
        if not st.destroyed then
            M.addCheckbox(st, label, value, fn)
            if st.visible then renderPanel(p) end
        end
        return p
    end

    function p:slider(label, min, max, value, fn, step)
        if not st.destroyed then
            M.addSlider(st, label, min, max, value, fn, step)
            if st.visible then renderPanel(p) end
        end
        return p
    end

    function p:show()
        if st.destroyed then return p end
        local wasVisible = st.visible
        st.visible = true
        local built = renderPanel(p)
        if built and not p._inputHeld and st.opts.input then
            p._inputHeld = holdInput(inst, p._host)
        end
        if built and st.opts.pause and not p._pauseHeld then
            p._pauseHeld = holdPause(inst)
        end
        if wasVisible and not built then p._inst:warn("show", "panel exists but has no widget") end
        return p
    end

    function p:hide()
        if st.destroyed then return p end
        st.visible = false
        if p._inputHeld then p._inputHeld(); p._inputHeld = false end
        if p._pauseHeld then p._pauseHeld(); p._pauseHeld = false end
        if valid(p._host) then pcall(function() p._host:SetVisibility(VIS_COLLAPSED) end) end
        return p
    end

    function p:destroy()
        if st.destroyed then return p end
        st.destroyed = true
        st.visible = false
        clearSliderBinds(p)
        clearButtons(p)
        p._rowRefs = {}
        if p._inputHeld then p._inputHeld(); p._inputHeld = false end
        if p._pauseHeld then p._pauseHeld(); p._pauseHeld = false end
        if valid(p._host) then
            pcall(function() p._host:RemoveFromViewport() end)
            pcall(function() p._host:RemoveFromParent() end)
        end
        p._host, p._tree, p._root, p._border, p._content, p._scroll, p._rows = nil, nil, nil, nil, nil, nil, nil
        inst.owned[p] = nil
        return p
    end

    function p:isVisible() return st.visible and not st.destroyed end
    function p:isDestroyed() return st.destroyed end

    inst.owned[p] = true
    if st.visible and inst.mod.enabled ~= false then p:show() end
    return p
end

---------------------------------------------------------------------------------------------------
-- subtitle (bottom centre; same host pattern as api/ui_toast.lua)
---------------------------------------------------------------------------------------------------

local function buildSubtitle(inst)
    local host, tree, root, err = makeHost("PNDM_UISubtitle")
    if not host then return nil, err end
    local border = mk("Border", tree)
    border:SetBrushColor({ R = 0.02, G = 0.0, B = 0.04, A = 0.78 })
    border:SetPadding(margin(24, 10, 24, 10))
    local tb = makeText(tree, "", 27, WHITE, { center = true })
    border:SetContent(tb)
    local slot = root:AddChildToCanvas(border)
    slot:SetAnchors({ Minimum = { X = 0.5, Y = 1 }, Maximum = { X = 0.5, Y = 1 } })
    slot:SetAlignment({ X = 0.5, Y = 1 })
    slot:SetPosition({ X = 0, Y = -56 })
    slot:SetAutoSize(true)
    pcall(function() host:SetVisibility(VIS_HITINVIS) end)
    if not addToViewport(host, 9998) then
        pcall(function() host:RemoveFromParent() end)
        return nil, "AddToViewport failed"
    end
    inst.sub = { host = host, tree = tree, border = border, label = tb, token = 0 }
    return inst.sub
end

local function destroySubtitle(inst)
    local s = inst.sub
    if not s then return end
    if s.timer and s.timer.cancel then pcall(s.timer.cancel, s.timer) end
    if valid(s.host) then
        pcall(function() s.host:RemoveFromViewport() end)
        pcall(function() s.host:RemoveFromParent() end)
    end
    inst.sub = nil
end

---------------------------------------------------------------------------------------------------
-- banner (top centre; non-blocking notification with title + text)
---------------------------------------------------------------------------------------------------

local function createBanner(inst, opts)
    opts = type(opts) == "table" and opts or { text = tostring(opts or "") }
    local title = opts.title ~= nil and tostring(opts.title) or nil
    if title == "" then title = nil end
    local text = tostring(opts.text or "")
    local secs = M.clampSeconds(opts.seconds, 4)
    local zOrder = finite(opts.zOrder or opts.z, 9997)
    local banner = { _inst = inst, _closed = false }

    local function close()
        if banner._closed then return end
        banner._closed = true
        if banner._timer and type(banner._timer.cancel) == "function" then
            pcall(banner._timer.cancel, banner._timer)
        end
        banner._timer = nil
        if valid(banner._host) then
            pcall(function() banner._host:RemoveFromViewport() end)
            pcall(function() banner._host:RemoveFromParent() end)
        end
        banner._host, banner._tree, banner._root = nil, nil, nil
        inst.owned[banner] = nil
    end

    function banner:close() close() end
    function banner:hide() close() end
    function banner:isOpen() return not banner._closed end
    function banner:isVisible() return not banner._closed end

    local ok, err = pcall(function()
        local host, tree, root, herr = makeHost("PNDM_UIBanner")
        if not host then error(herr) end
        banner._host, banner._tree, banner._root = host, tree, root

        local border = mk("Border", tree)
        border:SetBrushColor(opts.backgroundColor or { R = 0.03, G = 0.008, B = 0.05, A = 0.90 })
        border:SetPadding(margin(28, 14, 28, 14))
        local vb = mk("VerticalBox", tree)
        border:SetContent(vb)
        if title then
            addV(vb, makeText(tree, title, 28, opts.titleColor or PINK, { center = true }), text ~= "" and 4 or 0, false, HA_CENTER)
        end
        if text ~= "" then
            addV(vb, makeText(tree, text, 22, opts.textColor or WHITE, { center = true, wrap = true, minWidth = 320 }), 0, false, HA_CENTER)
        end

        local slot = root:AddChildToCanvas(border)
        slot:SetAnchors({ Minimum = { X = 0.5, Y = 0 }, Maximum = { X = 0.5, Y = 0 } })
        slot:SetAlignment({ X = 0.5, Y = 0 })
        slot:SetPosition({ X = 0, Y = finite(opts.y, 44) })
        slot:SetAutoSize(true)
        pcall(function() host:SetVisibility(VIS_HITINVIS) end)
        if not addToViewport(host, zOrder) then error("AddToViewport failed") end
    end)
    if not ok then
        inst:warn("build_banner", "Mod.ui.banner could not be built: %s", tostring(err))
        close()
    end

    if not banner._closed then
        local ms = math.max(50, math.floor(secs * 1000))
        local timer = inst.Mod and inst.Mod.timer
        if timer and type(timer.after) == "function" and type(rawget(_G, "ExecuteWithDelay")) == "function" then
            banner._timer = timer.after(ms, close)
        elseif type(rawget(_G, "ExecuteWithDelay")) == "function" then
            ExecuteWithDelay(ms, close)
        end
    end

    if not banner._closed then inst.owned[banner] = true end
    return banner
end

---------------------------------------------------------------------------------------------------
-- modal message
---------------------------------------------------------------------------------------------------

local function createMessage(inst, title, text, buttons, fn, opts)
    opts = type(opts) == "table" and opts or {}
    local msg = { _inst = inst, _closed = false, _chosen = false, _buttonKeys = {} }
    local list = M.normalizeButtons(buttons)

    local function close()
        if msg._closed then return end
        msg._closed = true
        for _, key in ipairs(msg._buttonKeys) do unregisterButton(inst, key) end
        msg._buttonKeys = {}
        if msg._inputHeld then msg._inputHeld(); msg._inputHeld = false end
        if msg._pauseHeld then msg._pauseHeld(); msg._pauseHeld = false end
        if valid(msg._host) then
            pcall(function() msg._host:RemoveFromViewport() end)
            pcall(function() msg._host:RemoveFromParent() end)
        end
        msg._host, msg._tree, msg._root = nil, nil, nil
        inst.owned[msg] = nil
    end

    function msg:close() close() end
    function msg:isOpen() return not msg._closed end

    local ok, err = pcall(function()
        local host, tree, root, herr = makeHost("PNDM_UIMessage")
        if not host then error(herr) end
        msg._host, msg._tree, msg._root = host, tree, root

        local dim = mk("Border", tree)
        dim:SetBrushColor({ R = 0.01, G = 0.0, B = 0.02, A = 0.68 })
        local dslot = root:AddChildToCanvas(dim)
        dslot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
        dslot:SetOffsets(margin(0, 0, 0, 0))

        local box = mk("Border", tree)
        box:SetBrushColor({ R = 0.02, G = 0.006, B = 0.03, A = 0.98 })
        box:SetPadding(margin(24, 20, 24, 20))
        local bslot = root:AddChildToCanvas(box)
        bslot:SetAnchors({ Minimum = { X = 0.5, Y = 0.5 }, Maximum = { X = 0.5, Y = 0.5 } })
        bslot:SetAlignment({ X = 0.5, Y = 0.5 })
        bslot:SetPosition({ X = 0, Y = 0 })
        bslot:SetAutoSize(true)

        local vb = mk("VerticalBox", tree)
        box:SetContent(vb)
        if title ~= nil and tostring(title) ~= "" then
            addV(vb, makeText(tree, tostring(title), 30, WHITE), 12)
        end
        if text ~= nil and tostring(text) ~= "" then
            addV(vb, makeText(tree, tostring(text), 23, LIGHT, { wrap = true, minWidth = 360 }), 18)
        end
        local btnBox = mk(opts.vertical and "VerticalBox" or "HorizontalBox", tree)
        local btnW = opts.vertical and 320 or 150
        for i, b in ipairs(list) do
            local function choose()
                if msg._closed or msg._chosen then return end
                msg._chosen = true
                if type(fn) == "function" then
                    local okc, cerr = pcall(fn, b.label, i, b.value)
                    if not okc then inst:warn("message", "message callback failed: %s", tostring(cerr)) end
                end
                close()
            end
            local nb, key = makeNavButton(inst, host, b.label, btnW, 48, choose)
            if key then msg._buttonKeys[#msg._buttonKeys + 1] = key end
            if opts.vertical then
                if nb then addV(btnBox, nb, 8, false, HA_CENTER) else addV(btnBox, makeText(tree, "[ " .. b.label .. " ]", 21, WHITE), 8, false, HA_CENTER) end
            else
                if nb then addH(btnBox, nb, 10) else addH(btnBox, makeText(tree, "[ " .. b.label .. " ]", 21, WHITE), 10) end
            end
        end
        addV(vb, btnBox, 0, false, HA_CENTER)

        if not addToViewport(host, finite(opts.z, 20000)) then error("AddToViewport failed") end
        pcall(function() host:SetVisibility(VIS_SELFHITINVIS) end)
        if opts.input ~= false then msg._inputHeld = holdInput(inst, host) end
        if opts.pause ~= false then msg._pauseHeld = holdPause(inst) end
    end)
    if not ok then
        inst:warn("build_message", "Mod.ui.message could not be built: %s", tostring(err))
        close()
    end

    if not msg._closed then inst.owned[msg] = true end
    return msg
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------

function M.forMod(m, api, Mod)
    local inst = { mod = m, id = m.id, api = api, Mod = Mod, warned = {}, buttons = {}, owned = {}, sub = nil }

    function inst:warn(key, fmt, ...)
        if self.warned[key] then return end
        self.warned[key] = true
        local logger = self.Mod and self.Mod.log
        if logger and type(logger.warn) == "function" then
            local ok = pcall(logger.warn, fmt, ...)
            if ok then return end
        end
        local ok, s = pcall(string.format, tostring(fmt), ...)
        log.modWarn(self.id, "%s", ok and s or tostring(fmt))
    end

    local U = {}
    local function enabled() return inst.mod.enabled ~= false end

    -- Mod.ui.panel{ title=, x=, y=, width=, height=, hidden=, pause=, input=, z= } -> panel object
    function U.panel(opts)
        local p = createPanel(inst, opts)
        if not enabled() then p:destroy() end
        return p
    end

    -- Title entries are registered through the title menu's injected adapter. The title menu
    -- owns widget construction and dispatch; callbacks are protected at that boundary.
    U.title = {}
    local function addTitleEntry(kind, opts)
        if not enabled() then return false, "mod disabled" end
        local entry, err = M.normalizeTitleEntry(kind, opts)
        if not entry then inst:warn("title_entry", "Mod.ui.title registration rejected: %s", tostring(err)); return false, err end
        entry.modId = inst.id
        local lang = inst.Mod and inst.Mod.lang
        local function localize(value)
            if value == nil then return nil end
            if lang and type(lang.t) == "function" then
                local okText, result = pcall(lang.t, value)
                if okText and result ~= nil then return tostring(result) end
            end
            return tostring(value)
        end
        entry.text, entry.title = localize(entry.text), localize(entry.title)
        if kind == "screen" then
            local build = entry.build
            entry.onClick = function()
                if not enabled() then return end
                local panel = U.panel({ title = entry.title })
                panel:button("Back", function() panel:destroy() end)
                local okBuild, buildErr = pcall(build, panel)
                if not okBuild then
                    inst:warn("title_screen_build", "title screen '%s' failed: %s", entry.title, tostring(buildErr))
                    panel:destroy()
                end
            end
        else
            local callback = entry.onClick
            entry.onClick = function()
                if enabled() then callback() end
            end
        end
        -- onTitleScreen may run again for a replacement title widget. Reuse an existing
        -- registration with the same mod, kind, displayed label and order instead of duplicating it.
        for _, record in ipairs(inst.titleEntries or {}) do
            if record.active and record.entry.kind == entry.kind and record.entry.order == entry.order
                and (record.entry.kind == "screen" and record.entry.title == entry.title
                    or record.entry.kind == "button" and record.entry.text == entry.text) then
                -- keep the registration (and its place in the list) but use the newest callback
                record.entry.onClick = entry.onClick
                refreshTitleAdapter()
                return true, record.handle
            end
        end
        inst.titleEntries = inst.titleEntries or {}
        local record = { entry = entry, mod = inst.mod, active = true }
        local handle = { active = true }
        function handle:off()
            if not self.active then return false end
            self.active, record.active = false, false
            removeTitleRecord(record)
            local ok, err = refreshTitleAdapter()
            if not ok then ownership.failed(inst.mod, "title registration", err); return false, err end
            return true
        end
        function handle:isActive() return self.active end
        record.handle = handle
        inst.titleEntries[#inst.titleEntries + 1] = record
        titleRegistrations[#titleRegistrations + 1] = record
        ownership.defer(m, "title registration", function()
            if not record.active then return end
            record.active, handle.active = false, false
            removeTitleRecord(record)
            return refreshTitleAdapter()
        end)
        refreshTitleAdapter()
        return true, handle
    end
    function U.title.addButton(opts) return addTitleEntry("button", opts) end
    function U.title.addScreen(opts) return addTitleEntry("screen", opts) end
    function U.title.getWidget() return enabled() and M.getTitleWidget() or nil end

    function U.title.customize(opts)
        if not enabled() then return false, "mod disabled" end
        if type(opts) ~= "table" then return false, "customize expects an options table" end
        if opts.overlay ~= nil and type(opts.overlay) ~= "function" then
            return false, "overlay must be a function"
        end
        if opts.onShow ~= nil and type(opts.onShow) ~= "function" then
            return false, "onShow must be a function"
        end
        if opts.onHide ~= nil and type(opts.onHide) ~= "function" then
            return false, "onHide must be a function"
        end
        if opts.hideButtons ~= nil and type(opts.hideButtons) ~= "table" then
            return false, "hideButtons must be an array of button property names"
        end

        local rec = { active = true, mod = m, opts = opts, undo = {} }
        local handle = { active = true }

        local function cleanupCustom()
            local errors = {}
            for i = #rec.undo, 1, -1 do
                local fn = rec.undo[i]
                rec.undo[i] = nil
                local ok, err = ownership.run(fn)
                if not ok then errors[#errors + 1] = err end
            end
            if opts.onHide then pcall(opts.onHide) end
            if #errors > 0 then return false, table.concat(errors, "; ") end
            return true
        end

        function rec.apply(widget)
            if not rec.active or not enabled() or not valid(widget) then return end
            if rec.appliedWidget == widget then return end
            cleanupCustom()
            rec.appliedWidget = widget

            if type(opts.background) == "string" and opts.background ~= "" then
                local bg = opts.background
                local lower = bg:lower()
                local isVideo = lower:match("%.mp4$") or lower:match("%.wmv$") or lower:match("%.mov$")
                    or lower:match("%.webm$") or lower:match("%.mkv$")
                if isVideo and inst.Mod and inst.Mod.media and type(inst.Mod.media.replace) == "function" then
                    local ok, _, err = pcall(inst.Mod.media.replace, "Title", bg)
                    if ok then
                        rec.undo[#rec.undo + 1] = function()
                            pcall(inst.Mod.media.restore, "Title")
                        end
                    else
                        inst:warn("title_custom_bg", "title background video failed: %s", tostring(err))
                    end
                elseif inst.Mod and inst.Mod.assets and type(inst.Mod.assets.texture) == "function" then
                    local tex, terr = inst.Mod.assets.texture(bg)
                    if valid(tex) then
                        local okTree, tree = pcall(function() return widget.WidgetTree end)
                        local okRoot, root = pcall(function() return tree and tree.RootWidget end)
                        if okTree and okRoot and valid(tree) and valid(root) then
                            local imgClass = StaticFindObject and StaticFindObject("/Script/UMG.Image")
                            if imgClass and type(tree.ConstructWidget) == "function" then
                                local okImg, img = pcall(function() return tree:ConstructWidget(imgClass, "PNDM_CustomTitleBG") end)
                                if okImg and valid(img) then
                                    pcall(function() img:SetBrushFromTexture(tex, false) end)
                                    local okSlot, slot = pcall(function() return root:AddChildToCanvas(img) end)
                                    if okSlot and valid(slot) then
                                        pcall(function()
                                            slot:SetAnchors({ Minimum = { X = 0, Y = 0 }, Maximum = { X = 1, Y = 1 } })
                                            slot:SetOffsets({ Left = 0, Top = 0, Right = 0, Bottom = 0 })
                                            slot:SetZOrder(0)
                                        end)
                                    end
                                    rec.undo[#rec.undo + 1] = function()
                                        if valid(img) then pcall(function() img:RemoveFromParent() end) end
                                    end
                                end
                            end
                        end
                    else
                        inst:warn("title_custom_bg", "title background image failed: %s", tostring(terr))
                    end
                end
            end

            if type(opts.music) == "string" and opts.music ~= ""
                and inst.Mod and inst.Mod.audio and type(inst.Mod.audio.playFile) == "function" then
                local okAud, snd = pcall(inst.Mod.audio.playFile, opts.music, { bus = "music", loop = true })
                if okAud and snd then
                    rec.undo[#rec.undo + 1] = function()
                        if valid(snd) and type(snd.Stop) == "function" then pcall(function() snd:Stop() end) end
                    end
                end
            end

            if type(opts.versionText) == "string" then
                local okVer, verWidget = pcall(function() return widget.Version end)
                if okVer and valid(verWidget) then
                    local okOld, oldText = pcall(function() return verWidget:GetText():ToString() end)
                    local FText = rawget(_G, "FText")
                    local txt = (type(FText) == "function") and FText(opts.versionText) or opts.versionText
                    pcall(function() verWidget:SetText(txt) end)
                    if okOld and type(oldText) == "string" then
                        rec.undo[#rec.undo + 1] = function()
                            if valid(verWidget) then
                                local t = (type(FText) == "function") and FText(oldText) or oldText
                                pcall(function() verWidget:SetText(t) end)
                            end
                        end
                    end
                end
            end

            if type(opts.hideButtons) == "table" then
                for _, propName in ipairs(opts.hideButtons) do
                    if type(propName) == "string" and propName ~= "" then
                        local okBtn, btn = pcall(function() return widget[propName] end)
                        if okBtn and valid(btn) then
                            local okVis, prevVis = pcall(function() return btn:GetVisibility() end)
                            pcall(function() btn:SetVisibility(2) end) -- ESlateVisibility::Collapsed
                            rec.undo[#rec.undo + 1] = function()
                                if valid(btn) then
                                    pcall(function() btn:SetVisibility(okVis and prevVis or 0) end)
                                end
                            end
                        end
                    end
                end
            end

            if opts.overlay then
                local panel = U.panel({ title = opts.title or (inst.mod.name or inst.id), z = opts.z or 55 })
                rec.undo[#rec.undo + 1] = function()
                    if panel and not panel:isDestroyed() then panel:destroy() end
                end
                local okOv, ovErr = pcall(opts.overlay, panel, widget)
                if not okOv then
                    inst:warn("title_custom_overlay", "title overlay failed: %s", tostring(ovErr))
                end
            end

            if opts.onShow then
                local okSh, shErr = pcall(opts.onShow, widget)
                if not okSh then
                    inst:warn("title_custom_onShow", "title onShow failed: %s", tostring(shErr))
                end
            end
        end

        function handle:off()
            if not self.active then return false end
            self.active, rec.active = false, false
            for i = #titleCustomizations, 1, -1 do
                if titleCustomizations[i] == rec then table.remove(titleCustomizations, i) end
            end
            for i = #(inst.titleCustomizations or {}), 1, -1 do
                if inst.titleCustomizations[i] == rec then table.remove(inst.titleCustomizations, i) end
            end
            local ok, err = cleanupCustom()
            if not ok then ownership.failed(inst.mod, "title customization", err); return false, err end
            return true
        end

        function handle:isActive() return self.active end
        rec.handle = handle
        inst.titleCustomizations = inst.titleCustomizations or {}
        inst.titleCustomizations[#inst.titleCustomizations + 1] = rec
        titleCustomizations[#titleCustomizations + 1] = rec

        ownership.defer(m, "title customization", function()
            if handle.active then return handle:off() end
        end)

        local w = M.getTitleWidget()
        if w then rec.apply(w) end
        return true, handle
    end

    function U.title.restore()
        local count = 0
        for i = #(inst.titleCustomizations or {}), 1, -1 do
            local h = inst.titleCustomizations[i].handle
            if h.active and h:off() then count = count + 1 end
        end
        return true, count
    end

    -- Mod.ui.subtitle(text, seconds=4): bottom-centre subtitle, replaced by the next call.
    function U.subtitle(text, seconds)
        if not enabled() then return false end
        text = tostring(text or "")
        if text == "" then return false end
        if #text > 500 then text = text:sub(1, 497) .. "..." end
        local secs = M.clampSeconds(seconds, 4)
        local sub = inst.sub
        if sub and not valid(sub.host) then destroySubtitle(inst); sub = nil end
        if sub then
            local okv, inVp = pcall(function() return sub.host:IsInViewport() end)
            if okv and not inVp then addToViewport(sub.host, 9998) end
        end
        if not sub then
            local ok, s, err = pcall(buildSubtitle, inst)
            if not ok then sub, err = nil, s else sub = inst.sub or s end
            if not sub then
                inst:warn("subtitle", "Mod.ui.subtitle unavailable: %s", tostring(err))
                return false
            end
        end
        if sub.timer and sub.timer.cancel then pcall(sub.timer.cancel, sub.timer) end
        setText(sub.label, text)
        pcall(function() sub.border:SetVisibility(VIS_VISIBLE) end)
        pcall(function() if valid(sub.host) then sub.host:SetVisibility(VIS_HITINVIS) end end)
        sub.token = (sub.token or 0) + 1
        local token = sub.token
        local function hide()
            if not inst.sub or inst.sub.token ~= token then return end
            pcall(function() if valid(sub.border) then sub.border:SetVisibility(VIS_COLLAPSED) end end)
        end
        local ms = math.max(50, math.floor(secs * 1000))
        local timer = Mod and Mod.timer
        if timer and type(timer.after) == "function" then
            sub.timer = timer.after(ms, hide)
        else
            local d = rawget(_G, "ExecuteWithDelay")
            if type(d) == "function" then d(ms, hide) end
        end
        return true
    end

    -- Mod.ui.confirmSpend{ cost, title?, text?, onConfirm(cost)?, onCancel(reason)? } (1.4.0): asks "spend N coins?",
    -- re-checks the balance when Confirm is clicked (it may have changed), then deducts the cost and calls
    -- onConfirm.  Returns true, modalHandle when the prompt was shown, otherwise false, err (also reported to onCancel).
    function U.confirmSpend(opts)
        if type(opts) ~= "table" then return false, "confirmSpend expects a table" end
        local cost = opts.cost
        if type(cost) ~= "number" or cost ~= cost or cost < 0 or cost ~= math.floor(cost) then
            return false, "cost must be a whole number >= 0"
        end
        local function cancel(reason) if type(opts.onCancel) == "function" then pcall(opts.onCancel, reason) end end
        local player = inst.Mod and inst.Mod.game and inst.Mod.game.player
        if not (player and player.getCoins and player.addCoins) then return false, "coins API unavailable" end
        local balance = player.getCoins()
        if type(balance) ~= "number" then return false, "coins unavailable (game not ready)" end
        if balance < cost then cancel("not enough coins"); return false, "not enough coins" end
        local title = opts.title or "Confirm"
        local text = opts.text or string.format("Spend %d coins?", cost)
        local confirmLabel = opts.confirmLabel or "Confirm"
        local cancelLabel = opts.cancelLabel or "Cancel"
        local handle = U.message(title, text, { confirmLabel, cancelLabel }, function(_, index)
            if index ~= 1 then cancel("cancelled"); return end
            local now = player.getCoins()
            if type(now) ~= "number" or now < cost then cancel("not enough coins"); return end
            local ok, err = player.addCoins(-cost)
            if not ok then cancel(tostring(err)); return end
            if type(opts.onConfirm) == "function" then pcall(opts.onConfirm, cost) end
        end, { pause = opts.pause ~= false, input = opts.input ~= false, z = opts.z })
        return true, handle
    end

    -- Mod.ui.spendPrompt(opts): alias/enhanced form of confirmSpend returning true, modalHandle or false, err.
    function U.spendPrompt(opts)
        return U.confirmSpend(opts)
    end

    -- Mod.ui.banner(opts_or_text, seconds?): top-centre non-blocking banner with auto-hide.
    function U.banner(opts, seconds)
        if not enabled() then
            local closed = { _closed = true }
            function closed:close() end
            function closed:hide() end
            function closed:isOpen() return false end
            function closed:isVisible() return false end
            return closed
        end
        if type(opts) ~= "table" then
            opts = { text = tostring(opts or ""), seconds = seconds }
        elseif seconds ~= nil and opts.seconds == nil then
            opts = { title = opts.title, text = opts.text, seconds = seconds, zOrder = opts.zOrder, z = opts.z, y = opts.y,
                titleColor = opts.titleColor, textColor = opts.textColor, backgroundColor = opts.backgroundColor }
        end
        return createBanner(inst, opts)
    end

    -- Mod.ui.confirm(opts_or_title, text?, onConfirm?, onCancel?): two-button confirmation modal.
    function U.confirm(optsOrTitle, text, onConfirm, onCancel)
        if not enabled() then
            local closed = { _closed = true }
            function closed:close() end
            function closed:isOpen() return false end
            return closed
        end
        local opts
        if type(optsOrTitle) == "table" then
            opts = optsOrTitle
        else
            opts = { title = optsOrTitle, text = text, onConfirm = onConfirm, onCancel = onCancel }
        end
        local title = opts.title or "Confirm"
        local body = opts.text or ""
        local confirmLabel = opts.confirmLabel or "Confirm"
        local cancelLabel = opts.cancelLabel or "Cancel"
        return createMessage(inst, title, body, { confirmLabel, cancelLabel }, function(_, index)
            if index == 1 then
                if type(opts.onConfirm) == "function" then pcall(opts.onConfirm) end
            else
                if type(opts.onCancel) == "function" then pcall(opts.onCancel, "cancelled") end
            end
        end, { pause = opts.pause ~= false, input = opts.input ~= false, z = opts.z })
    end

    -- Mod.ui.choiceModal(opts): modal dialog with a list of choices (vertical layout).
    function U.choiceModal(opts)
        if not enabled() then
            local closed = { _closed = true }
            function closed:close() end
            function closed:isOpen() return false end
            return closed
        end
        opts = type(opts) == "table" and opts or {}
        local choices = type(opts.choices) == "table" and opts.choices or {}
        local buttons = {}
        for i, c in ipairs(choices) do buttons[i] = c end
        local cancelIdx = nil
        if type(opts.cancelLabel) == "string" and opts.cancelLabel ~= "" then
            buttons[#buttons + 1] = { label = opts.cancelLabel, value = "__cancel__" }
            cancelIdx = #buttons
        elseif opts.cancel == true then
            buttons[#buttons + 1] = { label = "Cancel", value = "__cancel__" }
            cancelIdx = #buttons
        end
        local onSelect = opts.onSelect or opts.onChoice
        return createMessage(inst, opts.title or "Choose", opts.text or "", buttons, function(label, index, value)
            if cancelIdx and index == cancelIdx then
                if type(opts.onCancel) == "function" then pcall(opts.onCancel, "cancelled") end
                return
            end
            if type(onSelect) == "function" then pcall(onSelect, label, index, value) end
        end, { pause = opts.pause ~= false, input = opts.input ~= false, vertical = true, z = opts.z })
    end

    -- Mod.ui.settingsPanel(opts_or_path): builds a panel from a JSON settings spec (mod.json or custom JSON).
    function U.settingsPanel(opts)
        if type(opts) == "string" then opts = { path = opts } end
        opts = type(opts) == "table" and opts or {}

        local rawSpec = opts.json or opts.settings
        if rawSpec == nil then
            local relPath = opts.path or "mod.json"
            if type(relPath) ~= "string" or relPath == "" or relPath:find("%.%.") then
                return nil, "invalid settings path"
            end
            local fs = inst.api and inst.api.fs
            if not (fs and type(fs.read) == "function") then
                return nil, "filesystem unavailable to read " .. relPath
            end
            local fullPath = relPath
            if not relPath:match("^[/\\]") and not relPath:match("^%a:[/\\]") then
                fullPath = (inst.mod.dir or "") .. relPath
            end
            local content, rerr = fs.read(fullPath)
            if not content then return nil, "cannot read " .. relPath .. ": " .. tostring(rerr) end
            rawSpec = content
        end

        local initialValues = {}
        if type(opts.values) == "table" then
            for k, v in pairs(opts.values) do initialValues[k] = v end
        end
        local cfg = inst.Mod and inst.Mod.config
        if opts.useConfig ~= false and cfg and type(cfg.get) == "function" then
            local parsedPreview = M.parseSettingsSpec(rawSpec)
            if parsedPreview then
                for _, def in ipairs(parsedPreview.defs) do
                    if initialValues[def.key] == nil then
                        local okG, v = pcall(cfg.get, def.key)
                        if okG and v ~= nil then initialValues[def.key] = v end
                    end
                end
            end
        end

        local spec, perr = M.parseSettingsSpec(rawSpec, initialValues)
        if not spec then
            inst:warn("settings_panel", "Mod.ui.settingsPanel failed: %s", tostring(perr))
            return nil, perr
        end

        local values = spec.values
        local panel = U.panel({
            title = opts.title or spec.title or ((inst.mod.name or inst.id) .. " Settings"),
            x = opts.x, y = opts.y, width = opts.width, height = opts.height,
            hidden = opts.hidden, visible = opts.visible,
            input = opts.input, pause = opts.pause, z = opts.z,
        })

        local function applyChange(def, newVal)
            local okC, coerced, cerr = settingsMod.coerce(def, newVal)
            if not okC then return false, cerr end
            values[def.key] = coerced
            if opts.persist ~= false and cfg and type(cfg.set) == "function" then
                pcall(cfg.set, def.key, coerced)
            end
            if type(opts.onChange) == "function" then
                local okCb, cbErr = pcall(opts.onChange, def.key, coerced, values)
                if not okCb then inst:warn("settings_onChange", "settingsPanel onChange failed: %s", tostring(cbErr)) end
            end
            return true, coerced
        end

        local function rebuildRows()
            local st = panel._state
            if st.destroyed then return end
            st.rows = {}
            st.nextId = 1
            for _, def in ipairs(spec.defs) do
                local cur = values[def.key]
                if def.type == "bool" then
                    panel:checkbox(def.label, cur == true, function(v) applyChange(def, v) end)
                elseif def.type == "number" then
                    panel:slider(def.label, def.min or 0, def.max or 100, cur, function(v) applyChange(def, v) end, def.step)
                elseif def.type == "choice" then
                    panel:button(def.label .. ": " .. tostring(cur), function()
                        local idx = 1
                        for i, c in ipairs(def.choices) do
                            if c == values[def.key] then idx = i; break end
                        end
                        local nextChoice = def.choices[(idx % #def.choices) + 1]
                        applyChange(def, nextChoice)
                        rebuildRows()
                    end)
                else
                    panel:text(def.label .. ": " .. tostring(cur))
                end
            end
            if opts.showReset ~= false and #spec.defs > 0 then
                panel:button("Reset Defaults", function()
                    panel:resetDefaults()
                end)
            end
            if opts.showClose ~= false then
                panel:button("Close", function()
                    panel:destroy()
                end)
            end
        end

        function panel:getValues()
            local copy = {}
            for k, v in pairs(values) do copy[k] = v end
            return copy
        end

        function panel:setValue(key, val)
            for _, def in ipairs(spec.defs) do
                if def.key == key then
                    local ok, res = applyChange(def, val)
                    if ok then rebuildRows() end
                    return ok, res
                end
            end
            return false, "unknown setting key: " .. tostring(key)
        end

        function panel:resetDefaults()
            for _, def in ipairs(spec.defs) do
                applyChange(def, def.default)
            end
            if type(opts.onReset) == "function" then
                pcall(opts.onReset, values)
            end
            rebuildRows()
            return true
        end

        rebuildRows()
        return panel
    end

    -- Mod.ui.message(title, text, buttons, fn, opts?): modal message; fn(label, index, value) runs on click.
    -- message(title, text, fn) is accepted as a shortcut for a single OK button.
    function U.message(title, text, buttons, fn, opts)
        if not enabled() then
            local closed = { _closed = true }
            function closed:close() end
            function closed:isOpen() return false end
            return closed
        end
        if type(buttons) == "function" and fn == nil then buttons, fn = nil, buttons end
        return createMessage(inst, title, text, buttons, fn, opts)
    end

    function U.closeAll()
        for i = #(inst.titleEntries or {}), 1, -1 do
            local handle = inst.titleEntries[i].handle
            if handle.active then handle:off() end
        end
        inst.titleEntries = {}
        for obj in pairs(inst.owned) do
            if obj and type(obj.destroy) == "function" then pcall(obj.destroy, obj) end
            if obj and not obj.destroy and type(obj.close) == "function" then pcall(obj.close, obj) end
        end
        inst.owned = {}
        destroySubtitle(inst)
    end

    m.cleanups = type(m.cleanups) == "table" and m.cleanups or {}
    m.cleanups[#m.cleanups + 1] = U.closeAll

    return U
end

M.PATHS = PATHS
return M
