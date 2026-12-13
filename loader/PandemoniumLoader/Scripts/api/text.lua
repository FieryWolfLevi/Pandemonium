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
local S = { assets = {}, rowShape = nil, keyKind = nil, version = 0 }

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

-- Returns cached metadata, reloading when the asset object went away.
local function ensureGroup(group, debug, warnOnce)
    local meta = S.assets[group]
    if validMeta(meta) then return meta end
    S.assets[group] = nil
    local fresh, err = loadGroup(group, debug)
    if not fresh then
        warnOnce("asset:" .. group, "text table %s unavailable: %s", group, tostring(err))
        return nil, err
    end
    S.assets[group] = fresh
    return fresh
end

-- Private UI shortcut. Never return another line if a game update moves a row.
-- The caller falls back to the normal indexed lookup for other layouts.
function M.readHint(group, index, key, language)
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
        local function onNew(obj)
            if not isObject(obj) then return end
            local group = groupOfObject(obj)
            if not group or not added[group] then return end
            S.assets[group] = nil
            indexCache = nil
            S.version = S.version + 1
            local meta = ensureGroup(group, debugApi, warnOnce)
            if meta then applyGroup(group, meta) end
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
        local code
        if Mod and Mod.lang and type(Mod.lang.current) == "function" then
            local ok, value = pcall(Mod.lang.current)
            if ok then code = value end
        end
        if type(code) ~= "string" or code == "" then code = M.detectGameLanguage() end
        return M.normalizeLanguage(code) or "en"
    end

    function t.groups()
        local out = {}
        for i, group in ipairs(M.GROUPS) do out[i] = group end
        return out
    end

    local function lookup(group, key, lang)
        local meta = ensureGroup(group, debugApi, warnOnce)
        if not meta then return nil end
        local found = mapFind(meta, key)
        if found == nil then return nil end
        return rowText(unwrap(found), lang, meta)
    end

    local function ownGroup(key)
        for group, rows in pairs(added) do
            if rows[key] then return group end
        end
        return nil
    end

    function t.get(key, lang)
        if type(key) ~= "string" or key == "" then return nil end
        local wanted = M.normalizeLanguage(lang) or t.currentLanguage()
        local seen = {}

        local mine = ownGroup(key)
        if mine then
            seen[mine] = true
            local value = lookup(mine, key, wanted)
            if value ~= nil then return value end
            -- The table may have been reloaded/reset without a new object.
            local meta = ensureGroup(mine, debugApi, warnOnce)
            if meta then
                local ok = applyRow(meta, key, added[mine][key])
                if ok then
                    indexCache = nil
                    S.version = S.version + 1
                    value = lookup(mine, key, wanted)
                    if value ~= nil then return value end
                end
            end
        end

        local cached = keyGroup[key]
        if cached and not seen[cached] then
            seen[cached] = true
            local value = lookup(cached, key, wanted)
            if value ~= nil then return value end
            keyGroup[key] = nil
        end
        for _, group in ipairs(M.GROUPS) do
            if not seen[group] then
                seen[group] = true
                local value = lookup(group, key, wanted)
                if value ~= nil then
                    keyGroup[key] = group
                    return value
                end
            end
        end
        return nil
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
        local wanted = M.normalizeLanguage(lang) or t.currentLanguage()
        local cached = entryCache[wanted]
        if cached and cached.version == S.version then return cached.list end
        local out = {}
        for _, group in ipairs(M.GROUPS) do
            local meta = ensureGroup(group, debugApi, warnOnce)
            if meta then
                local ok = pcall(function()
                    eachRow(meta, function(k, v)
                        local key = textOf(unwrap(k))
                        if key then
                            local value = rowText(unwrap(v), wanted, meta)
                            out[#out + 1] = { group = group, key = key, text = value or "" }
                        end
                    end)
                end)
                if not ok then
                    warnOnce("entries:" .. group, "could not read text table %s", group)
                end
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

    return t
end

return M
