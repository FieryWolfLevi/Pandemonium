-- api.text: pure validation + a fake engine that mimics the live TArray/TMap/TStruct userdata.
local test, eq, truthy, falsy, contains = T.test, T.eq, T.truthy, T.falsy, T.contains

local LANGS = require("api.text").LANGUAGES

local function langRow(en, overrides)
    local row = {}
    for _, code in ipairs(LANGS) do row[code] = code == "en" and en or (en .. "[" .. code .. "]") end
    -- false means "this language is missing" (rowText falls back to en)
    for code, value in pairs(overrides or {}) do row[code] = value == false and "" or value end
    return row
end

---------------------------------------------------------------------------------------------------
-- fake engine values
---------------------------------------------------------------------------------------------------
local function param(value)
    return setmetatable({ get = function() return value end }, {
        __tostring = function() return "RemoteUnrealParam" end,
    })
end

local function fname(name)
    return setmetatable({ __fname = true, name = name }, {
        __index = {
            ToString = function(self) return self.name end,
            GetName = function(self) return self.name end,
        },
        __tostring = function(self) return self.name end,
    })
end

local function keyEqual(a, b)
    if type(a) == "table" and a.__fname then
        return type(b) == "table" and b.__fname and a.name == b.name
    end
    return type(a) == type(b) and a == b
end

local function fakeArray(values)
    local methods = {
        GetArrayNum = function(self) return #self.values end,
        ForEach = function(self, fn)
            for i, v in ipairs(self.values) do fn(i, v) end
        end,
        Add = function(self, v) self.values[#self.values + 1] = v end,
    }
    return setmetatable({ values = values }, {
        __index = function(self, key)
            if type(key) == "number" then return self.values[key] end
            return methods[key]
        end,
        __newindex = function(self, key, value)
            if type(key) == "number" then self.values[key] = value else rawset(self, key, value) end
        end,
        __len = function(self) return #self.values end,
        __tostring = function(self) return "TArray(" .. #self.values .. ")" end,
    })
end

local function fakeStruct(fields)
    return setmetatable({ fields = fields }, {
        __index = function(self, key) return self.fields[key] end,
        __tostring = function() return "TStruct" end,
    })
end

local function toValue(v)
    if type(v) == "table" and getmetatable(v) == nil then
        if #v > 0 then
            local values = {}
            for i, x in ipairs(v) do values[i] = toValue(x) end
            return fakeArray(values)
        end
        local fields = {}
        for k, x in pairs(v) do fields[k] = toValue(x) end
        return fakeStruct(fields)
    end
    return v
end

local function fakeMap(keyKind, entries)
    local self = { entries = entries or {}, keyKind = keyKind or "string" }
    local mt = {
        __index = {
            GetArrayNum = function() return #self.entries end,
            ForEach = function(_, fn)
                for _, e in ipairs(self.entries) do fn(param(e.k), param(e.v)) end
            end,
            Find = function(_, wanted)
                for _, e in ipairs(self.entries) do
                    if keyEqual(e.k, wanted) then return param(e.v) end
                end
                return nil
            end,
            Add = function(_, k, v)
                if self.keyKind == "name" and not (type(k) == "table" and k.__fname) then
                    error("expected an FName key")
                elseif self.keyKind == "string" and type(k) ~= "string" then
                    error("expected a string key")
                end
                for _, e in ipairs(self.entries) do
                    if keyEqual(e.k, k) then e.v = toValue(v); return end
                end
                self.entries[#self.entries + 1] = { k = k, v = toValue(v) }
            end,
            get = function() return self end,
        },
        __len = function() return #self.entries end,
        __tostring = function() return "TMap(" .. #self.entries .. ")" end,
    }
    return setmetatable(self, mt)
end

local function textObject(group, map, languages)
    local name = "DA_LocalizeTextData_" .. group
    return {
        Languages = fakeArray(languages or LANGS),
        LocalizeTexts = map,
        IsValid = function() return true end,
        GetName = function() return name end,
        GetFullName = function() return "/Game/Bacchus/Text/" .. name .. "." .. name end,
    }
end

local function arrayRow(en, overrides)
    local langs = langRow(en, overrides)
    local values = {}
    for i, code in ipairs(LANGS) do values[i] = langs[code] end
    return fakeArray(values)
end

local function structRow(en, field, overrides)
    return fakeStruct({ [field or "Texts"] = arrayRow(en, overrides) })
end

-- Shipped LocalizeTextData assets store LocalizeTexts as TArray<FLocalizeText>.
local function arrayTextRow(key, en, overrides)
    return fakeStruct({ Key = key, Texts = arrayRow(en, overrides) })
end

local activeHooks = {}
local function withEngine(engine, fn)
    local names = { "LoadAsset", "StaticFindObject", "NotifyOnNewObject", "RegisterHook", "UnregisterHook",
        "UnregisterNotify", "FName", "FText", "ExecuteInGameThread", "FindAllOf", "ExecuteWithDelay" }
    local old = {}
    for _, name in ipairs(names) do old[name] = rawget(_G, name) end
    activeHooks = {}
    engine.hooks = engine.hooks or activeHooks
    _G.FName = fname
    _G.LoadAsset = function(path)
        local name = path:match("([^/]+)$")
        return engine.assets and engine.assets[name] or nil
    end
    _G.StaticFindObject = function(path)
        local name = path:match("([^/]+)$")
        if engine.assets and engine.assets[name] then return engine.assets[name] end
        return engine.static and engine.static[path] or nil
    end
    _G.FindAllOf = function(className)
        if engine.byClass and engine.byClass[className] then return engine.byClass[className] end
        if className == "TextBlock" then return engine.widgets or {} end
        if className == "RichTextBlock" then return engine.richWidgets or {} end
        return {}
    end
    _G.ExecuteWithDelay = function(_, fn)
        if type(fn) ~= "function" then return end
        if engine.manualDelays then
            engine.delayed = engine.delayed or {}
            engine.delayed[#engine.delayed + 1] = fn
        else
            fn()
        end
    end
    _G.NotifyOnNewObject = function(class, cb)
        engine.notifications = engine.notifications or {}
        engine.notifications[#engine.notifications + 1] = { class = class, cb = cb }
        return true
    end
    _G.RegisterHook = function(path, pre, post)
        engine.hooks[path] = { pre = pre, post = post }
        activeHooks[path] = engine.hooks[path]
        return 1, 2
    end
    _G.UnregisterHook = function() return true end
    _G.UnregisterNotify = function() return true end
    _G.ExecuteInGameThread = function(fn) return fn() end
    local ok, err = pcall(fn, engine)
    for _, name in ipairs(names) do _G[name] = old[name] end
    activeHooks = {}
    if not ok then error(err, 0) end
end

local function newText()
    package.loaded["api.text"] = nil
    return require("api.text")
end

local function makeMod(id, lang)
    local mod = {
        id = id, dir = T.tmpdir(),
        onObject = function(_, cb)
            _G.__text_on_object = cb
            return { unhook = function() end }
        end,
        lang = { current = function() return lang or "en-US" end },
    }
    return mod
end

local function facade(text, mod)
    return text.forMod(mod, { fs = require("core.fs") }, mod)
end

---------------------------------------------------------------------------------------------------
-- pure helpers
---------------------------------------------------------------------------------------------------
test("text: language normalisation", function()
    local text = require("api.text")
    eq(text.normalizeLanguage("ja-JP"), "ja")
    eq(text.normalizeLanguage("ja_JP"), "ja")
    eq(text.normalizeLanguage("zh-Hans-CN"), "zh-hans")
    eq(text.normalizeLanguage("zh-CN"), "zh-hans")
    eq(text.normalizeLanguage("zh-TW"), "zh-hant")
    eq(text.normalizeLanguage("pt_BR"), "pt-br")
    eq(text.normalizeLanguage("es-ES"), "es")
    eq(text.normalizeLanguage("es-419"), "es-419")
    eq(text.normalizeLanguage("ko-KR"), "ko")
    eq(text.normalizeLanguage("xx"), nil)
end)

test("text: canonical groups and key prefix", function()
    local text = require("api.text")
    eq(text.canonicalGroup("bartalk"), "BarTalk")
    eq(text.canonicalGroup("Bar_Femme"), "Bar_Femme")
    eq(text.canonicalGroup("nope"), nil)
    eq(text.prefixFor("MyMod"), "MYMOD_")
    truthy(text.hasModPrefix("MyMod", "MYMOD_HELLO"))
    falsy(text.hasModPrefix("MyMod", "mymod_HELLO"))
    falsy(text.hasModPrefix("MyMod", "OTHER_HELLO"))
end)

test("text: language fallback fills from en", function()
    local text = require("api.text")
    local row = assert(text.normalizeLanguages({ en = "Hello", ja = "こんにちは" }))
    eq(row.en, "Hello"); eq(row.ja, "こんにちは"); eq(row.de, "Hello"); eq(row["zh-hant"], "Hello")
    local _, err = text.normalizeLanguages({ ja = "x" }); contains(err, "en is required")
    local _, err2 = text.normalizeLanguages({ en = "x", klingon = "y" }); contains(err2, "unknown language")
end)

test("text: JSON rows accept array and grouped object", function()
    local text = require("api.text")
    local list = assert(text.rowsFromJson({
        { group = "System", key = "MYMOD_A", en = "A", ja = "あ" },
        { group = "UI", key = "MYMOD_B", text = { en = "B" } },
    }))
    eq(#list, 2); eq(list[1].group, "System"); eq(list[1].langs.ja, "あ"); eq(list[2].langs.en, "B")
    local grouped = assert(text.rowsFromJson({ System = { MYMOD_C = { en = "C" } } }))
    eq(#grouped, 1); eq(grouped[1].group, "System"); eq(grouped[1].key, "MYMOD_C")
    local _, err = text.rowsFromJson({ System = {} }); contains(err, "no text rows")
end)

---------------------------------------------------------------------------------------------------
-- live facade against fakes
---------------------------------------------------------------------------------------------------
test("text: reads a key in the requested and current language", function()
    local text = newText()
    local map = fakeMap("string", {
        { k = "SYS_HELLO", v = structRow("Hello", "Texts", { ja = "こんにちは" }) },
    })
    local obj = textObject("System", map)
    withEngine({ assets = { DA_LocalizeTextData_System = obj } }, function()
        local t = facade(text, makeMod("MyMod", "ja-JP"))
        eq(t.currentLanguage(), "ja")
        eq(t.get("SYS_HELLO"), "こんにちは")
        eq(t.get("SYS_HELLO", "en"), "Hello")
        eq(t.get("SYS_HELLO", "de"), "Hello[de]")
        eq(t.get("SYS_HELLO", "de-DE"), "Hello[de]")
        eq(t.get("MISSING"), nil)
    end)
end)

test("text: first TMap property is discovered, not a fixed name", function()
    local text = newText()
    local map = fakeMap("string", { { k = "UI_HELLO", v = structRow("Hi") } })
    local obj = textObject("UI", map)
    obj.LocalizeTexts = nil
    obj.Texts = map
    withEngine({ assets = { DA_LocalizeTextData_UI = obj } }, function()
        local t = facade(text, makeMod("MyMod"))
        eq(t.get("UI_HELLO"), "Hi")
    end)
end)

test("text: row structs with direct language fields are read", function()
    local text = newText()
    local row = fakeStruct(langRow("Hello", { ja = "こんにちは" }))
    local map = fakeMap("string", { { k = "SYS_DIRECT", v = row } })
    local obj = textObject("System", map)
    withEngine({ assets = { DA_LocalizeTextData_System = obj } }, function()
        local t = facade(text, makeMod("MyMod"))
        eq(t.get("SYS_DIRECT", "ja"), "こんにちは")
        eq(t.get("SYS_DIRECT", "fr"), "Hello[fr]")
    end)
end)

test("text: add writes all languages with en fallback and enforces the prefix", function()
    local text = newText()
    local map = fakeMap("string", { { k = "SYS_HELLO", v = structRow("Hello") } })
    local obj = textObject("System", map)
    withEngine({ assets = { DA_LocalizeTextData_System = obj } }, function()
        local t = facade(text, makeMod("MyMod"))
        local ok, err = t.add("System", "OTHER_HELLO", { en = "nope" })
        falsy(ok); contains(err, "MYMOD_")
        local ok2 = t.add("system", "MYMOD_HELLO", { en = "Hi", ja = "やあ" })
        truthy(ok2)
        eq(t.get("MYMOD_HELLO", "ja"), "やあ")
        eq(t.get("MYMOD_HELLO", "de"), "Hi")
        local row = map:Find("MYMOD_HELLO"):get()
        eq(#row.Texts.values, #LANGS)
        eq(row.Texts.values[2], "Hi") -- language order starts ja, en
        -- overwrite
        truthy(t.add("System", "MYMOD_HELLO", { en = "Bye" }))
        eq(t.get("MYMOD_HELLO", "en"), "Bye")
    end)
end)

test("text: FName-keyed maps are supported", function()
    local text = newText()
    local map = fakeMap("name", { { k = fname("SYS_FNAME"), v = structRow("Named") } })
    local obj = textObject("System", map)
    withEngine({ assets = { DA_LocalizeTextData_System = obj } }, function()
        local t = facade(text, makeMod("MyMod"))
        eq(t.get("SYS_FNAME"), "Named")
        truthy(t.add("System", "MYMOD_NAME", { en = "Added" }))
        eq(t.get("MYMOD_NAME"), "Added")
    end)
end)

test("text: find searches keys and English text", function()
    local text = newText()
    local map = fakeMap("string", {
        { k = "DRINK_HELLMOUTH", v = structRow("Hellmouth") },
        { k = "DRINK_WATER", v = structRow("Water") },
    })
    local obj = textObject("Drink", map)
    withEngine({ assets = { DA_LocalizeTextData_Drink = obj } }, function()
        local t = facade(text, makeMod("MyMod"))
        local byText = t.find("hell")
        eq(#byText, 1); eq(byText[1].key, "DRINK_HELLMOUTH"); eq(byText[1].group, "Drink")
        local byKey = t.find("WATER")
        eq(#byKey, 1); eq(byKey[1].text, "Water")
        eq(#t.find("nothing"), 0)
    end)
end)

test("text: addFromFile reads lang/text.json", function()
    local text = newText()
    local map = fakeMap("string", { { k = "SYS_HELLO", v = structRow("Hello") } })
    local obj = textObject("System", map)
    local mod = makeMod("MyMod")
    T.write(mod.dir .. "lang/text.json", [[
{"text":[
  {"group":"System","key":"MYMOD_FILE_A","en":"File A","ja":"ファイル"},
  {"group":"UI","key":"MYMOD_FILE_B","en":"File B"}
]}
]])
    withEngine({ assets = {
        DA_LocalizeTextData_System = obj,
        DA_LocalizeTextData_UI = textObject("UI", fakeMap("string", { { k = "UI_X", v = structRow("X") } })),
    } }, function()
        local t = facade(text, mod)
        eq(t.addFromFile("lang/text.json"), 2)
        eq(t.get("MYMOD_FILE_A", "ja"), "ファイル")
        eq(t.get("MYMOD_FILE_B", "de"), "File B")
    end)
end)

test("text: rows are re-applied when the asset object is reloaded", function()
    local text = newText()
    local oldMap = fakeMap("string", { { k = "SYS_HELLO", v = structRow("Hello") } })
    local oldObj = textObject("System", oldMap)
    local engine = { assets = { DA_LocalizeTextData_System = oldObj } }
    withEngine(engine, function()
        local mod = makeMod("MyMod")
        local t = facade(text, mod)
        truthy(t.add("System", "MYMOD_RELOAD", { en = "Still here" }))
        eq(t.get("MYMOD_RELOAD"), "Still here")

        -- a reload creates a fresh object with only the game's rows
        local newMap = fakeMap("string", { { k = "SYS_HELLO", v = structRow("Hello") } })
        local newObj = textObject("System", newMap)
        engine.assets.DA_LocalizeTextData_System = newObj
        local cb = _G.__text_on_object
        truthy(cb, "object hook registered")
        cb(newObj)
        eq(t.get("MYMOD_RELOAD"), "Still here")
        eq(#newMap.entries, 2)
    end)
end)

test("text: entries returns localized rows with the English fallback", function()
    local text = newText()
    local system = textObject("System", fakeMap("string", {
        { k = "SYS_A", v = structRow("Hello", nil, { ja = "こんにちは" }) },
        { k = "SYS_B", v = structRow("Bye", nil, { ja = false }) },
    }))
    withEngine({ assets = { DA_LocalizeTextData_System = system } }, function()
        local t = facade(text, makeMod("MyMod"))
        local rows = t.entries("ja")
        local byKey = {}
        for _, row in ipairs(rows) do byKey[row.key] = row end
        eq(byKey.SYS_A.group, "System")
        eq(byKey.SYS_A.text, "こんにちは")
        eq(byKey.SYS_B.text, "Bye") -- missing ja falls back to en
        eq(type(t.version()), "number")
        -- the same snapshot is returned while the tables did not change
        T.truthy(rawequal(t.entries("ja"), rows))
    end)
end)

test("text: groups returns the 17 documented groups", function()
    local text = newText()
    local t = facade(text, makeMod("MyMod"))
    local groups = t.groups()
    eq(#groups, 17)
    eq(groups[1], "Battle"); eq(groups[17], "DEMO")
    truthy(#text.GROUPS == 17)
end)

test("text: reads game localization arrays by key and language order", function()
    local text = newText()
    local rows = fakeArray({
        fakeStruct({ Key = "FIRST", Texts = fakeArray({ "Eins", "One" }) }),
        fakeStruct({ Key = "SECOND", Texts = fakeArray({ "", "Two" }) }),
    })
    local obj = textObject("Battle", rows, { "de", "en" })
    withEngine({ assets = { DA_LocalizeTextData_Battle = obj } }, function()
        local t = facade(text, makeMod("MyMod", "de"))
        eq(text.readHint("Battle", 1, "FIRST", "de"), "Eins")
        eq(text.readHint("Battle", 1, "SECOND", "de"), nil)
        eq(text.readHint("Battle", 3, "SECOND", "de"), nil)
        eq(t.get("SECOND"), "Two")
        eq(t.get("FIRST"), "Eins")
        eq(t.get("FIRST", "en"), "One")
        eq(t.get("UNKNOWN"), nil)
        eq(t.find("Two")[1].key, "SECOND")
        eq(t.entries("de")[1].text, "Eins")
    end)
end)

---------------------------------------------------------------------------------------------------
-- D11d2: registerBundle, formatting tokens, locale switching, Ukrainian + Arabic shaping, hooks
---------------------------------------------------------------------------------------------------
test("text: registerBundle distinguishes modText, vanilla overrides, and selectable languages", function()
    local text = newText()
    local rows = fakeArray({
        fakeStruct({ Key = "SYS_START", Texts = fakeArray({ "Start", "Start[ja]" }) }),
        fakeStruct({ Key = "SYS_OTHER", Texts = fakeArray({ "Other", "Other[ja]" }) }),
    })
    local obj = textObject("System", rows, { "en", "ja" })
    withEngine({ assets = { DA_LocalizeTextData_System = obj } }, function()
        local t = facade(text, makeMod("MyMod", "en"))

        -- modText without mod prefix is rejected
        local bad, berr = t.registerBundle({
            modText = { NO_PREFIX = { en = "Hi" } },
        })
        eq(bad, nil)
        contains(berr, "MYMOD_")

        -- Valid bundle with selectable language, modText, and vanilla overrides
        local handle, err = t.registerBundle({
            language = { code = "uk", name = "Українська", fallback = "en" },
            modText = {
                MYMOD_WELCOME = { en = "Welcome, {name}!", uk = "Ласкаво просимо, {name}!" },
            },
            overrides = {
                uk = {
                    System = {
                        SYS_START = "Почати гру",
                    },
                },
            },
        })
        truthy(handle, err)
        truthy(handle:isActive())
        local st = handle:stats()
        eq(st.languages, 1)
        eq(st.modText, 1)
        eq(st.overrides, 1)

        -- Selectable language appears in languages()
        local foundUk = false
        for _, info in ipairs(t.languages()) do
            if info.code == "uk" then
                foundUk = true
                eq(info.name, "Українська")
                eq(info.rtl, false)
                eq(info.builtin, false)
            end
        end
        truthy(foundUk)

        -- Switch runtime locale to "uk"
        local events = {}
        local off = t.onLanguageChanged(function(newL, oldL)
            events[#events + 1] = oldL .. "->" .. newL
        end)
        local okSwitch, active = t.setLanguage("uk")
        truthy(okSwitch)
        eq(active, "uk")
        eq(t.currentLanguage(), "uk")
        eq(#events, 1)
        eq(events[1], "en->uk")

        -- Overridden vanilla key returns Ukrainian, missing key falls back to English
        eq(t.get("SYS_START"), "Почати гру")
        eq(t.get("SYS_OTHER"), "Other")
        eq(t.get("SYS_START", "ja"), "Start[ja]")

        -- Mod text with formatting tokens
        eq(t.format("MYMOD_WELCOME", { name = "Аліса" }), "Ласкаво просимо, Аліса!")
        eq(t.format("MYMOD_WELCOME", { name = "Alice" }, "en"), "Welcome, Alice!")

        -- entries() reflects active language overrides + modText
        local ukEntries = t.entries("uk")
        local byKey = {}
        for _, e in ipairs(ukEntries) do byKey[e.key] = e.text end
        eq(byKey.SYS_START, "Почати гру")
        eq(byKey.SYS_OTHER, "Other")
        eq(byKey.MYMOD_WELCOME, "Ласкаво просимо, {name}!")

        -- Clean teardown restores everything and reverts active language
        off()
        truthy(handle:restore())
        falsy(handle:isActive())
        eq(t.currentLanguage(), "en")
        eq(t.get("SYS_START"), "Start")
        eq(t.get("MYMOD_WELCOME"), nil)
    end)
end)

test("text: formatting tokens support positional, named, double-brace, and printf", function()
    local text = newText()
    local t = facade(text, makeMod("MyMod", "en"))
    local h = t.registerBundle({
        modText = {
            MYMOD_FMT = {
                en = "Draw {1} cards for {{player}} ({missing}) - %s/%d",
            },
        },
    })
    truthy(h)
    eq(t.format("MYMOD_FMT", { [1] = "OK", [2] = 7, player = "Barkeep" }),
       "Draw OK cards for Barkeep ({missing}) - OK/7")
    eq(t.get("MYMOD_FMT", { [1] = 2, player = "Soul" }),
       "Draw 2 cards for Soul ({missing}) - 2/%d")
    h:restore()
end)

test("text: Ukrainian normalization and Arabic contextual + RTL shaping", function()
    local text = newText()
    local t = facade(text, makeMod("MyMod", "en"))
    local h = t.registerBundle({
        languages = {
            { code = "uk", name = "Українська" },
            { code = "ar", name = "العربية" },
        },
        modText = {
            MYMOD_UK = { en = "Hi", uk = "Кі\u{0308}ї\u{0027}в Ґанок Єнот" },
            MYMOD_AR = { en = "Peace", ar = "سلام 42 {name}" },
        },
    })
    truthy(h)

    -- Ukrainian decomposed І/і + combining diaeresis normalizes to Ї/ї
    local ukDecomp = "К\u{0456}\u{0308}їв Ґанок"
    local ukNorm = t.shape(ukDecomp, "uk")
    eq(ukNorm, "Кїїв Ґанок")

    -- Arabic contextual joining: سلام -> س (initial) + ل+ا (Lam-Alef final ligature) + م (isolated)
    local shaping = require("api.text_shaping")
    local logical = shaping.shapeArabicLogical("سلام")
    -- س initial = U+FEB3, لا final = U+FEFC, م isolated = U+FEE1
    eq(logical, utf8.char(0xFEB3, 0xFEFC, 0xFEE1))

    -- Visual RTL reordering keeps {name} and 42 intact in LTR while reversing RTL text
    local visual = t.shape("سلام 42 {name}", "ar")
    truthy(visual:find("{name}", 1, true) ~= nil)
    truthy(visual:find("42", 1, true) ~= nil)
    -- RTL characters are reversed relative to logical
    truthy(visual:find(utf8.char(0xFEE1, 0xFEFC, 0xFEB3), 1, true) ~= nil)

    -- Language metadata marks Arabic as RTL
    local arInfo
    for _, info in ipairs(t.languages()) do
        if info.code == "ar" then arInfo = info end
    end
    truthy(arInfo)
    eq(arInfo.rtl, true)

    h:restore()
end)

test("text: live GetLocalizedText hook overrides vanilla keys and restores cleanly", function()
    local text = newText()
    local hooks = {}
    local function fakeRegisterHook(path, pre, post)
        hooks[path] = post or pre
        return 1, 1
    end
    local prevReg = rawget(_G, "RegisterHook")
    local prevFText = rawget(_G, "FText")
    rawset(_G, "RegisterHook", fakeRegisterHook)
    rawset(_G, "FText", function(s) return { __ftext = s, ToString = function(self) return self.__ftext end } end)

    local ok, err = pcall(function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = t.registerBundle({
            language = { code = "uk", name = "Українська" },
            overrides = {
                SYS_02BOT_10_00 = { uk = "Пекельна паща" },
            },
        })
        truthy(h)
        t.setLanguage("uk")

        local hook = hooks["/Script/Bacchus.BCS_LocalizedTextSubsystem:GetLocalizedText"]
        truthy(hook, "expected GetLocalizedText hook")

        local written
        local keyParam = { get = function() return "SYS_02BOT_10_00" end }
        local ctxParam = { setReturn = function(_, v) written = v end }
        hook({}, keyParam, ctxParam)
        truthy(written)
        eq(written:ToString(), "Пекельна паща")

        -- After restore, hook no longer overrides the key
        h:restore()
        written = nil
        hook({}, keyParam, ctxParam)
        eq(written, nil)
    end)

    rawset(_G, "RegisterHook", prevReg)
    rawset(_G, "FText", prevFText)
    if not ok then error(err, 0) end
end)

test("text: bundle overrides write the active language into live LocalizeTextData rows and restore", function()
    local text = newText()
    local rows = fakeArray({
        arrayTextRow("SYS_05BTN_CHO_000", "Challenge Femme", { fr = "Défier la Femme" }),
        arrayTextRow("SYS_05BTN_CHO_010", "Continue Exploring"),
    })
    local obj = textObject("UI", rows)
    withEngine({ assets = { DA_LocalizeTextData_UI = obj } }, function()
        local t = facade(text, makeMod("MyMod", "en"))
        eq(t.get("SYS_05BTN_CHO_000"), "Challenge Femme")

        local h = assert(t.registerBundle({
            overrides = { SYS_05BTN_CHO_000 = { fr = "Défier la patronne" } },
        }))
        truthy(h)
        local ok, active = t.setLanguage("fr")
        truthy(ok)
        eq(active, "fr")
        eq(t.get("SYS_05BTN_CHO_000"), "Défier la patronne")
        -- fr is column 6 in the shipped Languages order (ja, en, zh-hans, zh-hant, ko, fr).
        eq(rows.values[1].fields.Texts.values[6], "Défier la patronne")
        -- Other rows and languages are untouched.
        eq(rows.values[2].fields.Texts.values[6], "Continue Exploring[fr]")

        h:restore()
        eq(t.get("SYS_05BTN_CHO_000", "fr"), "Défier la Femme")
        eq(rows.values[1].fields.Texts.values[6], "Défier la Femme")

        -- Switching to a language without an override restores the previous column.
        local h2 = assert(t.registerBundle({
            overrides = { SYS_05BTN_CHO_000 = { fr = "Encore" } },
        }))
        truthy(h2)
        t.setLanguage("fr")
        eq(rows.values[1].fields.Texts.values[6], "Encore")
        t.setLanguage("de")
        eq(rows.values[1].fields.Texts.values[6], "Défier la Femme")
        h2:restore()
    end)
end)

test("text: overrides re-apply when a LocalizeTextData asset loads after registration", function()
    local text = newText()
    local engine = { assets = {} }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            overrides = { SYS_05BTN_CHO_000 = { fr = "Chargé plus tard" } },
        }))
        truthy(h)
        t.setLanguage("fr")
        -- Asset is not loaded yet; the first read loads it and applies the override.
        engine.assets.DA_LocalizeTextData_UI = textObject("UI", fakeArray({
            arrayTextRow("SYS_05BTN_CHO_000", "Challenge Femme", { fr = "Défier la Femme" }),
        }))
        eq(t.get("SYS_05BTN_CHO_000"), "Chargé plus tard")
        -- An English lookup forces the lazy asset load (an active override alone does not).
        eq(t.get("SYS_05BTN_CHO_000", "en"), "Challenge Femme")
        local rows = engine.assets.DA_LocalizeTextData_UI.LocalizeTexts
        eq(rows.values[1].fields.Texts.values[6], "Chargé plus tard")
        h:restore()
        eq(rows.values[1].fields.Texts.values[6], "Défier la Femme")
    end)
end)

local function fakeTextBlock(initial, id, class)
    local widget = { text = initial, __id = id, __class = class or "TextBlock" }
    widget.IsValid = function() return true end
    widget.GetFullName = function(self) return tostring(self.__class) .. ":/Game/UI/" .. tostring(self.__id or initial) end
    widget.GetText = function(self) return fname(self.text) end
    widget.SetText = function(self, value)
        local text = type(value) == "table" and value:ToString() or tostring(value)
        local hook = activeHooks["/Script/UMG." .. tostring(self.__class) .. ":SetText"]
        if hook and hook.pre and not self.__inSetText then
            self.__inSetText = true
            local param = {
                get = function() return text end,
                set = function(_, nextValue)
                    text = type(nextValue) == "table" and nextValue:ToString() or tostring(nextValue)
                end,
            }
            local ctx = { skip = function() end, isPre = function() return true end }
            local ok, err = pcall(hook.pre, self, param, ctx)
            self.__inSetText = nil
            if not ok then error(err, 0) end
        end
        self.text = text
    end
    return widget
end
local function fakeRichTextBlock(initial, id)
    return fakeTextBlock(initial, id, "RichTextBlock")
end

test("text: custom language overrides rewrite live widget text and restore on bundle restore", function()
    local text = newText()
    local widget = fakeTextBlock("New Game")
    local lib = {
        culture = "en",
        IsValid = function() return true end,
        GetCurrentLanguage = function(self) return self.culture end,
        SetCurrentLanguage = function(self, code) self.culture = code; return true end,
    }
    local rows = fakeArray({
        arrayTextRow("SYS_05BTN_TTL_000", "New Game"),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { widget },
        curves = nil,
        static = { ["/Script/Engine.Default__KismetInternationalizationLibrary"] = lib },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = { SYS_05BTN_TTL_000 = { h12 = "Custom Start" } },
        }))
        truthy(h)
        local ok, active = t.setLanguage("h12")
        truthy(ok); eq(active, "h12")
        eq(widget.text, "Custom Start")
        -- A custom language keeps the game's own engine culture and never writes into the
        -- base game-language column; base-language readers must still see the original.
        eq(lib.culture, "en")
        eq(rows.values[1].fields.Texts.values[2], "New Game")
        eq(t.get("SYS_05BTN_TTL_000", "en"), "New Game")
        local enRows = {}
        for _, row in ipairs(t.entries("en")) do enRows[row.key] = row.text end
        eq(enRows.SYS_05BTN_TTL_000, "New Game")
        eq(t.get("SYS_05BTN_TTL_000", "h12"), "Custom Start")
        -- The bundle owns the custom language: restoring it clears the active language and text.
        truthy(h:restore())
        eq(widget.text, "New Game")
        eq(rows.values[1].fields.Texts.values[2], "New Game")
        eq(t.currentLanguage(), "en")
    end)
end)

test("text: base-language setLanguage switches the engine culture and restores it", function()
    local text = newText()
    local lib = {
        culture = "en",
        calls = 0,
        IsValid = function() return true end,
        GetCurrentLanguage = function(self) return self.culture end,
        SetCurrentLanguage = function(self, code)
            self.calls = self.calls + 1
            self.culture = code
            return true
        end,
    }
    local rows = fakeArray({
        arrayTextRow("SYS_05BTN_TTL_000", "New Game", { fr = "Nouvelle partie" }),
    })
    local widget = fakeTextBlock("Nouvelle partie") -- rebuilt in French by the game
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { widget },
        static = { ["/Script/Engine.Default__KismetInternationalizationLibrary"] = lib },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            overrides = { SYS_05BTN_TTL_000 = { fr = "H12 FR" } },
        }))
        truthy(h)
        truthy(t.setLanguage("fr"))
        eq(lib.culture, "fr")
        eq(rows.values[1].fields.Texts.values[6], "H12 FR")
        eq(widget.text, "H12 FR")
        truthy(t.setLanguage(nil))
        eq(lib.culture, "en")
        eq(rows.values[1].fields.Texts.values[6], "Nouvelle partie")
        -- The bound widget follows the restored culture even though SetText froze its FText.
        eq(widget.text, "New Game")
        h:restore()
    end)
end)

test("text: independently changed widget text is preserved on restore", function()
    local text = newText()
    local widget = fakeTextBlock("New Game")
    local rows = fakeArray({
        arrayTextRow("SYS_05BTN_TTL_000", "New Game"),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { widget },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = { SYS_05BTN_TTL_000 = { en = "New Game", h12 = "Custom Start" } },
        }))
        truthy(h)
        truthy(t.setLanguage("h12"))
        eq(widget.text, "Custom Start")

        -- The game replaces the widget content independently (e.g. a new dialogue line).
        widget.text = "Unrelated new dialogue"
        truthy(h:restore())
        eq(widget.text, "Unrelated new dialogue")
        eq(rows.values[1].fields.Texts.values[2], "New Game")

        -- A later apply pass must not clobber the independently changed content either.
        truthy(t.setLanguage(nil))
        eq(widget.text, "Unrelated new dialogue")
    end)
end)

test("text: ambiguous duplicate source strings are left unchanged deterministically", function()
    local text = newText()
    local shared = fakeTextBlock("Shared")
    local same = fakeTextBlock("Same")
    local rows = fakeArray({
        arrayTextRow("KEY_A", "Shared"),
        arrayTextRow("KEY_B", "Shared"),
        arrayTextRow("KEY_C", "Same"),
        arrayTextRow("KEY_D", "Same"),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { shared, same },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            overrides = {
                KEY_A = { fr = "A-fr" },
                KEY_B = { fr = "B-fr" },
                KEY_C = { fr = "SAME" },
                KEY_D = { fr = "SAME" },
            },
        }))
        truthy(h)
        truthy(t.setLanguage("fr"))
        -- Different targets for one source string: no key can claim the widget.
        eq(shared.text, "Shared")
        -- Identical targets are unambiguous and still apply.
        eq(same.text, "SAME")
        h:restore()
    end)
end)

test("text: a restored widget still follows a later base-language switch", function()
    local text = newText()
    local widget = fakeTextBlock("New Game")
    local lib = {
        culture = "en",
        IsValid = function() return true end,
        GetCurrentLanguage = function(self) return self.culture end,
        SetCurrentLanguage = function(self, code) self.culture = code; return true end,
    }
    local rows = fakeArray({
        arrayTextRow("SYS_05BTN_TTL_000", "New Game", { fr = "Nouvelle partie" }),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { widget },
        static = { ["/Script/Engine.Default__KismetInternationalizationLibrary"] = lib },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local custom = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = { SYS_05BTN_TTL_000 = { en = "New Game", h12 = "Custom Start" } },
        }))
        truthy(t.setLanguage("h12"))
        eq(widget.text, "Custom Start")
        truthy(custom:restore())
        eq(widget.text, "New Game")

        local base = assert(t.registerBundle({
            overrides = { SYS_05BTN_TTL_000 = { fr = "H12 FR" } },
        }))
        truthy(t.setLanguage("fr"))
        eq(lib.culture, "fr")
        eq(widget.text, "H12 FR")
        truthy(t.setLanguage(nil))
        eq(widget.text, "New Game")
        base:restore()
    end)
end)

test("text: three or more conflicting duplicate sources stay ambiguous without errors", function()
    local text = newText()
    local widget = fakeTextBlock("Shared")
    local rows = fakeArray({
        arrayTextRow("KEY_A", "Shared"),
        arrayTextRow("KEY_B", "Shared"),
        arrayTextRow("KEY_C", "Shared"),
        arrayTextRow("KEY_D", "Shared"),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { widget },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            overrides = {
                KEY_A = { fr = "A-fr" },
                KEY_B = { fr = "B-fr" },
                KEY_C = { fr = "C-fr" },
                KEY_D = { fr = "D-fr" },
            },
        }))
        truthy(h)
        truthy(t.setLanguage("fr"))
        eq(widget.text, "Shared")
        h:restore()
    end)
end)

test("text: Arabic shaped widget text is restored to the vanilla string", function()
    local text = newText()
    local widget = fakeTextBlock("New Game")
    local rows = fakeArray({ arrayTextRow("SYS_05BTN_TTL_000", "New Game") })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { widget },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local shaped = text.shape("سلام", "ar")
        truthy(shaped ~= "سلام")

        local first = assert(t.registerBundle({
            language = { code = "ar", name = "العربية", rtl = true },
            overrides = { SYS_05BTN_TTL_000 = { en = "New Game", ar = "سلام" } },
        }))
        truthy(t.setLanguage("ar"))
        eq(widget.text, shaped)
        truthy(first:restore())
        eq(widget.text, "New Game")

        -- Independent changes still win over restore.
        local second = assert(t.registerBundle({
            language = { code = "ar", name = "العربية", rtl = true },
            overrides = { SYS_05BTN_TTL_000 = { en = "New Game", ar = "سلام" } },
        }))
        truthy(t.setLanguage("ar"))
        eq(widget.text, shaped)
        widget.text = "Independent update"
        truthy(second:restore())
        eq(widget.text, "Independent update")
    end)
end)

test("text: live SetText updates and dynamic widgets translate immediately and restore", function()
    local text = newText()
    local widget = fakeTextBlock("New Game", "start")
    local rows = fakeArray({
        arrayTextRow("KEY_START", "New Game"),
        arrayTextRow("KEY_CONTINUE", "Continue"),
        arrayTextRow("KEY_SHARED_A", "Shared"),
        arrayTextRow("KEY_SHARED_B", "Shared"),
        arrayTextRow("KEY_INDEP", "Independent line"),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { widget },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = {
                KEY_START = { h12 = "Custom Start" },
                KEY_CONTINUE = { h12 = "Keep Sailing" },
                KEY_SHARED_A = { h12 = "Shared A" },
                KEY_SHARED_B = { h12 = "Shared B" },
                KEY_INDEP = { h12 = "Custom Independent" },
            },
        }))
        truthy(h)
        truthy(t.setLanguage("h12"))
        eq(widget.text, "Custom Start")

        local hook = engine.hooks["/Script/UMG.TextBlock:SetText"]
        truthy(hook and hook.pre, "TextBlock:SetText hook registered")

        -- A game SetText after registration is translated synchronously (no timer needed).
        widget:SetText("Continue")
        eq(widget.text, "Keep Sailing")

        -- A widget created after registration is translated as soon as the game sets its text.
        local tab = fakeTextBlock("", "tab")
        engine.widgets[#engine.widgets + 1] = tab
        tab:SetText("New Game")
        eq(tab.text, "Custom Start")

        -- Widgets observed as new objects pick up their initial source string too.
        local notify
        for _, item in ipairs(engine.notifications or {}) do
            if item.class == "/Script/UMG.TextBlock" then notify = item.cb end
        end
        truthy(notify, "TextBlock observer registered")
        local watched = fakeTextBlock("Continue", "watched")
        engine.widgets[#engine.widgets + 1] = watched
        notify(watched)
        eq(watched.text, "Keep Sailing")

        -- Ambiguous source strings (different targets) are never guessed by the hook.
        local ambiguous = fakeTextBlock("", "ambiguous")
        engine.widgets[#engine.widgets + 1] = ambiguous
        ambiguous:SetText("Shared")
        eq(ambiguous.text, "Shared")

        -- Independent text (a new dialogue line) is preserved and drops the stale binding.
        widget:SetText("New dialogue line")
        eq(widget.text, "New dialogue line")

        truthy(h:restore())
        eq(widget.text, "New dialogue line")
        eq(tab.text, "New Game")
        eq(watched.text, "Continue")

        -- After the bundle is disabled, later game SetText calls stay untranslated.
        local after = fakeTextBlock("", "after")
        engine.widgets[#engine.widgets + 1] = after
        after:SetText("New Game")
        eq(after.text, "New Game")
        tab:SetText("Continue")
        eq(tab.text, "Continue")

        -- Registering again (reload) reactivates the hook for old and new widgets.
        local reloaded = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = {
                KEY_START = { h12 = "Custom Start" },
                KEY_CONTINUE = { h12 = "Keep Sailing" },
            },
        }))
        truthy(t.setLanguage("h12"))
        tab:SetText("Continue")
        eq(tab.text, "Keep Sailing")
        after:SetText("New Game")
        eq(after.text, "Custom Start")
        truthy(reloaded:restore())
        eq(tab.text, "Continue")
        eq(after.text, "New Game")
    end)
end)

test("text: RichTextBlock SetText updates translate and restore", function()
    local text = newText()
    local rich = fakeRichTextBlock("New Game", "rich")
    local rows = fakeArray({
        arrayTextRow("KEY_START", "New Game"),
        arrayTextRow("KEY_CONTINUE", "Continue"),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        richWidgets = { rich },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = {
                KEY_START = { h12 = "Custom Start" },
                KEY_CONTINUE = { h12 = "Keep Sailing" },
            },
        }))
        truthy(h)
        truthy(t.setLanguage("h12"))
        eq(rich.text, "Custom Start")
        local hook = engine.hooks["/Script/UMG.RichTextBlock:SetText"]
        truthy(hook and hook.pre, "RichTextBlock:SetText hook registered")
        rich:SetText("Continue")
        eq(rich.text, "Keep Sailing")
        truthy(h:restore())
        eq(rich.text, "Continue")
    end)
end)

test("text: custom language keeps base-language overrides and base reads intact", function()
    local text = newText()
    local widget = fakeTextBlock("New Game", "base")
    local rows = fakeArray({ arrayTextRow("KEY_BASE", "New Game") })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { widget },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = {
                KEY_BASE = { en = "Base Mod", h12 = "Custom Mod" },
            },
        }))
        truthy(h)
        truthy(t.setLanguage("h12"))
        eq(widget.text, "Custom Mod")
        eq(rows.values[1].fields.Texts.values[2], "Base Mod")
        eq(t.get("KEY_BASE", "en"), "Base Mod")
        local en = {}
        for _, row in ipairs(t.entries("en")) do en[row.key] = row.text end
        eq(en.KEY_BASE, "Base Mod")
        eq(t.get("KEY_BASE", "h12"), "Custom Mod")
        truthy(h:restore())
        eq(widget.text, "New Game")
        eq(rows.values[1].fields.Texts.values[2], "New Game")
        eq(t.get("KEY_BASE", "en"), "New Game")
    end)
end)

test("text: format returns tokenless literal templates and still resolves keys", function()
    local t = facade(newText(), makeMod("MyMod", "en"))
    local h = t.registerBundle({
        modText = { MYMOD_HELLO = { en = "Hello" } },
    })
    truthy(h)
    eq(t.format("MYMOD_HELLO"), "Hello")
    eq(t.format("Hello"), "Hello")
    eq(t.format("Plain literal"), "Plain literal")
    eq(t.format("Hello {name}", { name = "Ann" }), "Hello Ann")
    h:restore()
end)

test("text: typed TextBlock lines translate once the full source line arrives", function()
    local text = newText()
    local widget = fakeTextBlock("", "typed")
    local rows = fakeArray({ arrayTextRow("KEY_TYPED", "Typed source line") })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { widget },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = { KEY_TYPED = { h12 = "Typed custom line" } },
        }))
        truthy(h)
        truthy(t.setLanguage("h12"))
        widget:SetText("Typed ")
        eq(widget.text, "Typed ")
        widget:SetText("Typed source line")
        eq(widget.text, "Typed custom line")
        truthy(h:restore())
        eq(widget.text, "Typed source line")
    end)
end)

test("text: equal and differing duplicate source claims are ambiguous, never overwritten", function()
    local text = newText()
    local equal = fakeTextBlock("Unchanged line", "w_equal")
    local bothEqual = fakeTextBlock("Both equal line", "w_both_equal")
    local sameTarget = fakeTextBlock("Shared line", "w_same_target")
    local rows = fakeArray({
        arrayTextRow("KEY_EQUAL", "Unchanged line"),
        arrayTextRow("KEY_DIFFER", "Unchanged line"),
        arrayTextRow("KEY_BOTH_A", "Both equal line"),
        arrayTextRow("KEY_BOTH_B", "Both equal line"),
        arrayTextRow("KEY_SAME_A", "Shared line"),
        arrayTextRow("KEY_SAME_B", "Shared line"),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { equal, bothEqual, sameTarget },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = {
                KEY_EQUAL = { h12 = "Unchanged line" },
                KEY_DIFFER = { h12 = "Different target" },
                KEY_BOTH_A = { h12 = "Both equal line" },
                KEY_BOTH_B = { h12 = "Both equal line" },
                KEY_SAME_A = { h12 = "Same target" },
                KEY_SAME_B = { h12 = "Same target" },
            },
        }))
        truthy(h)
        truthy(t.setLanguage("h12"))
        -- An equal-intent row still claims its source, so the differing key cannot overwrite it.
        eq(equal.text, "Unchanged line")
        eq(bothEqual.text, "Both equal line")
        -- Same source, same differing target remains translatable.
        eq(sameTarget.text, "Same target")

        -- The live hook must not inherit the differing translation either.
        equal:SetText("Unchanged line")
        eq(equal.text, "Unchanged line")
        sameTarget:SetText("Shared line")
        eq(sameTarget.text, "Same target")

        truthy(h:restore())
        eq(equal.text, "Unchanged line")
        eq(bothEqual.text, "Both equal line")
        eq(sameTarget.text, "Shared line")
    end)
end)

test("text: key-first override with a language-code key is not misclassified", function()
    local text = newText()
    local rows = fakeArray({
        arrayTextRow("it", "Row for it"),
        arrayTextRow("MY_KEY", "Row for key"),
    })
    local engine = { assets = { DA_LocalizeTextData_UI = textObject("UI", rows) }, widgets = {} }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local first = assert(t.registerBundle({
            language = { code = "pirate", name = "Pirate" },
            overrides = { it = { pirate = "Italian key override" } },
        }))
        eq(t.get("it", "pirate"), "Italian key override")
        eq(t.get("pirate", "it"), nil)
        truthy(first:restore())

        local explicit = assert(t.registerBundle({
            language = { code = "pirate", name = "Pirate" },
            overrides = { pirate = { it = "Explicit language-first" } },
        }))
        eq(t.get("it", "pirate"), "Explicit language-first")
        truthy(explicit:restore())

        local normal = assert(t.registerBundle({
            language = { code = "pirate", name = "Pirate" },
            overrides = { MY_KEY = { pirate = "Normal key-first" } },
        }))
        eq(t.get("MY_KEY", "pirate"), "Normal key-first")
        truthy(normal:restore())
    end)
end)

test("text: RichTextBlock notifier translates its initial text without waiting for the timer", function()
    local text = newText()
    local rows = fakeArray({ arrayTextRow("KEY_START", "New Game") })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        richWidgets = {},
        manualDelays = true,
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = { KEY_START = { h12 = "Custom Start" } },
        }))
        truthy(h)
        truthy(t.setLanguage("h12"))
        local richNotify
        for _, item in ipairs(engine.notifications or {}) do
            if item.class == "/Script/UMG.RichTextBlock" then richNotify = item.cb end
        end
        truthy(richNotify, "RichTextBlock observer registered")
        local rich = fakeRichTextBlock("New Game", "rich_notify")
        engine.richWidgets[#engine.richWidgets + 1] = rich
        local pending = #(engine.delayed or {})
        richNotify(rich)
        eq(rich.text, "Custom Start", "initial rich text applied before the scheduled pass")
        T.truthy(#(engine.delayed or {}) > 0, "a follow-up pass is pending or coalesced")
        eq(#(engine.delayed or {}), pending, "notify coalesces behind an already pending pass")
        -- Running the pending pass does not overwrite or duplicate the result.
        local queue = engine.delayed or {}
        engine.delayed = {}
        for _, fn in ipairs(queue) do fn() end
        eq(rich.text, "Custom Start")
        truthy(h:restore())
        eq(rich.text, "New Game")
    end)
end)

test("text: subtitle widget switches between known vanilla lines and restores", function()
    local text = newText()
    local subtitle = fakeTextBlock("First source line", "subtitle")
    local rows = fakeArray({
        arrayTextRow("KEY_FIRST", "First source line"),
        arrayTextRow("KEY_SECOND", "Second source line"),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = { subtitle },
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "h12", name = "H12" },
            overrides = {
                KEY_FIRST = { h12 = "First custom line" },
                KEY_SECOND = { h12 = "Second custom line" },
            },
        }))
        truthy(h)
        truthy(t.setLanguage("h12"))
        eq(subtitle.text, "First custom line")
        subtitle:SetText("Second source line")
        eq(subtitle.text, "Second custom line")
        subtitle:SetText("First source line")
        eq(subtitle.text, "First custom line")
        truthy(h:restore())
        eq(subtitle.text, "First source line")
    end)
end)

test("text: key-first built-in language-code override works without a game row", function()
    local text = newText()
    local rows = fakeArray({ arrayTextRow("MY_KEY", "Row for key") })
    local engine = { assets = { DA_LocalizeTextData_UI = textObject("UI", rows) }, widgets = {} }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local noRow = assert(t.registerBundle({
            language = { code = "pirate", name = "Pirate" },
            overrides = { it = { pirate = "No-row Italian key override" } },
        }))
        eq(t.get("it", "pirate"), "No-row Italian key override")
        eq(t.get("pirate", "it"), nil)
        truthy(noRow:restore())

        -- Explicit language-first keeps the custom language on the outside.
        local explicit = assert(t.registerBundle({
            language = { code = "pirate", name = "Pirate" },
            overrides = { pirate = { it = "Explicit language-first" } },
        }))
        eq(t.get("it", "pirate"), "Explicit language-first")
        eq(t.get("pirate", "it"), nil)
        truthy(explicit:restore())

        -- Two built-in codes without a known text key stay language-first (documented ambiguity).
        local bothBuiltin = assert(t.registerBundle({
            overrides = { it = { fr = "Built-in outer language-first" } },
        }))
        eq(t.get("fr", "it"), "Built-in outer language-first")
        eq(t.get("it", "fr"), nil)
        truthy(bothBuiltin:restore())

        -- Normal key-first remains key-first.
        local normal = assert(t.registerBundle({
            language = { code = "pirate", name = "Pirate" },
            overrides = { MY_KEY = { pirate = "Normal key-first" } },
        }))
        eq(t.get("MY_KEY", "pirate"), "Normal key-first")
        truthy(normal:restore())
    end)
end)

test("text: BCS_FitTextBlock and CommonTextBlock stay translated across scheduled refreshes", function()
    local text = newText()
    local fit = fakeTextBlock("Settings", "fit_settings")
    local common = fakeTextBlock("Audio", "common_audio")
    local hiddenSub = fakeTextBlock("", "unlisted_fit")
    local rows = fakeArray({
        arrayTextRow("KEY_SETTINGS", "Settings"),
        arrayTextRow("KEY_AUDIO", "Audio"),
        arrayTextRow("KEY_BACK", "Back"),
    })
    local engine = {
        assets = { DA_LocalizeTextData_UI = textObject("UI", rows) },
        widgets = {}, -- FindAllOf("TextBlock") is exact-class-only and misses subclasses!
        byClass = {
            BCS_FitTextBlock = { fit },
            CommonTextBlock = { common },
        },
        manualDelays = true,
    }
    withEngine(engine, function()
        local t = facade(text, makeMod("MyMod", "en"))
        local h = assert(t.registerBundle({
            language = { code = "pirate", name = "Pirate" },
            overrides = {
                KEY_SETTINGS = { pirate = "Rigging" },
                KEY_AUDIO = { pirate = "Shanties" },
                KEY_BACK = { pirate = "Avast" },
            },
        }))
        truthy(t.setLanguage("pirate"))
        eq(fit.text, "Rigging")
        eq(common.text, "Shanties")

        -- Simulate SetText hook firing on a subclass widget that FindAllOf misses completely.
        local hook = engine.hooks["/Script/UMG.TextBlock:SetText"]
        truthy(hook and hook.pre, "TextBlock:SetText base hook registered")
        hiddenSub:SetText("Back")
        eq(hiddenSub.text, "Avast")

        -- Scheduled routine applyWidgetOverrides MUST NOT revert hiddenSub back to English!
        text.applyWidgetOverrides()
        eq(fit.text, "Rigging")
        eq(common.text, "Shanties")
        eq(hiddenSub.text, "Avast")

        -- If the game resets the widget back to English, a routine pass re-applies the override.
        fit.text = "Settings"
        text.applyWidgetOverrides()
        eq(fit.text, "Rigging")

        -- SetLanguageByIndex post-hook is registered and refreshes overrides cleanly.
        local langHook = engine.hooks["/Script/Bacchus.BCS_UserSettingsSubsystem:SetLanguageByIndex"]
        truthy(langHook and langHook.post, "SetLanguageByIndex post-hook registered")
        fit.text = "Settings"
        langHook.post()
        eq(fit.text, "Rigging")

        -- Explicit restore DOES return all subclasses back to English.
        truthy(h:restore())
        eq(fit.text, "Settings")
        eq(common.text, "Audio")
        eq(hiddenSub.text, "Back")
    end)
end)

test("text: RefreshLocalizeTextData pushes custom language natively and skips widget SetText hooks", function()
    local text = newText()
    local uiAsset = textObject("UI", fakeArray({
        arrayTextRow("KEY_SETTINGS", "Settings"),
        arrayTextRow("KEY_BACK", "Back"),
    }))
    local refreshed = {}
    local savedRefresh = rawget(_G, "RefreshLocalizeTextData")
    _G.RefreshLocalizeTextData = function(obj)
        refreshed[#refreshed + 1] = obj
        return true
    end
    local engine = {
        assets = { DA_LocalizeTextData_UI = uiAsset },
        widgets = {},
        manualDelays = true,
    }
    local ok, err = pcall(function()
        withEngine(engine, function()
            local t = facade(text, makeMod("MyMod", "en"))
            local h = assert(t.registerBundle({
                language = { code = "pirate", name = "Pirate" },
                overrides = {
                    KEY_SETTINGS = { pirate = "Rigging" },
                    KEY_BACK = { pirate = "Avast" },
                },
            }))
            truthy(t.setLanguage("pirate"))

            -- Native refresh was invoked with DA_LocalizeTextData_UI.
            truthy(#refreshed >= 1, "RefreshLocalizeTextData called on activation")
            eq(refreshed[#refreshed], uiAsset)

            -- No TextBlock/RichTextBlock SetText hooks or widget notifiers installed!
            eq(engine.hooks["/Script/UMG.TextBlock:SetText"], nil)
            eq(engine.hooks["/Script/UMG.RichTextBlock:SetText"], nil)
            truthy(engine.hooks["/Script/Bacchus.BCS_UserSettingsSubsystem:SetLanguageByIndex"] ~= nil)

            -- Active custom language reads Pirate; base English reads remain pristine.
            eq(t.get("KEY_SETTINGS", "pirate"), "Rigging")
            eq(t.get("KEY_SETTINGS", "en"), "Settings")
            local enByKey = {}
            for _, row in ipairs(t.entries("en")) do enByKey[row.key] = row.text end
            eq(enByKey.KEY_SETTINGS, "Settings")
            eq(enByKey.KEY_BACK, "Back")

            -- Restore writes originals back and triggers RefreshLocalizeTextData again.
            local beforeRestore = #refreshed
            truthy(h:restore())
            truthy(#refreshed > beforeRestore, "RefreshLocalizeTextData called on restore")
            eq(t.get("KEY_SETTINGS", "en"), "Settings")
        end)
    end)
    _G.RefreshLocalizeTextData = savedRefresh
    if not ok then error(err, 0) end
end)

test("text: reloaded LocalizeTextData asset re-applies custom overrides and calls RefreshLocalizeTextData", function()
    local text = newText()
    local refreshed = {}
    local savedRefresh = _G.RefreshLocalizeTextData
    _G.RefreshLocalizeTextData = function(obj)
        refreshed[#refreshed + 1] = obj
        return true
    end
    local function makeBattleAsset()
        local r = fakeArray({
            arrayTextRow("BTL_LOCK_IN", "Lock In"),
            arrayTextRow("BTL_CHANGE", "Change"),
        })
        return textObject("Battle", r), r
    end
    local asset1, rows1 = makeBattleAsset()
    local engine = {
        assets = { DA_LocalizeTextData_Battle = asset1 },
        widgets = {},
        manualDelays = true,
    }
    local ok, err = pcall(function()
        withEngine(engine, function()
            local t = facade(text, makeMod("MyMod", "en"))
            assert(t.registerBundle({
                language = { code = "pirate", name = "Pirate" },
                overrides = {
                    BTL_LOCK_IN = { pirate = "Make Fast" },
                    BTL_CHANGE = { pirate = "Swap 'Em" },
                },
            }))
            truthy(t.setLanguage("pirate"))
            eq(#refreshed, 1)
            eq(refreshed[1], asset1)
            eq(rows1[1].Texts[2], "Make Fast")

            -- Simulate UE GC/reload returning a brand-new asset instance with vanilla English rows.
            local asset2, rows2 = makeBattleAsset()
            engine.assets.DA_LocalizeTextData_Battle = asset2
            asset1.IsValid = function() return false end
            -- ensureGroup() re-applies overrides on reload automatically, so the second pass inside syncLiveOverrides sees 0 delta.
            eq(text.syncLiveOverrides(), 0)
            eq(#refreshed, 2)
            eq(refreshed[2], asset2)
            eq(rows2[1].Texts[2], "Make Fast")
            eq(rows2[2].Texts[2], "Swap 'Em")

            -- Simulate silent PostLoad deserialization resetting live rows in place.
            rows2[1].Texts[2] = "Lock In"
            rows2[2].Texts[2] = "Change"
            eq(text.syncLiveOverrides(), 2)
            eq(#refreshed, 3)
            eq(refreshed[3], asset2)
            eq(rows2[1].Texts[2], "Make Fast")
            eq(rows2[2].Texts[2], "Swap 'Em")
        end)
    end)
    _G.RefreshLocalizeTextData = savedRefresh
    if not ok then error(err, 0) end
end)
