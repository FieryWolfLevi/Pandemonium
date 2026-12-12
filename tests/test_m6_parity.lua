-- M6 native-host parity checklist.
--
-- Run from `cargo test -p pndm-lua` through tests/compat.rs, which installs an
-- in-memory backend and includes this file with LuaHost::run_script.  The
-- objects/paths below mirror the calls made by
-- loader/PandemoniumLoader/Scripts.
--
-- Every method is exercised twice: through the colon form (the receiver is
-- passed explicitly, exactly like `obj:Method(...)`) and through the dot form
-- (`obj.Method(obj, ...)` / `obj.Method(...)` for a static UFunction).

local checks = 0
local function check(name, function_)
    local ok, err = pcall(function_)
    if not ok then
        error("parity: " .. name .. ": " .. tostring(err), 0)
    end
    checks = checks + 1
end
local function eq(actual, expected, message)
    if actual ~= expected then
        error(
            (message or "values differ") .. ": expected " .. tostring(expected) ..
            ", got " .. tostring(actual),
            2
        )
    end
end
local function is_object(value)
    return type(value) == "userdata" and value:IsValid()
end

local PATH = "/Game/Test/DA_Test.DA_Test"
local CLASS_PATH = "/Script/Test.TestObject"

-- ---------------------------------------------------------------------------
-- Globals
-- ---------------------------------------------------------------------------
check("StaticFindObject", function()
    local object = StaticFindObject(PATH)
    assert(is_object(object))
    assert(StaticFindObject("/missing") == nil)
    assert(StaticFindObject(CLASS_PATH):GetAddress() ~= 0)
end)

check("FindFirstOf / FindAllOf / FindObject", function()
    local first = FindFirstOf("TestObject")
    assert(is_object(first))
    assert(first:GetAddress() == 0x20)
    assert(FindFirstOf("NoSuchClass") == nil)

    local all = FindAllOf("TestObject")
    eq(#all, 1)
    assert(all[1]:GetAddress() == 0x20)
    eq(#FindAllOf("NoSuchClass"), 0)

    assert(FindObject(PATH):GetAddress() == 0x20)
    assert(FindObject(first:GetClass(), "TestObject"):GetAddress() == 0x20)
    assert(FindObject(nil, "TestObject") ~= nil)
    assert(FindObject("/missing") == nil)
end)

check("LoadAsset + StaticConstructObject", function()
    assert(LoadAsset(PATH):GetAddress() == 0x20)
    assert(LoadAsset("/missing") == nil)

    local class = FindFirstOf("TestObject"):GetClass()
    local outer = FindFirstOf("TestObject"):GetOuter()
    local built = StaticConstructObject(class, outer, FName("PNDM_Parity"))
    assert(built and built:GetAddress() == 0x1000)

    local built2 = StaticConstructObject(
        class, outer, FName("PNDM_Parity2"), 0, 0, false, false, nil)
    assert(built2 and built2:GetAddress() == 0x1000)
end)

check("FName / FText / string ToString", function()
    eq(FName("alpha"):ToString(), "alpha")
    eq(FName("alpha").ToString(FName("alpha")), "alpha")
    eq(FText("bravo"):ToString(), "bravo")
    eq(FText("bravo").ToString(FText("bravo")), "bravo")
    eq(("charlie"):ToString(), "charlie")
    eq(("charlie").ToString("charlie"), "charlie")
end)

check("CreateInvalidObject", function()
    local bad = CreateInvalidObject()
    assert(not bad:IsValid())
    assert(bad:GetFullName() == nil)
    assert(bad.Missing == nil)
end)

-- ---------------------------------------------------------------------------
-- UObject metadata, properties and UFUNCTIONs
-- ---------------------------------------------------------------------------
local object = StaticFindObject(PATH)
local other = FindFirstOf("WidgetChild")
local cdo = StaticFindObject("/Script/Test.Default__TestLibrary")

check("IsValid parity for objects, null object properties and structs", function()
    assert(object:IsValid())
    assert(object.IsValid(object))
    -- A nullptr ObjectProperty becomes Lua nil, never a "live" handle.
    local nullref = object.NullRef
    assert(nullref == nil)
    assert(not (nullref and nullref:IsValid()))
    -- A live struct reference is valid.
    local structure = object.Struct
    assert(structure:IsValid())
    assert(structure.IsValid(structure))
end)

check("UObject metadata built-ins (colon and dot)", function()
    assert(object:IsValid())
    assert(object.IsValid(object))
    assert(object:GetAddress() == 0x20)
    assert(object.GetAddress(object) == 0x20)
    eq(object:GetFullName(), "TestObject /Game/Test/DA_Test.DA_Test")
    eq(object.GetFullName(object), "TestObject /Game/Test/DA_Test.DA_Test")
    eq(object:GetFName():ToString(), "TestObject")
    eq(object.GetFName(object).ToString(object:GetFName()), "TestObject")
    eq(object:GetName(), "TestObject")
    eq(object.GetName(object), "TestObject")
    eq(object:GetClass():GetFName():ToString(), "TestObject")
    eq(object.GetClass(object).GetFName(object:GetClass()):ToString(), "TestObject")
    eq(object:GetOuter():GetName(), "Package")
    eq(object.GetOuter(object):GetName(), "Package")
    eq(object:type(), "TestObject")
    eq(object.type(object), "TestObject")
    assert(object:IsA("TestObject"))
    assert(object.IsA(object, "Object"))
    assert(not object:IsA("NoSuchClass"))
    eq(object:get():GetAddress(), 0x20)
    eq(object.get(object):GetAddress(), 0x20)
    eq(tostring(object), "TestObject /Game/Test/DA_Test.DA_Test")
end)

check("object properties, nesting and writes", function()
    eq(object.Number, 3)
    eq(object["Number"], 3)
    object.Number = 8
    eq(object.Number, 8)

    eq(object.Label, "hello")
    eq(type(object.Text), "userdata")
    eq(object.Text:ToString(), "hi")

    local tree = object.WidgetTree
    assert(is_object(tree))
    local root = object.WidgetTree.RootWidget
    assert(is_object(root))
    eq(root.ChildrenCount, 7)
    eq(root:GetChildrenCount(), 7)
    eq(root.GetChildrenCount(root), 7)

    local child = root:GetChildAt(0)
    assert(is_object(child))
    assert(root.GetChildAt(root, 0):IsValid())
    eq(child:GetFName():ToString(), "WidgetChild")
    assert(child.Slot.Padding.Top == 1)
    assert(child.Slot.Padding.Bottom == 2)
    assert(object.Nested.Missing == nil)
end)

check("non-static UFUNCTION receives no receiver", function()
    eq(object:GetNumber(), 7)
    eq(object.GetNumber(object), 7)
    object:SetNumber(5)
    object.SetNumber(object, 6)
    object:SetOther(other)
    object.SetOther(object, other)
    eq(object:GetText():ToString(), "ufunction text")
    eq(object.GetText(object):ToString(), "ufunction text")
end)

check("static UFUNCTION on a CDO", function()
    eq(object:StaticNumber(), 11)
    eq(object.StaticNumber(object), 11)
    -- static called with a real first argument: the receiver is dropped but the
    -- argument object is kept.
    local made = cdo:Create(object)
    assert(is_object(made))
    assert(cdo.Create(object):IsValid())
    assert(cdo.Create(cdo, object):IsValid())
end)

-- ---------------------------------------------------------------------------
-- Contained values: TArray / TStruct / TMap
-- ---------------------------------------------------------------------------
check("TArray methods in colon and dot forms", function()
    local array = object.Array
    eq(array:GetArrayNum(), 3)
    eq(array.GetArrayNum(array), 3)
    eq(#array, 3)
    eq(array[1], "one")
    eq(array[2], 5)
    assert(array[3]:GetAddress() == 0x20)

    local seen = {}
    array:ForEach(function(index, value) seen[#seen + 1] = index end)
    eq(#seen, 3)
    eq(seen[1], 1)
    array.ForEach(array, function(index, value) seen[#seen + 1] = index end)
    eq(#seen, 6)

    array[2] = 9
    eq(array[2], 9)
    array:Add("four")
    eq(array:GetArrayNum(), 4)
    eq(array[4], "four")

    local copy = array:get()
    eq(copy:GetArrayNum(), 4)
    eq(copy.get(copy):GetArrayNum(), 4)
    eq(array[0], nil)
end)

check("TStruct fields and get()", function()
    local structure = object.Struct
    eq(structure.Field, "value")
    eq(structure.Power, 3)
    eq(structure.get(structure).Field, "value")
    structure.Power = 4
    eq(structure.Power, 4)
    eq(object.Struct.Power, 4)
    eq(structure.Missing, nil)
    assert(structure:IsValid())
    assert(structure.IsValid(structure))
    assert(structure:get():IsValid())
end)

check("TMap methods in colon and dot forms", function()
    local map = object.Map
    eq(map:GetArrayNum(), 1)
    eq(map.GetArrayNum(map), 1)
    eq(#map, 1)

    local found = map:Find("one")
    assert(found)
    eq(found:get(), 1)
    eq(map.Find(map, "one"):get(), 1)
    assert(map:Find("two") == nil)

    local entries = 0
    map:ForEach(function(key, value)
        entries = entries + 1
        eq(key:get(), "one")
        eq(value:get(), 1)
    end)
    map.ForEach(map, function(key, value) entries = entries + 1 end)
    eq(entries, 2)

    map:Add("two", 2)
    eq(map:GetArrayNum(), 2)
    eq(map:Find("two"):get(), 2)
end)

-- ---------------------------------------------------------------------------
-- Timers, hooks, key binds and notifications
-- ---------------------------------------------------------------------------
_G.parity_job = false
_G.parity_delay = false
_G.parity_loop = false
_G.parity_notified = nil

check("ExecuteInGameThread / ExecuteWithDelay / LoopAsync", function()
    local job = ExecuteInGameThread(function() _G.parity_job = true end)
    local delay = ExecuteWithDelay(25, function() _G.parity_delay = true end)
    local loop = LoopAsync(10, function() _G.parity_loop = true end)
    assert(type(job) == "number" and type(delay) == "number" and type(loop) == "number")
end)

check("RegisterHook pre/post with :get() and :set()", function()
    local pre, post = RegisterHook("/Script/Test.TestObject:DoThing",
        function(self, amount)
            eq(self:get():GetAddress(), 0x20)
            eq(self.get(self):GetAddress(), 0x20)
            eq(amount:get(), 5)
            amount:set(9)
        end,
        function(self, amount)
            eq(amount:get(), 9)
        end)
    assert(type(pre) == "number" and type(post) == "number")

    local only_post = select(2, RegisterHook("/Script/Test.TestObject:OtherThing", nil,
        function(self) end))
    assert(UnregisterHook(only_post) == true)
end)

check("RegisterKeyBind with names, codes and modifiers", function()
    local plain = RegisterKeyBind(Key.F9, function() end)
    local modified = RegisterKeyBind("F9", { ModifierKey.CONTROL }, function() end)
    assert(type(plain) == "number" and type(modified) == "number")
    assert(IsKeyBindRegistered(Key.F9))
    assert(IsKeyBindRegistered("F9"))
    assert(IsKeyBindRegistered(Key.F9, { ModifierKey.CONTROL }))
    assert(IsKeyBindRegistered("F9", { 0x11 }))
    assert(not IsKeyBindRegistered("F9", { ModifierKey.SHIFT }))
    UnregisterKeyBind(plain)
    UnregisterKeyBind(modified)
    assert(not IsKeyBindRegistered(Key.F9))
end)

check("NotifyOnNewObject / UnregisterNotify", function()
    local id = NotifyOnNewObject("/Script/Test.TestObject", function(obj)
        _G.parity_notified = obj
    end)
    assert(type(id) == "number")
    local spare = NotifyOnNewObject("/Script/Test.TestObject", function() end)
    assert(UnregisterNotify(spare) == true)
end)

-- ---------------------------------------------------------------------------
-- Title-menu / UMG UFUNCTION surface used by the loader.
-- Each name is called in colon form (receiver supplied explicitly) and, for a
-- representative subset, in dot form.  Arity is enforced by the Rust mock, so a
-- leaked receiver fails the call instead of being silently ignored.
-- ---------------------------------------------------------------------------
local function call_all(names, ...)
    for _, name in ipairs(names) do
        local method = object[name]
        assert(type(method) == "function", "missing UFunction " .. name)
        method(object, ...)
        checks = checks + 1
    end
end

check("zero-argument UFUNCTIONs", function()
    call_all({
        "GetNumber", "GetText", "GetChildrenCount",
        "GetZOrder", "GetOffsets", "GetAlignment", "GetDesiredSize",
        "GetVisibility", "GetScrollOffset", "GetAlcoholMax", "GetCoin",
        "GetCurrentGameLevel", "GetCurrentRoundIndex", "GetDifficulty",
        "GetHandLimit", "GetLP", "GetPlayerLevel", "IsInChallengeMode",
        "GetScreenResolution", "GetViewportScale", "GetCurrentLanguage",
        "IsInViewport", "HasKeyboardFocus", "IsHovered", "ClearChildren",
        "RemoveFromParent", "SwitchButtonStyle", "SwitchTextColorToDefault",
        "SetKeyboardFocus", "OnButtonUnhovered",
    })
end)

check("one-argument UFUNCTIONs", function()
    call_all({
        "SetText", "SetVisibility", "SetContent", "SetPadding",
        "SetBrushColor", "SetAnchors", "SetOffsets", "SetPosition",
        "SetSize", "SetAutoSize", "SetZOrder", "SetAlignment",
        "SetHorizontalAlignment", "SetVerticalAlignment", "SetWidthOverride",
        "SetHeightOverride", "SetFont", "SetColorAndOpacity",
        "SetAutoWrapText", "SetJustification", "SetShadowOffset",
        "SetShadowColorAndOpacity", "SetMinDesiredWidth", "SetRenderScale",
        "SetRenderTransformPivot", "SetRenderOpacity", "SetIsEnabled",
        "SetAnchorsInViewport", "SetDesiredSizeInViewport", "AddChild",
        "AddChildToCanvas", "AddChildToVerticalBox", "AddChildToHorizontalBox",
        "AddChildToOverlay", "AddCoin", "AddCurrentSkillItem",
        "IsDrinkUnlocked", "SetCoin", "UnlockDrink", "SetOther", "SetNumber",
        "DisableInput", "EnableInput", "AddToViewport", "PreConstruct",
        "SetAllowAllMenuInput", "IsInputKeyDown", "GetChildAt",
    }, 1)
end)

check("multi-argument UFUNCTIONs", function()
    call_all({ "SetHeading" }, FText("MODS"), FText(""))
    call_all({ "SetBrushFromTexture" }, 1, false)
    call_all({ "SetPositionInViewport" }, 1, false)
end)

-- ---------------------------------------------------------------------------
-- Title-menu shape: WidgetTree -> RootWidget -> panel children -> Slot
-- ---------------------------------------------------------------------------
check("title widget tree shape", function()
    local title = StaticFindObject(PATH)
    local tree = title.WidgetTree
    local root = tree and tree.RootWidget
    assert(is_object(root))
    assert(root:GetChildrenCount() > 5)
    local first = root:GetChildAt(0)
    assert(is_object(first))
    assert(first.Slot:GetZOrder() == 1)
    first.Slot:SetZOrder(first.Slot:GetZOrder() + 1)
    local offsets = first.Slot:GetOffsets()
    eq(offsets.Left, 1)
    eq(offsets.Top, 2)
    eq(first.Slot:GetAlignment().Y, 0.5)
    eq(first.Slot.Padding.Top, 1)
end)

check("title-menu button copy and styling surface", function()
    local template = StaticFindObject("/Game/Test/ButtonTemplate.ButtonTemplate")
    assert(is_object(template))
    local WBL = StaticFindObject("/Script/UMG.Default__WidgetBlueprintLibrary")
    assert(is_object(WBL))

    -- WidgetBlueprintLibrary:Create with a nil owner: the static receiver is
    -- dropped and the three declared arguments are forwarded (the mock enforces
    -- the arity).
    local button = WBL:Create(object, template:GetClass(), nil)
    assert(is_object(button))

    -- Struct-to-struct copy: the live source userdata is passed by reference so
    -- the nested FName "None" keeps its raw (0, 0) identity.
    button['Button Style'] = template['Button Style']
    local style = button['Button Style']
    eq(style.Normal.ResourceName, "None")
    eq(style.Normal.TintColor.R, 0.1)
    eq(style.Normal.Margin.Top, 2)
    eq(style.Hovered.ResourceName, "Hovered")

    -- Plain bool and linear-colour properties.
    button.bUseTextColor = template.bUseTextColor
    eq(button.bUseTextColor, true)
    button.TextDefaultColor = template.TextDefaultColor
    eq(button.TextDefaultColor.R, 1.0)
    eq(button.TextDefaultColor.G, 0.5)
    button.TextNavigatedColor = template.TextNavigatedColor
    eq(button.TextNavigatedColor.B, 1.0)

    -- Width/height overrides and the font size.
    button['In Width Override'] = template['In Width Override']
    eq(button['In Width Override'], 362.5)
    button['In Height Override'] = template['In Height Override']
    eq(button['In Height Override'], 64.0)
    button.FontSize = template.FontSize
    eq(button.FontSize, 26)

    -- Text setting, preconstruction and adding to a box slot.
    button:PreConstruct(false)
    button:SetText(FText("Mods"))
    local slot = object:AddChildToVerticalBox(button)
    assert(slot == nil or type(slot) == "userdata")

    -- Partial table-to-struct assignment still uses the table path, including
    -- a nested FName "None".
    button['Button Style'] = {
        Normal = { ResourceName = "None" },
        Hovered = {},
        Pressed = {},
        Disabled = {},
    }
    eq(button['Button Style'].Normal.ResourceName, "None")
end)

print("m6 parity checklist: " .. checks .. " groups passed")
