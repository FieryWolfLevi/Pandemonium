local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.text: Mod.text, read/write access to the game's localized text tables.
--
-- The game keeps every UI/dialogue line in standalone data assets:
--   /Game/Bacchus/Text/DA_LocalizeTextData_<Group>
-- In game 1.0.1 each LocalizeTexts row has a Key and a Texts array
-- in the order specified by the asset’s Languages array.
-- Also support map-backed tables and alternate row layouts.
local log = require("core.log")
local shaping = require("api.text_shaping")
local engine = require("api.engine_util")

local M = {}

---------------------------------------------------------------------------------------------------
-- game facts
---------------------------------------------------------------------------------------------------
M.GROUPS = {
    "Battle", "BarTalk", "Bar_Femme", "Bar_Souls", "Drink", "EndingCall", "Event", "FamRule",
    "Help", "Item", "Past", "SoulsSkill", "System", "Trick", "Trophy", "UI", "DEMO",
}

M.LANGUAGES = {
    "ja", "en", "zh-hans", "zh-hant", "ko", "fr", "de", "pl", "ru", "pt-br", "es", "es-419",
    "it", "tr", "th",
}

M.LANGUAGE_NAMES = {
    ja = "日本語",
    en = "English",
    ["zh-hans"] = "简体中文",
    ["zh-hant"] = "繁體中文",
    ko = "한국어",
    fr = "Français",
    de = "Deutsch",
    pl = "Polski",
    ru = "Русский",
    ["pt-br"] = "Português (Brasil)",
    es = "Español",
    ["es-419"] = "Español (Latinoamérica)",
    it = "Italiano",
    tr = "Türkçe",
    th = "ไทย",
}

M.ASSET_FMT = "/Game/Bacchus/Text/DA_LocalizeTextData_%s"

local PATHS = {
    class = "/Script/LocalizeSystem.LocalizeTextData", -- untested (class path from the cooked asset)
    map = { "LocalizeTexts", "Texts", "LocalizeText", "TextData", "TextMap", "TextsMap",
        "LocalizeTextData", "Rows", "Data" }, -- untested (property candidates)
    languages = { "Languages", "LanguageCodes", "Language", "Langs" }, -- untested
    rowArray = { "Texts", "LocalizedTexts", "LocalizeTexts", "LocalizedText", "Text",
        "Strings", "Values", "Languages", "Items" }, -- untested (row struct array field)
}

-- Candidate field names for a row struct that stores one field per language.
local LANGUAGE_FIELDS = {
    ja = { "ja", "JA", "Jp", "JP", "Japanese", "LocalizedText_JP", "LocalizedText_JA", "Text_JP", "Text_JA" },
    en = { "en", "EN", "English", "LocalizedText_EN", "Text_EN" },
    ["zh-hans"] = { "zh-hans", "zh_hans", "ZH_HANS", "ChineseSimplified", "LocalizedText_ZH_CN", "LocalizedText_ZH_HANS", "Text_ZH_CN", "Text_ZH_HANS" },
    ["zh-hant"] = { "zh-hant", "zh_hant", "ZH_HANT", "ChineseTraditional", "LocalizedText_ZH_TW", "LocalizedText_ZH_HANT", "Text_ZH_TW", "Text_ZH_HANT" },
    ko = { "ko", "KO", "Korean", "LocalizedText_KO", "Text_KO" },
    fr = { "fr", "FR", "French", "LocalizedText_FR", "Text_FR" },
    de = { "de", "DE", "German", "LocalizedText_DE", "Text_DE" },
    pl = { "pl", "PL", "Polish", "LocalizedText_PL", "Text_PL" },
    ru = { "ru", "RU", "Russian", "LocalizedText_RU", "Text_RU" },
    ["pt-br"] = { "pt-br", "pt_br", "PT_BR", "Portuguese", "LocalizedText_PT_BR", "Text_PT_BR" },
    es = { "es", "ES", "Spanish", "LocalizedText_ES", "Text_ES" },
    ["es-419"] = { "es-419", "es_419", "ES_419", "LatinSpanish", "LocalizedText_ES_419", "Text_ES_419" },
    it = { "it", "IT", "Italian", "LocalizedText_IT", "Text_IT" },
    tr = { "tr", "TR", "Turkish", "LocalizedText_TR", "Text_TR" },
    th = { "th", "TH", "Thai", "LocalizedText_TH", "Text_TH" },
}
PATHS.languageFields = LANGUAGE_FIELDS

-- module-wide discovery cache (all text assets share one class/layout)
local S = {
    assets = {},
    rowShape = nil,
    keyKind = nil,
    version = 0,
    customLanguages = {},    -- code -> { code, name, nativeName, rtl, fallback, font, owners = {} }
    customLanguageOrder = {},
    activeLanguage = nil,    -- runtime locale override (string or nil)
    overrides = {},          -- key -> { { langs = {}, group = string|nil, modId = id }, ... }
    overrideGroups = {},     -- key -> canonical group used for live row writes
    liveRows = {},           -- group -> key -> { lang, original } live LocalizeTextData writes
    modEntries = {},         -- key -> { langs = {}, group = string, modId = id }
    languageListeners = {},  -- array of { fn, alive, modId }
    localizedTextHooked = nil,
    engineCulture = nil,     -- engine culture before the first setLanguage switch
    widgetBinds = {},        -- widget full name -> { widget, key, group, applied }
    widgetApplyPending = false,
    widgetHook = false,
    widgetSuppress = false,   -- set while this module calls widget:SetText itself
    widgetMap = nil,          -- cached source -> override entry map for the active language
    widgetMapKey = nil,
    widgetAppliedKey = nil,   -- lang|gameLang|version of the last applied widget pass
    nativeLocalizeSynced = false, -- true once RefreshLocalizeTextData succeeded
    nativeLocalizeFailed = false, -- true if RefreshLocalizeTextData errored
    nativeLocalizeLogged = false, -- true once native refresh status has been logged
    nativeLocalizeWarned = false, -- true once native refresh failure has been logged
    cachedCulture = nil,          -- cached KismetInternationalizationLibrary:GetCurrentLanguage()
    cachedCultureLib = nil,
    pendingGroupSync = {},        -- group -> true while post-PostLoad re-sync timers are armed
    settingsHooked = false,       -- post-hook on BCS_UserSettingsSubsystem:SetLanguageByIndex
    injectedButtons = {},    -- array of { widget, button, code }
}

---------------------------------------------------------------------------------------------------
-- pure helpers
---------------------------------------------------------------------------------------------------
local function trim(s) return (tostring(s):match("^%s*(.-)%s*$")) end

-- Any game/culture spelling -> one of M.LANGUAGES, or nil.
function M.normalizeLanguage(code)
    if type(code) ~= "string" then return nil end
    local c = code:gsub("_", "-"):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if c == "" then return nil end
    for _, lang in ipairs(M.LANGUAGES) do
        if c == lang then return lang end
    end
    -- Chinese: script/region variants must map before the generic base check.
    if c:match("^zh%-hans") or c == "zh-cn" or c == "zh-sg" then return "zh-hans" end
    if c:match("^zh%-hant") or c == "zh-tw" or c == "zh-hk" or c == "zh-mo" then return "zh-hant" end
    if c:match("^zh") then return "zh-hans" end
    -- Portuguese: the game only ships pt-br.
    if c:match("^pt") then return "pt-br" end
    -- Spanish: es-419 is Latin American Spanish, the rest is Spain Spanish.
    if c:match("^es%-419") or c == "es-419" then return "es-419" end
    if c:match("^es") then return "es" end
    -- Everything else: exact base language (`ja-JP`, `ko-KR`, ...).
    local base = c:match("^(%a+)")
    for _, lang in ipairs(M.LANGUAGES) do
        if base == lang then return lang end
    end
    return nil
end

-- Normalizes any BCP-47/locale code (vanilla or custom, e.g. "uk", "uk_UA", "ar-SA").
function M.normalizeAnyLanguage(code)
    local builtin = M.normalizeLanguage(code)
    if builtin then return builtin end
    if type(code) ~= "string" then return nil end
    local c = code:gsub("_", "-"):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if c == "" then return nil end
    if c:match("^[a-z0-9]") and c:match("[a-z0-9]$") and not c:find("[^a-z0-9%-]") and not c:find("%-%-") then
        return c
    end
    return nil
end

function M.isRtlLanguage(code)
    local custom = S.customLanguages[M.normalizeAnyLanguage(code) or ""]
    if custom and custom.rtl ~= nil then return custom.rtl == true end
    return shaping.isRtlLanguage(code)
end

-- Replaces {{name}}, {name}, {0}/{1}, and positional %s/%d/%f tokens when args is provided.
function M.interpolate(str, args)
    if type(str) ~= "string" or type(args) ~= "table" then return str end
    local function lookupToken(rawKey)
        local key = trim(rawKey)
        local num = tonumber(key)
        if num ~= nil and args[num] ~= nil then return tostring(args[num]) end
        if args[key] ~= nil then return tostring(args[key]) end
        return nil
    end
    local out = str:gsub("{{%s*([%w_]+)%s*}}", function(k) return lookupToken(k) end)
    out = out:gsub("{([%w_]+)}", function(k) return lookupToken(k) end)
    if #args > 0 and out:find("%%") then
        local idx = 0
        out = out:gsub("%%([%d%$%-%+#0%.]*[diouxXeEfFgGcs])", function(body)
            local pos, rest = body:match("^(%d+)%$(.*)$")
            local argIdx
            if pos then
                argIdx = tonumber(pos)
            else
                idx = idx + 1
                argIdx = idx
                rest = body
            end
            local val = argIdx and args[argIdx]
            if val == nil then return nil end
            local ok, formatted = pcall(string.format, "%" .. rest, val)
            if ok then return formatted end
            return tostring(val)
        end)
    end
    return out
end

function M.shape(str, lang, opts)
    return shaping.shape(str, lang, opts)
end

-- Canonical group spelling, case-insensitive; nil when it is not one of the 17 groups.
function M.canonicalGroup(group)
    if type(group) ~= "string" then return nil end
    local g = trim(group):lower()
    for _, name in ipairs(M.GROUPS) do
        if name:lower() == g then return name end
    end
    return nil
end

function M.prefixFor(modId)
    return tostring(modId or ""):upper() .. "_"
end

function M.hasModPrefix(modId, key)
    if type(key) ~= "string" or key == "" then return false end
    local prefix = M.prefixFor(modId)
    return key:sub(1, #prefix) == prefix
end

-- Validates {en=..., ja=...} and fills missing languages from en. Returns a new
-- canonical table, or nil, err.
function M.normalizeLanguages(langs)
    if type(langs) ~= "table" then return nil, "text must be an object of language strings" end
    local en = langs.en
    if type(en) ~= "string" or en == "" then return nil, "en is required and must be a non-empty string" end
    local out = {}
    for k, v in pairs(langs) do
        local code = M.normalizeLanguage(k)
        if code then
            if type(v) ~= "string" then return nil, "language '" .. code .. "' must be a string" end
            out[code] = v
        else
            return nil, "unknown language '" .. tostring(k) .. "' (expected " .. table.concat(M.LANGUAGES, ", ") .. ")"
        end
    end
    for _, code in ipairs(M.LANGUAGES) do
        if out[code] == nil or out[code] == "" then out[code] = en end
    end
    return out
end

-- Best effort: the game's current culture via KismetInternationalizationLibrary.
function M.detectGameLanguage()
    local sf = rawget(_G, "StaticFindObject")
    if type(sf) ~= "function" then return nil end
    local ok, res = pcall(function()
        local lib = sf("/Script/Engine.Default__KismetInternationalizationLibrary")
        if not lib or not lib:IsValid() then return nil end
        local v = lib:GetCurrentLanguage()
        if type(v) ~= "string" then v = v:ToString() end
        return v
    end)
    if ok and type(res) == "string" and res ~= "" then return res end
    return nil
end

-- Parses the optional JSON file format. Accepts:
--   [ {group="System", key="MYMOD_HI", en="Hi", ja="..."} , ... ]
--   { "text": [ ... ] } / { "rows": [ ... ] } / { "entries": [ ... ] }
--   { "System": { "MYMOD_HI": { en="Hi" } } }                 (group -> key -> langs)
-- Returns a list of {group, key, langs}, or nil, err.
function M.rowsFromJson(data)
    if type(data) ~= "table" then return nil, "text file must be a JSON object or array" end

    local function languageTable(t)
        local langs = {}
        if type(t.text) == "table" then
            for k, v in pairs(t.text) do langs[k] = v end
        end
        for k, v in pairs(t) do
            if M.normalizeLanguage(k) and type(v) == "string" then langs[k] = v end
        end
        return langs
    end

    local function entry(t, group, key)
        if type(t) ~= "table" then return nil end
        group = group or t.group
        key = key or t.key
        if type(group) ~= "string" or type(key) ~= "string" or key == "" then return nil end
        local langs = languageTable(t)
        if type(langs.en) ~= "string" or langs.en == "" then return nil end
        return { group = group, key = key, langs = langs }
    end

    local out = {}
    local function add(t, group, key)
        local e = entry(t, group, key)
        if e then out[#out + 1] = e end
    end

    local function addList(list, group)
        if type(list) ~= "table" then return end
        for i, t in ipairs(list) do
            local e = entry(t, group)
            if e then out[#out + 1] = e end
        end
    end

    if #data > 0 then
        addList(data)
    else
        local list = data.text or data.rows or data.entries
        if type(list) == "table" and #list > 0 then
            addList(list, data.group or data.defaultGroup)
        else
            local defaultGroup = data.group or data.defaultGroup
            for g, value in pairs(data) do
                if g ~= "text" and g ~= "rows" and g ~= "entries" and g ~= "group" and g ~= "defaultGroup"
                    and type(value) == "table" then
                    local group = M.canonicalGroup(g)
                    if group then
                        if value.en ~= nil or (type(value.text) == "table" and value.text.en ~= nil) then
                            add(value, group)
                        else
                            for key, row in pairs(value) do
                                if type(key) == "string" and type(row) == "table" then
                                    add(row, group, key)
                                end
                            end
                        end
                    elseif defaultGroup then
                        -- flat object: { "group": "System", "MYMOD_HI": {...} }
                        if type(value) == "table" then add(value, defaultGroup, g) end
                    end
                end
            end
        end
    end

    if #out == 0 then return nil, "no text rows found (need group, key, en and optional language strings)" end
    return out
end

---------------------------------------------------------------------------------------------------
-- live engine helpers
---------------------------------------------------------------------------------------------------
local function isObject(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function kindOf(v)
    if v == nil then return nil end
    local ok, s = pcall(tostring, v)
    if not ok or type(s) ~= "string" then return nil end
    if s:match("^TMap%(") then return "map" end
    if s:match("^TArray%(") then return "array" end
    if s == "TStruct" then return "struct" end
    if s:match("^RemoteUnrealParam") then return "param" end
    return nil
end

local function unwrap(v)
    if v == nil then return nil end
    if type(v) == "userdata" or type(v) == "table" then
        local ok, got = pcall(function() return v:get() end)
        if ok and got ~= nil and got ~= v then return got end
    end
    return v
end

local function textOf(v)
    if v == nil then return nil end
    local t = type(v)
    if t == "string" then return v end
    if t == "number" then return tostring(v) end
    if t == "userdata" or t == "table" then
        local ok, s = pcall(function() return v:ToString() end)
        if ok and type(s) == "string" then return s end
        local ok2, n = pcall(function() return v:GetName() end)
        if ok2 and type(n) == "string" then return n end
    end
    return nil
end

local function field(obj, name)
    if obj == nil then return nil end
    local ok, v = pcall(function() return obj[name] end)
    if ok then return v end
    return nil
end

local function arrayValues(arr)
    local out = {}
    if arr == nil then return out end
    local ok, n = pcall(function() return arr:GetArrayNum() end)
    if not ok or type(n) ~= "number" then return out end
    for i = 1, n do
        local ok2, v = pcall(function() return arr[i] end)
        if ok2 then out[i] = textOf(v) end
    end
    return out
end

local function validMeta(meta)
    return meta ~= nil and isObject(meta.obj) and kindOf(meta.map) == (meta.array and "array" or "map")
end

local function keyKindOf(k)
    if type(k) == "string" then return "string" end
    if k ~= nil then return "name" end
    return nil
end

-- One-time scan used when a mod adds a row before any row has been read. Text
-- maps can be large, but this runs at most once per layout (S.rowShape).
local function firstEntry(map)
    local firstKey, firstValue
    local ok = pcall(function()
        map:ForEach(function(k, v)
            if firstKey == nil then
                firstKey, firstValue = unwrap(k), unwrap(v)
            end
        end)
    end)
    if not ok then return nil end
    return firstKey, firstValue
end

local function detectRowShape(row)
    local k = kindOf(row)
    if k == "array" then return { shape = "array" } end
    if k == "struct" then
        for _, name in ipairs(PATHS.rowArray) do
            local v = field(row, name)
            if kindOf(v) == "array" then
                return { shape = "struct-array", rowField = name }
            end
        end
        local fields = {}
        for _, lang in ipairs(M.LANGUAGES) do
            for _, name in ipairs(PATHS.languageFields[lang] or {}) do
                local v = field(row, name)
                if v ~= nil then
                    fields[lang] = name
                    break
                end
            end
        end
        if next(fields) then return { shape = "struct-fields", fields = fields } end
        return { shape = "struct-unknown" }
    end
    return nil
end

local function detectShapeFromMap(meta)
    if meta.shape then return end
    local firstKey, firstValue = firstEntry(meta.map)
    if firstKey ~= nil and meta.keyKind == nil then meta.keyKind = keyKindOf(firstKey) end
    if firstValue ~= nil then
        local shape = detectRowShape(firstValue)
        if shape then
            meta.shape = shape
            S.rowShape = shape
        end
    end
end

local function languageCodes(obj, row)
    for _, name in ipairs(PATHS.languages) do
        local v = field(obj, name)
        if kindOf(v) == "array" then
            local vals = arrayValues(v)
            if #vals > 0 then
                local codes, seen = {}, {}
                local valid = true
                for i, raw in ipairs(vals) do
                    local code = M.normalizeLanguage(raw)
                    if not code or seen[code] then valid = false; break end
                    seen[code] = true
                    codes[i] = code
                end
                if valid and seen.en then return codes end
            end
        end
    end
    -- fall back to the documented order
    local codes = {}
    for i, code in ipairs(M.LANGUAGES) do codes[i] = code end
    return codes
end

local function rowValues(row, meta)
    local shape = meta.shape
    if not shape then
        shape = detectRowShape(row)
        if shape then meta.shape = shape end
    end
    if not shape then return {} end
    if shape.shape == "array" then return arrayValues(row) end
    if shape.shape == "struct-array" then return arrayValues(field(row, shape.rowField)) end
    if shape.shape == "struct-unknown" then
        for _, name in ipairs(PATHS.rowArray) do
            local v = field(row, name)
            if kindOf(v) == "array" then
                meta.shape = { shape = "struct-array", rowField = name }
                return arrayValues(v)
            end
        end
        local found = detectRowShape(row)
        if found and found.shape == "struct-fields" then meta.shape = found; return {} end
    end
    return {}
end

local function rowValue(row, lang, meta)
    local shape = meta.shape
    if not shape then
        shape = detectRowShape(row)
        if shape then meta.shape = shape end
    end
    if not shape then return nil end
    if shape.shape == "struct-fields" then
        local name = shape.fields[lang]
        if not name then return nil end
        return textOf(field(row, name))
    end
    local idx = meta.index and meta.index[lang]
    if meta.array then
        if idx then return textOf(field(field(row, "Texts"), idx)) end
        return nil
    end
    local values = rowValues(row, meta)
    if idx then return values[idx] end
    return nil
end

local function rowText(row, lang, meta)
    local value = rowValue(row, lang, meta)
    if (value == nil or value == "") and lang ~= "en" then
        value = rowValue(row, "en", meta)
    end
    if value == "" then return nil end
    return value
end

local function makeIndex(codes)
    local index = {}
    for i, code in ipairs(codes) do index[code] = i end
    return index
end

-- Loads one group asset. Returns a metadata table or nil, err.
local function loadGroup(group, debug)
    local path = string.format(M.ASSET_FMT, group)
    local obj
    local load = rawget(_G, "LoadAsset")
    if type(load) == "function" then
        local ok, got = pcall(load, path)
        if ok and isObject(got) then obj = got end
    end
    if not obj then
        local sf = rawget(_G, "StaticFindObject")
        if type(sf) == "function" then
            local name = path:match("([^/]+)$")
            local ok, got = pcall(sf, path .. "." .. name)
            if ok and isObject(got) then obj = got end
        end
    end

    local mapName, map
    local function tryMap(name)
        local v = field(obj, name)
        if kindOf(v) == "map" or (name == "LocalizeTexts" and kindOf(v) == "array") then mapName, map = name, v; return true end
        return false
    end
    for _, name in ipairs(PATHS.map) do
        if tryMap(name) then break end
    end
    -- If a reflection inspector from api.debug is present, use it to find the
    -- first TMap property without relying on the candidate list.
    if obj and not map and debug and type(debug.inspect) == "function" then
        local ok, dump = pcall(debug.inspect, obj)
        if ok and type(dump) == "string" then
            for line in dump:gmatch("[^\r\n]+") do
                local name = line:match("^%s*([%w_]+)%s+.*TMap")
                    or line:match("TMap[^%w_]*([%w_]+)")
                if name and not map and tryMap(name) then break end
            end
        end
    end
    if not map then return nil, "no localization rows on " .. path end

    local meta = {
        group = group, obj = obj, map = map, mapName = mapName,
        keyKind = S.keyKind, shape = S.rowShape,
    }
    if kindOf(map) == "array" then
        meta.array = true
        meta.shape = { shape = "struct-array", rowField = "Texts" }
    end
    meta.langCodes = languageCodes(obj, nil)
    meta.index = makeIndex(meta.langCodes)
    return meta
end

-- Forward declaration: ensureGroup reapplies active overrides after a lazy asset load.
local applyLiveGroup

-- Returns cached metadata, reloading when the asset object went away.
local function ensureGroup(group, debug, warnOnce)
    local meta = S.assets[group]
    if validMeta(meta) then return meta end
    S.assets[group] = nil
    S.liveRows[group] = nil
    local fresh, err = loadGroup(group, debug)
    if not fresh then
        warnOnce("asset:" .. group, "text table %s unavailable: %s", group, tostring(err))
        return nil, err
    end
    S.assets[group] = fresh
    -- The asset can be loaded lazily after the bundle was registered; apply any
    -- active override for this group now so the first read already sees it.
    pcall(applyLiveGroup, group, fresh)
    return fresh
end

local function originalValueIfCustom(group, key, lang)
    local rows = group and S.liveRows[group]
    local rec = rows and rows[key]
    if rec and rec.forCustom and rec.lang == lang and rec.original ~= nil then
        return rec.original
    end
    return nil
end

-- Private UI shortcut. Never return another line if a game update moves a row.
-- The caller falls back to the normal indexed lookup for other layouts.
function M.readHint(group, index, key, language)
    local orig = originalValueIfCustom(group, key, language)
    if orig ~= nil then return orig end
    local meta = ensureGroup(group, nil, function() end)
    if not meta or not meta.array then return nil end
    local ok, value = pcall(function()
        if index < 1 or index > meta.map:GetArrayNum() then return nil end
        local row = meta.map[index]
        if textOf(field(row, "Key")) ~= key then return nil end
        return rowText(unwrap(row), language, meta)
    end)
    if ok then return value end
end

local function makeKey(kind, key)
    if kind == "string" then return key end
    local fname = rawget(_G, "FName")
    if fname ~= nil then
        local ok, v = pcall(fname, key)
        if ok and v ~= nil then return v end
    end
    return key
end

local function keyOrder(meta)
    local out = {}
    local function add(kind)
        for _, existing in ipairs(out) do if existing == kind then return end end
        out[#out + 1] = kind
    end
    if meta.keyKind == "string" then add("string"); add("name")
    elseif meta.keyKind == "name" then add("name"); add("string")
    else add("name"); add("string") end
    return out
end

-- Cache indices only. Resolve the row from the live array on each read.
local function eachRow(meta, visit)
    if not meta.array then return meta.map:ForEach(visit) end
    meta.map:ForEach(function(i, row)
        local key = textOf(field(row, "Key"))
        if key then visit(key, row, i) end
    end)
end

local function mapFind(meta, key)
    if meta.array then
        local ok, row = pcall(function()
            local rows = meta.map
            local count = rows:GetArrayNum()
            if meta.count ~= count then
                local indices = {}
                eachRow(meta, function(id, _, i) indices[id] = i end)
                meta.indices, meta.count = indices, count
            end
            local index = meta.indices[key]
            if index then return rows[index] end
        end)
        if ok then return row end
        return nil
    end
    for _, kind in ipairs(keyOrder(meta)) do
        local k = makeKey(kind, key)
        local ok, value = pcall(function() return meta.map:Find(k) end)
        if ok and value ~= nil then
            meta.keyKind = kind
            S.keyKind = kind
            return value
        end
    end
    return nil
end

--------------------------------------------------------------------------------------------------
-- live LocalizeTextData row overrides
--
-- The shipped assets store LocalizeTexts as TArray<FLocalizeText>, not a TMap. Every row has a
-- Key and one FString per entry in the asset's Languages array, so an override for a language the
-- asset already carries can be written into the live array and restored byte-for-byte.
--------------------------------------------------------------------------------------------------
-- The language used for live overrides: the explicit setLanguage() value, or the game's culture.
-- A registered custom language keeps the engine culture and is served by the hook/widget layer,
-- so it never writes into a base-language asset column.
function M.effectiveLanguage()
    if S.activeLanguage then
        return S.activeLanguage, S.customLanguages[S.activeLanguage] ~= nil
    end
    return M.normalizeLanguage(M.detectGameLanguage()) or "en", false
end

-- Applies the active language's overrides to every loaded LocalizeTextData asset and restores
-- rows that no longer have a matching override. Returns the number of rows changed.
function M.syncLiveOverrides()
    local lang = M.effectiveLanguage()
    local desiredGroups = {}
    if lang then
        for key, stack in pairs(S.overrides) do
            if #stack > 0 then
                local group = S.overrideGroups[key] or stack[#stack].group
                if not group then
                    group = M.locateOverrideGroup(key)
                end
                if group then desiredGroups[group] = true end
            end
        end
    end
    for group in pairs(S.liveRows) do desiredGroups[group] = true end
    local changed = 0
    for group in pairs(desiredGroups) do
        local meta = ensureGroup(group, nil, function() end)
        if meta then changed = changed + (applyLiveGroup(group, meta) or 0) end
    end
    return changed
end

-- Finds the canonical group for an override key the bundle did not name. The search is cached in
-- S.overrideGroups so it runs at most once per key.
function M.locateOverrideGroup(key)
    local cached = S.overrideGroups[key]
    if cached then return cached end
    for _, group in ipairs(M.GROUPS) do
        local meta = ensureGroup(group, nil, function() end)
        if meta and mapFind(meta, key) ~= nil then
            S.overrideGroups[key] = group
            return group
        end
    end
    return nil
end

local function chainFor(lang)
    local chain, seen = {}, {}
    local function push(c)
        if type(c) == "string" and c ~= "" and not seen[c] then
            seen[c] = true
            chain[#chain + 1] = c
        end
    end
    push(lang)
    local base = type(lang) == "string" and lang:match("^(%a+)%-") or nil
    if base then push(base) end
    local custom = S.customLanguages[lang] or (base and S.customLanguages[base])
    if custom and custom.fallback then push(custom.fallback) end
    push("en")
    return chain
end

local function langsValue(langs, lang)
    for _, code in ipairs(chainFor(lang)) do
        local v = langs[code]
        if type(v) == "string" and v ~= "" then return v end
    end
    return nil
end

-- Effective override string for a key (top of the per-mod stack wins).
local function overrideValue(key, lang)
    local stack = S.overrides[key]
    if not stack then return nil end
    for _, code in ipairs(chainFor(lang)) do
        for i = #stack, 1, -1 do
            local v = stack[i].langs[code]
            if type(v) == "string" and v ~= "" then return v end
        end
    end
    return nil
end

local function modEntryValue(key, lang)
    local entry = S.modEntries[key]
    if not entry then return nil end
    return langsValue(entry.langs, lang)
end

local function arrayTexts(meta, key)
    local found = mapFind(meta, key)
    if not found then return nil, "localization row is missing" end
    local row = unwrap(found)
    local texts = field(row, "Texts")
    if kindOf(texts) ~= "array" then
        for _, name in ipairs(PATHS.rowArray) do
            local candidate = field(row, name)
            if kindOf(candidate) == "array" then texts = candidate; break end
        end
    end
    if kindOf(texts) ~= "array" then return nil, "row has no Texts array" end
    return texts
end

local function writeLiveRow(meta, key, lang, value, forCustom)
    if not meta or not meta.array then return false, "live row writes need an array-backed asset" end
    local idx = meta.index[lang]
    if not idx then
        return false, "language '" .. tostring(lang) .. "' is not a column of this LocalizeTextData"
    end
    local texts, terr = arrayTexts(meta, key)
    if not texts then return false, terr end
    local group = meta.group
    local existing = S.liveRows[group] and S.liveRows[group][key]
    local original
    if existing and existing.lang == lang and existing.original ~= nil then
        original = existing.original
    else
        original = textOf(field(texts, idx))
    end
    local ok, werr = pcall(function() texts[idx] = value end)
    if not ok then return false, tostring(werr) end
    if textOf(field(texts, idx)) ~= value then return false, "row value did not stick" end
    S.liveRows[group] = S.liveRows[group] or {}
    S.liveRows[group][key] = { lang = lang, original = original, value = value, forCustom = forCustom == true }
    return true
end

local function restoreLiveRow(group, key)
    local rows = S.liveRows[group]
    local rec = rows and rows[key]
    if not rec then return true end
    local meta = S.assets[group]
    if meta and validMeta(meta) then
        local texts = arrayTexts(meta, key)
        local idx = meta.index[rec.lang]
        if texts and idx then
            local target = rec.original or ""
            pcall(function() texts[idx] = target end)
        end
    end
    rows[key] = nil
    if next(rows) == nil then S.liveRows[group] = nil end
    return true
end

local function nativeLocalizeAvailable()
    return type(rawget(_G, "RefreshLocalizeTextData")) == "function" and not S.nativeLocalizeFailed
end

-- Writes the desired overrides for one group and restores rows this group no longer needs.
-- When RefreshLocalizeTextData is available, custom-language overrides are written into the active
-- game-language column (tracked with `forCustom = true` so base-language Mod.text.get/entries still
-- return the original text) and pushed natively through ULocalizeTextData::RegisterLocalizeTexts.
-- Without RefreshLocalizeTextData (fallback widget mode), custom-language overrides stay out of
-- base-language asset columns so base readers are untouched.
applyLiveGroup = function(group, meta)
    local active, custom = M.effectiveLanguage()
    local gameLang = M.normalizeLanguage(M.detectGameLanguage()) or "en"
    local useNative = nativeLocalizeAvailable()
    local lookupLang = (useNative and active) or ((active and not custom) and active or gameLang)
    local column = (active and not custom and meta.index[active]) and active
        or (meta.index[gameLang] and gameLang or "en")
    local desired = {}
    for key, stack in pairs(S.overrides) do
        if #stack > 0 then
            local entryGroup = S.overrideGroups[key]
            if entryGroup == nil then
                if stack[#stack].group then
                    entryGroup = stack[#stack].group
                elseif mapFind(meta, key) ~= nil then
                    -- The bundle did not name a group; this asset owns the key.
                    entryGroup = group
                end
                if entryGroup then S.overrideGroups[key] = entryGroup end
            end
            if entryGroup == group then
                local value = overrideValue(key, lookupLang)
                if value and meta.index[column] then
                    desired[key] = { value = value, column = column }
                end
            end
        end
    end
    local changed = 0
    local rows = S.liveRows[group]
    local wantCustom = useNative and custom == true
    -- Drift probe: if UE reloaded/deserialized the asset out from under us,
    -- the recorded row's live value will no longer match what we wrote.
    if rows then
        for key, entry in pairs(desired) do
            local rec = rows[key]
            if rec and rec.lang == entry.column and rec.value == entry.value and rec.forCustom == wantCustom then
                local texts = arrayTexts(meta, key)
                local idx = meta.index[entry.column]
                local liveVal = (texts and idx) and textOf(field(texts, idx)) or nil
                if liveVal ~= entry.value then
                    S.liveRows[group] = nil
                    rows = nil
                end
                break
            end
        end
    end
    if rows then
        for key in pairs(rows) do
            if desired[key] == nil then
                restoreLiveRow(group, key)
                changed = changed + 1
            end
        end
    end
    for key, entry in pairs(desired) do
        local rec = S.liveRows[group] and S.liveRows[group][key]
        if not rec or rec.lang ~= entry.column or rec.value ~= entry.value or rec.forCustom ~= wantCustom then
            -- Restore the previous language column first so switching languages cannot leave a
            -- stale override behind in the old column.
            if rec and rec.lang ~= entry.column then restoreLiveRow(group, key) end
            if writeLiveRow(meta, key, entry.column, entry.value, wantCustom) then
                changed = changed + 1
            end
        end
    end
    if changed > 0 then
        S.version = S.version + 1
        if useNative and isObject(meta.obj) then
            local ok, res = pcall(rawget(_G, "RefreshLocalizeTextData"), meta.obj)
            if ok and res == true then
                S.nativeLocalizeSynced = true
                pcall(engine.pinObject, meta.obj)
                if not S.nativeLocalizeLogged then
                    S.nativeLocalizeLogged = true
                    if log and type(log.info) == "function" then
                        pcall(log.info, "[text] native localization refresh active (%s)", group)
                    end
                end
            else
                S.nativeLocalizeFailed = true
                if not S.nativeLocalizeWarned then
                    S.nativeLocalizeWarned = true
                    if log and type(log.warn) == "function" then
                        pcall(log.warn, "[text] native localization refresh failed (%s): %s", group, tostring(res))
                    end
                end
            end
        end
    end
    return changed
end

--------------------------------------------------------------------------------------------------
-- live widget text + engine culture
--
-- The game resolves its UI text from FText string tables that are baked when the cooked assets
-- load, so mutating a LocalizeTextData row is not visible in game widgets. Overrides therefore
-- also replace the text of live UMG TextBlocks whose current string matches the source row string.
-- Base-language switches change the engine culture through KismetInternationalizationLibrary so
-- the game rebuilds its own UI in that language; registered custom languages keep the game culture
-- and are served by the widget layer (plus the GetLocalizedText hook).
--------------------------------------------------------------------------------------------------
local CULTURE_CODES = {
    ["zh-hans"] = "zh-Hans", ["zh-hant"] = "zh-Hant", ["pt-br"] = "pt-BR", ["es-419"] = "es-419",
}

local function ftext(str)
    local ft = rawget(_G, "FText")
    if type(ft) == "function" then
        local ok, wrapped = pcall(ft, str)
        if ok then return wrapped end
    end
    return str
end

local function engineLibrary()
    local sf = rawget(_G, "StaticFindObject")
    if type(sf) ~= "function" then return nil end
    local ok, lib = pcall(sf, "/Script/Engine.Default__KismetInternationalizationLibrary")
    if ok and isObject(lib) then return lib end
    return nil
end

function M.engineCulture()
    local lib = engineLibrary()
    if not lib then
        S.cachedCulture = nil
        S.cachedCultureLib = nil
        return nil
    end
    if S.cachedCultureLib == lib and S.cachedCulture ~= nil then
        return S.cachedCulture
    end
    local ok, value = pcall(function() return lib:GetCurrentLanguage() end)
    if ok and type(value) == "string" and value ~= "" then
        S.cachedCulture = value
        S.cachedCultureLib = lib
        return value
    end
    return nil
end

function M.setEngineCulture(code)
    local lib = engineLibrary()
    if not lib or type(code) ~= "string" or code == "" then return false end
    local culture = CULTURE_CODES[code] or code
    local ok, res = pcall(function() return lib:SetCurrentLanguage(culture, false) end)
    S.cachedCulture = nil
    S.cachedCultureLib = nil
    return ok and res ~= false
end

local function saveEngineCulture()
    if S.engineCulture == nil then
        S.engineCulture = M.engineCulture() or "en"
    end
end

function M.restoreEngineCulture()
    if S.engineCulture == nil then return false end
    local culture = S.engineCulture
    S.engineCulture = nil
    return M.setEngineCulture(culture)
end

-- FindAllOf in pndm-ue is exact-class-only, so enumerate the TextBlock and RichTextBlock
-- subclasses the game uses (verified in discovery.sqlite).
local WIDGET_CLASSES = {
    "TextBlock",
    "BCS_FitTextBlock",
    "CommonTextBlock",
    "CommonNumericTextBlock",
    "CommonDateTimeTextBlock",
    "RichTextBlock",
    "CommonRichTextBlock",
}
-- RegisterHook and NotifyOnNewObject walk SuperStruct in pndm-ue, so base classes cover subclasses.
local WIDGET_BASE_CLASSES = { "TextBlock", "RichTextBlock" }

local function textBlocks()
    local fao = rawget(_G, "FindAllOf")
    if type(fao) ~= "function" then return {} end
    local out, seen = {}, {}
    for _, cls in ipairs(WIDGET_CLASSES) do
        local ok, list = pcall(fao, cls)
        if ok and type(list) == "table" then
            for _, widget in ipairs(list) do
                if not seen[widget] then
                    seen[widget] = true
                    out[#out + 1] = widget
                end
            end
        end
    end
    return out
end

local function widgetName(widget)
    local ok, name = pcall(function() return widget:GetFullName() end)
    if ok and type(name) == "string" and name ~= "" then return name end
    return nil
end

local function widgetText(widget)
    local ok, value = pcall(function() return widget:GetText():ToString() end)
    if ok and type(value) == "string" then return value end
    return nil
end

local function vanillaText(group, key, lang)
    local rec = group and S.liveRows[group] and S.liveRows[group][key]
    if rec and rec.lang == lang and rec.original ~= nil then return rec.original end
    local meta = group and ensureGroup(group, nil, function() end)
    local found = meta and mapFind(meta, key)
    if not found then return nil end
    local row = unwrap(found)
    return rowValue(row, lang, meta) or rowValue(row, "en", meta)
end

-- Source string -> override entry map for the active language. Shared by the refresh pass and
-- the live TextBlock:SetText hook. Ambiguous source strings (different targets) are false.
local function widgetMapFor(lang, gameLang)
    local cacheKey = tostring(lang) .. "|" .. tostring(gameLang) .. "|" .. tostring(S.version)
    if S.widgetMap and S.widgetMapKey == cacheKey then return S.widgetMap end
    local map = {}
    for key, stack in pairs(S.overrides) do
        if #stack > 0 then
            local target = overrideValue(key, lang)
            if target then
                local group = S.overrideGroups[key] or M.locateOverrideGroup(key)
                if group then
                    local source = vanillaText(group, key, gameLang)
                    if type(source) == "string" and source ~= "" then
                        local entry = { target = target, key = key, group = group }
                        local previous = map[source]
                        if previous == nil then
                            map[source] = entry
                        elseif previous == false then
                            -- Already ambiguous; keep the marker without indexing it.
                        elseif previous.target ~= target then
                            -- Two different keys share this source string; leave widgets alone.
                            map[source] = false
                        elseif previous.key > key then
                            -- Same translation from multiple keys: keep a stable binding owner.
                            map[source] = entry
                        end
                    end
                end
            end
        end
    end
    S.widgetMap = map
    S.widgetMapKey = tostring(lang) .. "|" .. tostring(gameLang) .. "|" .. tostring(S.version)
    return map
end

-- All internal widget writes go through here so the SetText hook never re-translates a restore
-- or a refresh pass.
local function setWidgetText(widget, value)
    local previous = S.widgetSuppress
    S.widgetSuppress = true
    local ok, err = pcall(function() widget:SetText(ftext(value)) end)
    S.widgetSuppress = previous
    return ok, err
end

local function bindWidget(widget, entry, shaped)
    local name = widgetName(widget)
    if not name then return nil end
    S.widgetBinds[name] = { widget = widget, key = entry.key, group = entry.group, applied = shaped }
    return name
end

local function applyWidgetToObject(widget, entry, lang, current)
    local shaped = M.shape(entry.target, lang)
    if shaped == current then return false end
    local ok = setWidgetText(widget, shaped)
    if not ok then return false end
    bindWidget(widget, entry, shaped)
    return true
end

-- Replaces live TextBlock text whose current string equals the vanilla row for an overridden key.
-- Bound widgets are returned to their vanilla text first so a culture switch or restore cannot
-- leave the previous replacement behind.
-- Restores only widgets whose current text is still the text this layer applied. A widget whose
-- content changed independently (a new dialogue line, another UI update) is left alone and its
-- stale binding is released instead of being overwritten.
function M.restoreWidgetOverrides()
    local gameLang = M.normalizeLanguage(M.detectGameLanguage()) or "en"
    local restored = 0
    for name, bind in pairs(S.widgetBinds) do
        local widget = bind.widget
        local current = isObject(widget) and widgetText(widget) or nil
        if current and bind.applied and current == bind.applied then
            local source = vanillaText(bind.group, bind.key, gameLang)
            if type(source) == "string" and source ~= "" and source ~= current then
                if setWidgetText(widget, source) then
                    restored = restored + 1
                    bind.applied = source
                end
            end
            -- Keep the binding for a widget this layer still owns: a later culture switch has to
            -- update the now-literal FText even when no override is active.
        else
            -- The game replaced the content independently; never overwrite it and drop the binding.
            S.widgetBinds[name] = nil
        end
    end
    return restored
end

-- Returns the number of widgets changed.
-- Routine passes (same active language, game language, and override version) do NOT revert bound
-- widgets first, so widgets whose text was already replaced via SetText never flash or jump back
-- to English during scheduled refreshes. Pass { restoreFirst = true } when overrides or the
-- active language actually changed.
function M.applyWidgetOverrides(opts)
    local lang = M.effectiveLanguage()
    local gameLang = M.normalizeLanguage(M.detectGameLanguage()) or "en"
    local currentKey = lang and (tostring(lang) .. "|" .. tostring(gameLang) .. "|" .. tostring(S.version)) or nil
    local needRestore = (opts and opts.restoreFirst == true)
        or (not lang)
        or (S.widgetAppliedKey ~= nil and S.widgetAppliedKey ~= currentKey)
    if needRestore then
        M.restoreWidgetOverrides()
    end
    S.widgetAppliedKey = currentKey
    if not lang then return 0 end
    local map = widgetMapFor(lang, gameLang)
    if next(map) == nil then return 0 end
    local applied, seen = 0, {}
    local function tryApply(widget)
        if not isObject(widget) or seen[widget] then return end
        seen[widget] = true
        local current = widgetText(widget)
        local entry = current and map[current] or nil
        if type(entry) == "table" and applyWidgetToObject(widget, entry, lang, current) then
            applied = applied + 1
        end
    end
    for _, widget in ipairs(textBlocks()) do
        tryApply(widget)
    end
    -- Also prune dead bindings and re-apply any bound widget whose text reverted to a vanilla source.
    for name, bind in pairs(S.widgetBinds) do
        local widget = bind.widget
        if not isObject(widget) then
            S.widgetBinds[name] = nil
        else
            local current = widgetText(widget)
            if current ~= bind.applied then
                tryApply(widget)
            end
        end
    end
    return applied
end

-- Translates a source string that the game is setting through UMG.TextBlock:SetText /
-- Fallback widget-layer listener for environments without RefreshLocalizeTextData.
-- NOTE: only call textParam:set() inside true inline pre-hooks (`ctx:isPre() == true`);
-- deferred hooks cannot mutate InText parameters and calling set() spams warnings/stalls.
local function onWidgetSetText(widget, textParam, ctx)
    if nativeLocalizeAvailable() then return end
    if S.widgetSuppress then return end
    if not isObject(widget) then return end
    if next(S.overrides) == nil then return end
    local value = unwrap(textParam)
    local current = textOf(value)
    if type(current) ~= "string" or current == "" then return end
    local lang = M.effectiveLanguage()
    if not lang then return end
    local gameLang = M.normalizeLanguage(M.detectGameLanguage()) or "en"
    local entry = widgetMapFor(lang, gameLang)[current]
    if type(entry) ~= "table" then return end
    local isPre = false
    if (type(ctx) == "table" or type(ctx) == "userdata") and type(ctx.isPre) == "function" then
        local okPre, preVal = pcall(ctx.isPre, ctx)
        isPre = okPre and preVal == true
    end
    if isPre and type(textParam and textParam.set) == "function" then
        local shaped = M.shape(entry.target, lang)
        if shaped ~= current and pcall(textParam.set, textParam, ftext(shaped)) then
            bindWidget(widget, entry, shaped)
        end
        return
    end
    pcall(applyWidgetToObject, widget, entry, lang, current)
end

local function ensureSettingsHook()
    if S.settingsHooked then return end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return end
    S.settingsHooked = true
    pcall(reg, "/Script/Bacchus.BCS_UserSettingsSubsystem:SetLanguageByIndex", nil, function()
        S.cachedCulture = nil
        S.cachedCultureLib = nil
        S.widgetMap = nil
        S.widgetMapKey = nil
        S.widgetAppliedKey = nil
        if next(S.overrides) ~= nil then
            M.syncLiveOverrides()
            if not nativeLocalizeAvailable() then
                pcall(M.applyWidgetOverrides, { restoreFirst = true })
                M.scheduleWidgetOverrides(250, 2)
            end
        end
    end)
end

local function ensureWidgetHook()
    ensureSettingsHook()
    if nativeLocalizeAvailable() then return end
    if S.widgetHook then return end
    S.widgetHook = true
    local reg = rawget(_G, "RegisterHook")
    if type(reg) == "function" then
        for _, cls in ipairs(WIDGET_BASE_CLASSES) do
            pcall(reg, "/Script/UMG." .. cls .. ":SetText", onWidgetSetText)
        end
    end
    local notify = rawget(_G, "NotifyOnNewObject")
    if type(notify) == "function" then
        for _, cls in ipairs(WIDGET_BASE_CLASSES) do
            pcall(notify, "/Script/UMG." .. cls, function(obj)
                if nativeLocalizeAvailable() then return end
                if not isObject(obj) or next(S.overrides) == nil then return end
                local lang = M.effectiveLanguage()
                if lang then
                    local gameLang = M.normalizeLanguage(M.detectGameLanguage()) or "en"
                    local map = widgetMapFor(lang, gameLang)
                    local current = widgetText(obj)
                    local entry = current and map[current] or nil
                    if type(entry) == "table" then
                        pcall(applyWidgetToObject, obj, entry, lang, current)
                    end
                end
                M.scheduleWidgetOverrides(250)
            end)
        end
    end
end

function M.scheduleWidgetOverrides(delayMs, attempts)
    ensureSettingsHook()
    if nativeLocalizeAvailable() then return end
    ensureWidgetHook()
    attempts = attempts or 1
    if S.widgetApplyPending then return end
    local sched = rawget(_G, "ExecuteWithDelay")
    if type(sched) ~= "function" then
        pcall(M.applyWidgetOverrides)
        return
    end
    S.widgetApplyPending = true
    local ok = pcall(sched, delayMs or 200, function()
        S.widgetApplyPending = false
        if nativeLocalizeAvailable() then return end
        pcall(M.applyWidgetOverrides)
        -- A culture switch rebuilds the game's widgets asynchronously; a later pass catches the
        -- new objects without blocking the caller.
        if attempts > 1 then M.scheduleWidgetOverrides(600, attempts - 1) end
    end)
    if not ok then
        S.widgetApplyPending = false
        pcall(M.applyWidgetOverrides)
    end
end

-- Re-applies rows natively via RefreshLocalizeTextData when available; falls back to widgets otherwise.
function M.refreshTextOverrides()
    M.syncLiveOverrides()
    ensureSettingsHook()
    if nativeLocalizeAvailable() then
        return 0
    end
    ensureWidgetHook()
    return M.applyWidgetOverrides({ restoreFirst = true })
end

local function valuesFor(meta, langs, shape, wrapText)
    local values = {}
    local function one(v)
        if wrapText then
            local ft = rawget(_G, "FText")
            if ft ~= nil then
                local ok, wrapped = pcall(ft, v)
                if ok then return wrapped end
            end
        end
        return v
    end
    for i, code in ipairs(meta.langCodes) do
        local v = langs[code]
        if v == nil or v == "" then v = langs.en end
        values[i] = one(v)
    end
    return values
end

local function valueFor(meta, langs, shape, wrapText)
    local values = valuesFor(meta, langs, shape, wrapText)
    if shape.shape == "array" then return values end
    if shape.shape == "struct-array" then return { [shape.rowField] = values } end
    if shape.shape == "struct-fields" then
        local t = {}
        for lang, name in pairs(shape.fields) do
            t[name] = values[meta.index[lang]] or langs.en
        end
        return t
    end
    return nil
end

-- Ordered candidate row shapes. The detected shape is first; when no row has
-- been seen yet every plausible layout is tried and the result verified.
local function shapeCandidates(meta)
    local out, seen = {}, {}
    local function add(shape, wrap)
        if not shape then return end
        local sig = shape.shape .. "|" .. tostring(shape.rowField) .. "|" .. tostring(wrap)
        if seen[sig] then return end
        seen[sig] = true
        out[#out + 1] = { shape = shape, wrap = wrap }
    end
    add(meta.shape, false)
    add(meta.shape, true)
    for _, name in ipairs(PATHS.rowArray) do
        add({ shape = "struct-array", rowField = name }, false)
        add({ shape = "struct-array", rowField = name }, true)
    end
    add({ shape = "array" }, false)
    add({ shape = "array" }, true)
    return out
end

local function writeRow(meta, key, langs, warned)
    if meta.array then return false, "array-backed localization tables are read-only" end
    detectShapeFromMap(meta)
    local lastErr
    for _, candidate in ipairs(shapeCandidates(meta)) do
        local value = valueFor(meta, langs, candidate.shape, candidate.wrap)
        if value ~= nil then
            for _, kind in ipairs(keyOrder(meta)) do
                local ok, err = pcall(function() meta.map:Add(makeKey(kind, key), value) end)
                if ok then
                    -- Verify that the row really holds our English text. This
                    -- catches struct layouts whose fields were ignored.
                    local found = mapFind(meta, key)
                    local row = found and unwrap(found) or nil
                    local checkMeta = { shape = nil, langCodes = meta.langCodes, index = meta.index }
                    local got = row and rowText(row, "en", checkMeta) or nil
                    if got == langs.en then
                        meta.shape = candidate.shape
                        meta.keyKind = kind
                        S.rowShape = candidate.shape
                        S.keyKind = kind
                        return true
                    end
                    lastErr = "row was written but could not be read back"
                    if not checkMeta.shape then break end -- wrong shape, try the next one
                else
                    lastErr = tostring(err)
                end
            end
        end
    end
    return false, lastErr or "could not write text row"
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
function M.forMod(m, api, Mod)
    local id, dir = m.id, m.dir
    local t = {}

    local added = {}          -- group -> key -> owned row definition
    local slots = {}
    local keyGroup = {}       -- key -> group (lookup cache)
    local indexCache         -- list of {group, key, text} (English, used by find)
    local indexVersion = -1
    local entryCache = {}     -- lang -> { version = n, list = {group, key, text} }
    local warned = {}
    local hookInstalled = false
    local debugApi = Mod and Mod.debug

    local function warnOnce(tag, fmt, ...)
        if warned[tag] then return end
        warned[tag] = true
        log.modWarn(id, "[text] " .. fmt, ...)
    end

    local function groupOfObject(obj)
        local name
        local ok, n = pcall(function() return obj:GetName() end)
        if ok and type(n) == "string" then name = n end
        if not name then
            local ok2, f = pcall(function() return obj:GetFullName() end)
            if ok2 then name = f end
        end
        if type(name) ~= "string" then return nil end
        local raw = name:match("DA_LocalizeTextData_([%w_]+)")
        return raw and M.canonicalGroup(raw) or nil
    end

    local function applyRow(meta, key, entry)
        if entry.originals[meta] then return writeRow(meta, key, entry.langs, warned) end
        local old = mapFind(meta, key)
        local original
        if old then
            original = {}
            for _, lang in ipairs(meta.langCodes) do
                original[lang] = rowValue(unwrap(old), lang, meta)
            end
            if original.en == nil then return false, "original localization row cannot be read" end
        end
        local ok, err = writeRow(meta, key, entry.langs, warned)
        if ok then
            entry.originals[meta] = true
            entry.undo[#entry.undo + 1] = function()
                if not validMeta(meta) then return true end
                if original then return writeRow(meta, key, original, warned) end
                local mapKey = makeKey(meta.keyKind, key)
                if type(field(meta.map, "Remove")) == "function" then meta.map:Remove(mapKey)
                else meta.map:Add(mapKey, nil) end
                if mapFind(meta, key) then return false, "new localization row could not be removed" end
                return true
            end
        end
        return ok, err
    end

    local function applyGroup(group, meta)
        local rows = added[group]
        if not rows then return end
        local keys = {}
        for key in pairs(rows) do keys[#keys + 1] = key end
        table.sort(keys)
        for _, key in ipairs(keys) do
            local ok, err = applyRow(meta, key, rows[key])
            if not ok then
                warnOnce("apply:" .. group .. ":" .. key,
                    "could not add '%s' to %s: %s", key, group, tostring(err))
            end
        end
        indexCache = nil
        S.version = S.version + 1
    end

    local function installObjectHook()
        if hookInstalled then return end
        hookInstalled = true
        local function scheduleGroupResync(group)
            if S.pendingGroupSync[group] then return end
            local sched = rawget(_G, "ExecuteWithDelay")
            if type(sched) ~= "function" then return end
            S.pendingGroupSync[group] = true
            local execGT = rawget(_G, "ExecuteInGameThread")
            local function run(clear)
                local fn = function()
                    if clear then S.pendingGroupSync[group] = nil end
                    if next(S.overrides) == nil then return end
                    local meta = ensureGroup(group, debugApi, warnOnce)
                    if not meta then return end
                    if added[group] then applyGroup(group, meta) end
                    local changed = applyLiveGroup(group, meta)
                    if changed and changed > 0 then
                        indexCache = nil
                        S.version = S.version + 1
                    end
                end
                if type(execGT) == "function" then
                    pcall(execGT, fn)
                else
                    pcall(fn)
                end
            end
            pcall(sched, 100, function() run(false) end)
            pcall(sched, 400, function() run(true) end)
        end
        local function onNew(obj)
            if not isObject(obj) then return end
            local group = groupOfObject(obj)
            if not group then return end
            S.assets[group] = nil
            S.liveRows[group] = nil
            indexCache = nil
            S.version = S.version + 1
            local meta = ensureGroup(group, debugApi, warnOnce)
            if meta then
                if added[group] then applyGroup(group, meta) end
                local changed = applyLiveGroup(group, meta)
                if changed and changed > 0 then
                    indexCache = nil
                    S.version = S.version + 1
                end
            end
            -- NotifyOnNewObject can fire before PostLoad deserializes LocalizeTexts from the pak.
            if next(S.overrides) ~= nil then
                scheduleGroupResync(group)
                M.scheduleWidgetOverrides(200)
            end
        end
        if Mod and type(Mod.onObject) == "function" then
            local handle = Mod.onObject(PATHS.class, onNew)
            if handle then return end
        end
        local reg = rawget(_G, "NotifyOnNewObject")
        if type(reg) == "function" then
            pcall(reg, PATHS.class, onNew)
        else
            warnOnce("hook", "NotifyOnNewObject unavailable; added text rows are re-applied on the next lookup")
        end
    end

    function t.currentLanguage()
        if S.activeLanguage then return S.activeLanguage end
        local code
        if Mod and Mod.lang and type(Mod.lang.current) == "function" then
            local ok, value = pcall(Mod.lang.current)
            if ok then code = value end
        end
        if type(code) ~= "string" or code == "" then code = M.detectGameLanguage() end
        return M.normalizeAnyLanguage(code) or "en"
    end

    function t.languages()
        local out = {}
        for _, code in ipairs(M.LANGUAGES) do
            out[#out + 1] = {
                code = code,
                name = M.LANGUAGE_NAMES[code] or code,
                nativeName = M.LANGUAGE_NAMES[code] or code,
                rtl = shaping.isRtlLanguage(code),
                fallback = "en",
                builtin = true,
            }
        end
        for _, code in ipairs(S.customLanguageOrder) do
            local lang = S.customLanguages[code]
            if lang then
                out[#out + 1] = {
                    code = lang.code,
                    name = lang.name,
                    nativeName = lang.nativeName or lang.name,
                    rtl = lang.rtl == true,
                    fallback = lang.fallback or "en",
                    builtin = false,
                }
            end
        end
        return out
    end

    local function notifyLanguageChanged(newLang, prevLang)
        local copy = {}
        for i, item in ipairs(S.languageListeners) do copy[i] = item end
        for _, item in ipairs(copy) do
            if item.alive() then
                local ok, err = pcall(item.fn, newLang, prevLang)
                if not ok then
                    log.modWarn(item.modId, "[text] onLanguageChanged listener failed: %s", tostring(err))
                end
            end
        end
    end

    function t.onLanguageChanged(fn)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(fn) ~= "function" then return nil, "listener must be a function" end
        local entry = { fn = fn, modId = id, alive = function() return m.enabled ~= false end }
        S.languageListeners[#S.languageListeners + 1] = entry
        local active = true
        local function off()
            if not active then return true end
            active = false
            for i = #S.languageListeners, 1, -1 do
                if S.languageListeners[i] == entry then
                    table.remove(S.languageListeners, i)
                    break
                end
            end
            return true
        end
        ownership.defer(m, "text language listener", off)
        return off
    end

    function t.setLanguage(code)
        if m.enabled == false then return false, "mod is disabled" end
        S.cachedCulture = nil
        S.cachedCultureLib = nil
        local prev = t.currentLanguage()
        if code == nil then
            S.activeLanguage = nil
            S.version = S.version + 1
            M.restoreEngineCulture()
            M.refreshTextOverrides()
            local now = t.currentLanguage()
            if now ~= prev then notifyLanguageChanged(now, prev) end
            return true, now
        end
        local norm = M.normalizeAnyLanguage(code)
        if not norm then
            return false, "invalid language code '" .. tostring(code) .. "'"
        end
        local builtin = M.normalizeLanguage(norm) ~= nil
        local known = builtin or S.customLanguages[norm] ~= nil
        if not known then
            return false, "unknown language '" .. tostring(code) .. "' (register it first with registerBundle)"
        end
        if builtin then
            saveEngineCulture()
            M.setEngineCulture(norm)
        elseif S.engineCulture then
            -- A custom language keeps the game's own culture; undo any previous base switch.
            M.setEngineCulture(S.engineCulture)
        end
        S.activeLanguage = norm
        S.version = S.version + 1
        M.refreshTextOverrides()
        M.scheduleWidgetOverrides(250, 3)
        if norm ~= prev then notifyLanguageChanged(norm, prev) end
        return true, norm
    end

    function t.groups()
        local out = {}
        for i, group in ipairs(M.GROUPS) do out[i] = group end
        return out
    end

    local function lookupRaw(group, key, lang)
        local orig = originalValueIfCustom(group, key, lang)
        if orig ~= nil then return orig ~= "" and orig or nil end
        local meta = ensureGroup(group, debugApi, warnOnce)
        if not meta then return nil end
        local found = mapFind(meta, key)
        if found == nil then return nil end
        local v = rowValue(unwrap(found), lang, meta)
        if v == nil or v == "" then return nil end
        return v
    end

    local function ownGroup(key)
        for group, rows in pairs(added) do
            if rows[key] then return group end
        end
        return nil
    end

    local function fallbackChain(wanted)
        local chain, seen = {}, {}
        local function push(c)
            if type(c) == "string" and c ~= "" and not seen[c] then
                seen[c] = true
                chain[#chain + 1] = c
            end
        end
        push(wanted)
        local base = wanted and wanted:match("^(%a+)%-")
        if base then push(base) end
        local custom = S.customLanguages[wanted] or (base and S.customLanguages[base])
        if custom and custom.fallback then push(custom.fallback) end
        push("en")
        return chain
    end

    local function lookupOverride(key, lang)
        local stack = S.overrides[key]
        if not stack then return nil end
        for i = #stack, 1, -1 do
            local v = stack[i].langs[lang]
            if type(v) == "string" and v ~= "" then return v end
        end
        return nil
    end

    local function lookupModEntry(key, lang)
        local entry = S.modEntries[key]
        if not entry then return nil end
        local v = entry.langs[lang]
        if type(v) == "string" and v ~= "" then return v end
        return nil
    end

    local function lookupGameRaw(key, lang)
        if not M.normalizeLanguage(lang) then return nil end
        local seen = {}
        local mine = ownGroup(key)
        if mine then
            seen[mine] = true
            local value = lookupRaw(mine, key, lang)
            if value ~= nil then return value end
            local meta = ensureGroup(mine, debugApi, warnOnce)
            if meta then
                local ok = applyRow(meta, key, added[mine][key])
                if ok then
                    indexCache = nil
                    S.version = S.version + 1
                    value = lookupRaw(mine, key, lang)
                    if value ~= nil then return value end
                end
            end
        end
        local cached = keyGroup[key]
        if cached and not seen[cached] then
            seen[cached] = true
            local value = lookupRaw(cached, key, lang)
            if value ~= nil then return value end
            keyGroup[key] = nil
        end
        for _, group in ipairs(M.GROUPS) do
            if not seen[group] then
                seen[group] = true
                local value = lookupRaw(group, key, lang)
                if value ~= nil then
                    keyGroup[key] = group
                    return value
                end
            end
        end
        return nil
    end

    local function resolveKey(key, wanted)
        for _, lang in ipairs(fallbackChain(wanted)) do
            local ov = lookupOverride(key, lang)
            if ov ~= nil then return ov end
            local me = lookupModEntry(key, lang)
            if me ~= nil then return me end
            local gv = lookupGameRaw(key, lang)
            if gv ~= nil then return gv end
        end
        return nil
    end

    function t.get(key, lang, args)
        if type(key) ~= "string" or key == "" then return nil end
        if type(lang) == "table" and args == nil then
            args, lang = lang, nil
        end
        local wanted = M.normalizeAnyLanguage(lang) or t.currentLanguage()
        local value = resolveKey(key, wanted)
        if value ~= nil and type(args) == "table" then
            return M.interpolate(value, args)
        end
        return value
    end

    function t.format(keyOrText, args, lang)
        if type(keyOrText) ~= "string" or keyOrText == "" then return nil end
        local wanted = M.normalizeAnyLanguage(lang) or t.currentLanguage()
        local resolved = resolveKey(keyOrText, wanted)
        if resolved ~= nil then
            return M.interpolate(resolved, args)
        end
        return M.interpolate(keyOrText, args)
    end

    function t.shape(str, lang, opts)
        return M.shape(str, lang or t.currentLanguage(), opts)
    end

    local function buildIndex()
        if indexCache and indexVersion == S.version then return indexCache end
        local out = {}
        for _, group in ipairs(M.GROUPS) do
            local meta = ensureGroup(group, debugApi, warnOnce)
            if meta then
                local ok = pcall(function()
                    eachRow(meta, function(k, v)
                        local key = textOf(unwrap(k))
                        if key then
                            local row = unwrap(v)
                            out[#out + 1] = { group = group, key = key, text = rowText(row, "en", meta) or "" }
                        end
                    end)
                end)
                if not ok then
                    warnOnce("index:" .. group, "could not read text table %s", group)
                end
            end
        end
        table.sort(out, function(a, b)
            if a.group == b.group then return a.key < b.key end
            return a.group < b.group
        end)
        indexCache = out
        indexVersion = S.version
        return out
    end

    function t.find(pattern)
        if type(pattern) ~= "string" then return {} end
        local needle = pattern:lower()
        local out = {}
        for _, entry in ipairs(buildIndex()) do
            local key = entry.key:lower()
            local text = (entry.text or ""):lower()
            if key:find(needle, 1, true) or text:find(needle, 1, true) then
                out[#out + 1] = { group = entry.group, key = entry.key, text = entry.text }
            end
        end
        return out
    end

    -- Localized snapshot of every loaded text row: { { group=, key=, text= }, ... }.
    -- `text` is the row in `lang` (default: current game language) with the English fallback applied.
    -- Added rows are included once they are in the game table. Cached per language until the tables change.
    function t.entries(lang)
        local wanted = M.normalizeAnyLanguage(lang) or t.currentLanguage()
        local cached = entryCache[wanted]
        if cached and cached.version == S.version then return cached.list end
        local out, seenKeys = {}, {}
        local chain = fallbackChain(wanted)
        local function overrideOrMod(key)
            for _, c in ipairs(chain) do
                local ov = lookupOverride(key, c)
                if ov ~= nil then return ov end
                local me = lookupModEntry(key, c)
                if me ~= nil then return me end
            end
            return nil
        end
        for _, group in ipairs(M.GROUPS) do
            local meta = ensureGroup(group, debugApi, warnOnce)
            if meta then
                local ok = pcall(function()
                    eachRow(meta, function(k, v)
                        local key = textOf(unwrap(k))
                        if key then
                            seenKeys[key] = true
                            local value = overrideOrMod(key)
                            if value == nil then
                                local colLang = M.normalizeLanguage(wanted) and wanted or "en"
                                local orig = originalValueIfCustom(group, key, colLang)
                                if orig ~= nil then
                                    value = orig ~= "" and orig or nil
                                else
                                    value = rowText(unwrap(v), colLang, meta)
                                end
                            end
                            out[#out + 1] = { group = group, key = key, text = value or "" }
                        end
                    end)
                end)
                if not ok then
                    warnOnce("entries:" .. group, "could not read text table %s", group)
                end
            end
        end
        for key, entry in pairs(S.modEntries) do
            if not seenKeys[key] then
                seenKeys[key] = true
                out[#out + 1] = { group = entry.group or "System", key = key, text = resolveKey(key, wanted) or "" }
            end
        end
        for key, stack in pairs(S.overrides) do
            if not seenKeys[key] and #stack > 0 then
                seenKeys[key] = true
                local top = stack[#stack]
                out[#out + 1] = { group = top.group or "System", key = key, text = resolveKey(key, wanted) or "" }
            end
        end
        table.sort(out, function(a, b)
            if a.group == b.group then return a.key < b.key end
            return a.group < b.group
        end)
        entryCache[wanted] = { version = S.version, list = out }
        return out
    end

    -- Monotonic counter that changes whenever a text row is added or a table reloads. Useful for
    -- caches built from entries().
    function t.version()
        return S.version
    end

    function t.add(group, key, langs)
        if m.enabled == false then return false, "mod is disabled" end
        local canonical = M.canonicalGroup(group)
        if not canonical then return false, "unknown text group '" .. tostring(group) .. "' (see Mod.text.groups())" end
        if type(key) ~= "string" or key == "" then return false, "key must be a non-empty string" end
        if #key > 200 then return false, "key is too long (max 200 characters)" end
        local prefix = M.prefixFor(id)
        if key:sub(1, #prefix) ~= prefix then
            return false, "key must start with '" .. prefix .. "' to avoid clashing with game and other mod keys"
        end
        local normalized, err = M.normalizeLanguages(langs)
        if not normalized then return false, err end

        local conflicts = api and api.shared and api.shared.conflicts
        if conflicts then pcall(conflicts.claim, "text", canonical .. "/" .. key, id) end
        added[canonical] = added[canonical] or {}
        slots[canonical] = slots[canonical] or {}
        local rows = added[canonical]
        local entry = { langs = normalized, originals = {}, undo = {} }
        local active, failure = true, nil
        ownership.patch(entry.undo, slots[canonical], key, function() return rows[key] end,
            function(value) rows[key] = value end, entry)
        local function undo()
            if not active then
                if failure then return false, failure end
                return true
            end
            active = false
            local ok, err = ownership.drain(entry.undo)
            failure = err
            keyGroup[key], indexCache = nil, nil
            S.version = S.version + 1
            if conflicts and not rows[key] then conflicts.release("text", canonical .. "/" .. key, id) end
            return ok, err
        end
        ownership.defer(m, "localization row " .. canonical .. "/" .. key, undo)
        keyGroup[key] = canonical
        indexCache = nil
        S.version = S.version + 1
        installObjectHook()

        local meta = ensureGroup(canonical, debugApi, warnOnce)
        if meta then
            local ok, werr = applyRow(meta, key, entry)
            if not ok then
                warnOnce("add:" .. canonical .. ":" .. key,
                    "could not add '%s' to %s yet: %s", key, canonical, tostring(werr))
            end
        end
        -- The row is queued even when the game has not loaded the asset yet; it
        -- is applied when the asset appears (or on the next get()).
        return true, nil, undo
    end

    function t.addFromFile(rel)
        if type(rel) ~= "string" or rel == "" then return nil, "file path required" end
        if not (api and api.fs and type(api.fs.read) == "function") then return nil, "file system unavailable" end
        local src, rerr = api.fs.read(dir .. rel)
        if not src then return nil, "cannot read " .. dir .. rel .. " (" .. tostring(rerr) .. ")" end
        local json = require("core.json")
        local data, jerr = json.decode(src)
        if data == nil then return nil, rel .. ": " .. tostring(jerr) end
        local rows, perr = M.rowsFromJson(data)
        if not rows then return nil, rel .. ": " .. tostring(perr) end
        local n = 0
        for i, row in ipairs(rows) do
            local ok, err = t.add(row.group, row.key, row.langs)
            if ok then
                n = n + 1
            else
                log.mod(id, "[text] %s entry #%d skipped: %s", tostring(rel), i, tostring(err))
            end
        end
        return n
    end

    local function ensureLocalizedTextHook()
        if S.localizedTextHooked ~= nil then return S.localizedTextHooked end
        local reg = rawget(_G, "RegisterHook")
        if type(reg) ~= "function" then
            S.localizedTextHooked = false
            return false
        end
        -- Registered as a post hook: BCS_LocalizedTextSubsystem:GetLocalizedText returns its text
        -- through the FText ReturnValue out-parameter, so `ctx:setReturn(FText(...))` replaces the
        -- value the caller receives. The parameter list excludes the return slot (the runtime
        -- filters it out), hence the callback signature is (self, Key, ctx).
        local function onGetLocalizedText(_, keyParam, ctx)
            local key = textOf(unwrap(keyParam))
            if not key or key == "" then return end
            local hasOverride = S.overrides[key] ~= nil or S.modEntries[key] ~= nil
            if not S.activeLanguage and not hasOverride then return end
            local lang = S.activeLanguage or M.normalizeAnyLanguage(M.detectGameLanguage()) or "en"
            local val = overrideValue(key, lang)
            if val == nil then val = modEntryValue(key, lang) end
            if val == nil then return end
            local shaped = M.shape(val, lang)
            local ft = rawget(_G, "FText")
            local out = type(ft) == "function" and ft(shaped) or shaped
            if type(ctx) == "table" or type(ctx) == "userdata" then
                if type(ctx.setReturn) == "function" then
                    pcall(function() ctx:setReturn(out) end)
                end
            end
        end
        local ok = pcall(reg, "/Script/Bacchus.BCS_LocalizedTextSubsystem:GetLocalizedText",
            nil, onGetLocalizedText)
        S.localizedTextHooked = ok == true
        return S.localizedTextHooked
    end

    local function normalizeBundleLangMap(raw, requireEn)
        if type(raw) ~= "table" then return nil, "translation map must be a table" end
        local out = {}
        for k, v in pairs(raw) do
            local code = M.normalizeAnyLanguage(k)
            if not code then return nil, "invalid language code '" .. tostring(k) .. "'" end
            if type(v) ~= "string" then return nil, "text for '" .. code .. "' must be a string" end
            out[code] = v
        end
        if requireEn and (type(out.en) ~= "string" or out.en == "") then
            return nil, "modText entry requires a non-empty 'en' string"
        end
        return out
    end

    local function parseLanguageSpec(raw, defaultFallback)
        if type(raw) ~= "table" then return nil, "language spec must be a table" end
        local code = M.normalizeAnyLanguage(raw.code or raw.id)
        if not code then return nil, "language.code must be a valid locale code" end
        local name = raw.name or raw.displayName or raw.label
        if type(name) ~= "string" or trim(name) == "" then
            return nil, "language '" .. code .. "' requires a non-empty name"
        end
        local fb = M.normalizeAnyLanguage(raw.fallback or defaultFallback or "en") or "en"
        return {
            code = code,
            name = trim(name),
            nativeName = type(raw.nativeName) == "string" and trim(raw.nativeName) ~= "" and trim(raw.nativeName) or trim(name),
            rtl = raw.rtl ~= nil and (raw.rtl == true) or shaping.isRtlLanguage(code),
            fallback = fb,
            font = raw.font,
        }
    end

    local function isKnownTextKey(key)
        if type(key) ~= "string" or key == "" then return false end
        if ownGroup(key) or S.overrides[key] ~= nil or S.modEntries[key] ~= nil then return true end
        if M.locateOverrideGroup(key) ~= nil then return true end
        return lookupGameRaw(key, "en") ~= nil
    end

    function t.registerBundle(spec)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(spec) ~= "table" then return nil, "registerBundle expects a table" end

        local prefix = M.prefixFor(id)
        local defaultGroup = spec.group and M.canonicalGroup(spec.group) or "System"
        if spec.group ~= nil and not defaultGroup then
            return nil, "unknown text group '" .. tostring(spec.group) .. "'"
        end

        local defaultFallback = spec.fallback or "en"
        local langsToAdd = {}
        if spec.language ~= nil then
            local parsed, lerr = parseLanguageSpec(spec.language, defaultFallback)
            if not parsed then return nil, lerr end
            langsToAdd[#langsToAdd + 1] = parsed
        end
        if spec.languages ~= nil then
            if type(spec.languages) ~= "table" then return nil, "languages must be an array" end
            for _, rawLang in ipairs(spec.languages) do
                local parsed, lerr = parseLanguageSpec(rawLang, defaultFallback)
                if not parsed then return nil, lerr end
                langsToAdd[#langsToAdd + 1] = parsed
            end
        end

        local modRows = {} -- key -> { group = ..., langs = { ... } }
        local rawMod = spec.modText or spec.text
        if rawMod ~= nil then
            if type(rawMod) ~= "table" then return nil, "modText must be a table" end
            for k, v in pairs(rawMod) do
                if type(k) ~= "string" or k == "" then return nil, "modText key must be a non-empty string" end
                local group = M.canonicalGroup(k)
                if group and type(v) == "table" and v.en == nil and v.langs == nil then
                    for subKey, subVal in pairs(v) do
                        if type(subKey) ~= "string" or subKey:sub(1, #prefix) ~= prefix then
                            return nil, "modText key '" .. tostring(subKey) .. "' must start with '" .. prefix .. "'"
                        end
                        local map, merr = normalizeBundleLangMap(subVal, true)
                        if not map then return nil, "modText '" .. subKey .. "': " .. tostring(merr) end
                        modRows[subKey] = { group = group, langs = map }
                    end
                else
                    if k:sub(1, #prefix) ~= prefix then
                        return nil, "modText key '" .. k .. "' must start with '" .. prefix .. "' (use overrides for vanilla keys)"
                    end
                    local rowGroup = defaultGroup
                    local rawLangs = v
                    if type(v) == "table" and type(v.langs) == "table" then
                        rowGroup = v.group and M.canonicalGroup(v.group) or defaultGroup
                        rawLangs = v.langs
                    elseif type(v) == "table" and v.group ~= nil then
                        rowGroup = M.canonicalGroup(v.group)
                        if not rowGroup then return nil, "unknown group '" .. tostring(v.group) .. "'" end
                        rawLangs = {}
                        for lk, lv in pairs(v) do
                            if lk ~= "group" then rawLangs[lk] = lv end
                        end
                    end
                    local map, merr = normalizeBundleLangMap(rawLangs, true)
                    if not map then return nil, "modText '" .. k .. "': " .. tostring(merr) end
                    modRows[k] = { group = rowGroup, langs = map }
                end
            end
        end

        local overrideRows = {} -- key -> { group = ..., langs = { ... } }
        local function addOverride(key, langCode, textVal, group)
            if type(key) ~= "string" or key == "" then return false, "override key must be non-empty" end
            if type(textVal) ~= "string" then return false, "override '" .. key .. "' must be a string" end
            local norm = M.normalizeAnyLanguage(langCode)
            if not norm then return false, "invalid language code '" .. tostring(langCode) .. "'" end
            overrideRows[key] = overrideRows[key] or { group = group, langs = {} }
            if group and not overrideRows[key].group then overrideRows[key].group = group end
            overrideRows[key].langs[norm] = textVal
            return true
        end

        if spec.overrides ~= nil then
            if type(spec.overrides) ~= "table" then return nil, "overrides must be a table" end
            local bundleLangs = {}
            for _, ls in ipairs(langsToAdd) do bundleLangs[ls.code] = true end
            local function isKnownLang(code)
                return M.normalizeLanguage(code) ~= nil
                    or S.customLanguages[code] ~= nil
                    or bundleLangs[code] == true
            end
            for k, v in pairs(spec.overrides) do
                if type(v) ~= "table" then return nil, "overrides['" .. tostring(k) .. "'] must be a table" end
                local langCode = M.normalizeAnyLanguage(k)
                local firstKey, firstVal = next(v)
                local looksLikeLangFirst = false
                if langCode ~= nil and isKnownLang(langCode) then
                    if firstKey == nil then
                        looksLikeLangFirst = true
                    elseif type(firstVal) == "table" and M.canonicalGroup(firstKey) ~= nil then
                        looksLikeLangFirst = true
                    else
                        -- Language-code outer keys and language-code inner keys are shape-ambiguous
                        -- (for example override key "it" with language "pirate"). Prefer key-first
                        -- when the outer key is a known text key; otherwise keep language-first.
                        local onlyLanguages = true
                        local innerCustom = false
                        for innerKey, innerVal in pairs(v) do
                            local innerNorm = M.normalizeAnyLanguage(innerKey)
                            if type(innerVal) ~= "string" or not isKnownLang(innerNorm) then
                                onlyLanguages = false
                                break
                            end
                            if M.normalizeLanguage(innerNorm) == nil then innerCustom = true end
                        end
                        if onlyLanguages then
                            if isKnownTextKey(k) then
                                looksLikeLangFirst = false
                            elseif M.normalizeLanguage(langCode) ~= nil and innerCustom then
                                -- Built-in outer code used as a text key with a custom/bundle
                                -- language inside: key-first (for example it = { pirate = ... }).
                                looksLikeLangFirst = false
                            else
                                -- Keep explicit custom-language-first and the existing
                                -- built-in+built-in ambiguity as language-first.
                                looksLikeLangFirst = true
                            end
                        else
                            looksLikeLangFirst = true
                        end
                    end
                end
                if looksLikeLangFirst then
                    for innerKey, innerVal in pairs(v) do
                        local grp = M.canonicalGroup(innerKey)
                        if grp and type(innerVal) == "table" then
                            for rowKey, rowStr in pairs(innerVal) do
                                local ok, oerr = addOverride(rowKey, langCode, rowStr, grp)
                                if not ok then return nil, oerr end
                            end
                        else
                            local ok, oerr = addOverride(innerKey, langCode, innerVal, nil)
                            if not ok then return nil, oerr end
                        end
                    end
                else
                    local map, merr = normalizeBundleLangMap(v, false)
                    if not map then return nil, "overrides '" .. tostring(k) .. "': " .. tostring(merr) end
                    for lc, txt in pairs(map) do
                        local ok, oerr = addOverride(k, lc, txt, nil)
                        if not ok then return nil, oerr end
                    end
                end
            end
        end

        if spec.files ~= nil then
            if type(spec.files) ~= "table" then return nil, "files must be a table of { lang = relPath }" end
            if not (api and api.fs and type(api.fs.read) == "function") then
                return nil, "file system unavailable"
            end
            local json = require("core.json")
            for rawLang, rel in pairs(spec.files) do
                local norm = M.normalizeAnyLanguage(rawLang)
                if not norm then return nil, "invalid language code '" .. tostring(rawLang) .. "'" end
                if type(rel) ~= "string" or rel == "" then return nil, "invalid file path for '" .. norm .. "'" end
                local src, rerr = api.fs.read(dir .. rel)
                if not src then return nil, "cannot read " .. dir .. rel .. " (" .. tostring(rerr) .. ")" end
                local data, jerr = json.decode(src)
                if type(data) ~= "table" then return nil, rel .. ": " .. tostring(jerr or "must be JSON object") end
                for grpName, rows in pairs(data) do
                    local grp = M.canonicalGroup(grpName)
                    if grp and type(rows) == "table" then
                        for key, str in pairs(rows) do
                            if type(str) == "string" and str ~= "" then
                                if key:sub(1, #prefix) == prefix then
                                    modRows[key] = modRows[key] or { group = grp, langs = {} }
                                    modRows[key].langs[norm] = str
                                else
                                    local ok, oerr = addOverride(key, norm, str, grp)
                                    if not ok then return nil, oerr end
                                end
                            end
                        end
                    end
                end
            end
        end

        -- Commit bundle state
        local bundleUndo = {}
        local langCount, modCount, overrideCount = 0, 0, 0
        local addedLangCodes = {}

        for _, langSpec in ipairs(langsToAdd) do
            langCount = langCount + 1
            local code = langSpec.code
            addedLangCodes[code] = true
            local existing = S.customLanguages[code]
            if not existing then
                existing = {
                    code = code,
                    name = langSpec.name,
                    nativeName = langSpec.nativeName,
                    rtl = langSpec.rtl,
                    fallback = langSpec.fallback,
                    font = langSpec.font,
                    owners = {},
                }
                S.customLanguages[code] = existing
                S.customLanguageOrder[#S.customLanguageOrder + 1] = code
            end
            local token = {}
            existing.owners[token] = langSpec
            bundleUndo[#bundleUndo + 1] = function()
                existing.owners[token] = nil
                if next(existing.owners) == nil then
                    S.customLanguages[code] = nil
                    for i = #S.customLanguageOrder, 1, -1 do
                        if S.customLanguageOrder[i] == code then
                            table.remove(S.customLanguageOrder, i)
                        end
                    end
                    if S.activeLanguage == code then
                        local prev = code
                        S.activeLanguage = nil
                        notifyLanguageChanged(t.currentLanguage(), prev)
                    end
                end
                return true
            end
        end

        for key, row in pairs(modRows) do
            modCount = modCount + 1
            local prev = S.modEntries[key]
            local entry = { group = row.group, langs = row.langs, modId = id }
            S.modEntries[key] = entry
            keyGroup[key] = row.group
            bundleUndo[#bundleUndo + 1] = function()
                if S.modEntries[key] == entry then
                    S.modEntries[key] = prev
                end
                keyGroup[key] = nil
                return true
            end
        end

        for key, ov in pairs(overrideRows) do
            overrideCount = overrideCount + 1
            S.overrides[key] = S.overrides[key] or {}
            local stack = S.overrides[key]
            local entry = { group = ov.group, langs = ov.langs, modId = id }
            stack[#stack + 1] = entry
            local group = ov.group or keyGroup[key] or ownGroup(key)
            if group then S.overrideGroups[key] = group end
            bundleUndo[#bundleUndo + 1] = function()
                for i = #stack, 1, -1 do
                    if stack[i] == entry then
                        table.remove(stack, i)
                        break
                    end
                end
                if #stack == 0 then
                    S.overrides[key] = nil
                    S.overrideGroups[key] = nil
                end
                return true
            end
        end

        indexCache = nil
        entryCache = {}
        S.version = S.version + 1
        ensureLocalizedTextHook()
        if overrideCount > 0 then installObjectHook() end
        M.refreshTextOverrides()
        if overrideCount > 0 then M.scheduleWidgetOverrides(150, 2) end

        local active = true
        local handle = {}
        function handle:isActive() return active end
        function handle:stats()
            return { languages = langCount, modText = modCount, overrides = overrideCount }
        end
        function handle:restore()
            if not active then return true end
            active = false
            for i = #bundleUndo, 1, -1 do
                pcall(bundleUndo[i])
            end
            indexCache = nil
            entryCache = {}
            S.version = S.version + 1
            if S.activeLanguage == nil then M.restoreEngineCulture() end
            M.refreshTextOverrides()
            return true
        end
        handle.unregister = handle.restore
        ownership.defer(m, "text bundle", function() return handle:restore() end)
        return handle
    end

    return t
end

return M
