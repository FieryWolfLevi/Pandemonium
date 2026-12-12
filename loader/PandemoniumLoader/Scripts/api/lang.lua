-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.lang: Mod.lang, game language detection + per-mod translations from lang/<code>.json (fallback: en).
local json = require("core.json")
local log = require("core.log")

local L = {}

-- "ja-JP" / "ja_JP" / "zh-Hans-CN" -> "ja", "zh-hans-cn" style candidates, most specific first.
function L.candidates(code)
    local out, seen = {}, {}
    local function add(c) if c and c ~= "" and not seen[c] then seen[c] = true; out[#out + 1] = c end end
    if type(code) == "string" then
        local norm = code:gsub("_", "-"):lower()
        add(norm)
        add(norm:match("^(%a+)"))
    end
    add("en")
    return out
end

-- Replaces {1}, {2} / {name} placeholders from args (array and/or named). Missing -> left as is.
function L.interpolate(s, args)
    if type(args) ~= "table" then return s end
    return (s:gsub("{([%w_]+)}", function(k)
        local v = args[tonumber(k) or k]
        if v == nil then return nil end
        return tostring(v)
    end))
end

-- Best effort: the game's current culture via KismetInternationalizationLibrary. Returns e.g. "ja-JP" or nil.
function L.detectGameLanguage()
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

function L.forMod(m, fs, detect)
    local id, dir = m.id, m.dir
    local l = {}
    local override
    local cache = {}

    local function table_for(code)
        if cache[code] == nil then
            cache[code] = false
            local text = fs.read(dir .. "lang/" .. code .. ".json")
            if text then
                local data, err = json.decode(text)
                if type(data) == "table" and getmetatable(data) == nil then cache[code] = data
                else log.modError(id, "lang/%s.json ignored: %s", code, tostring(err or "not an object")) end
            end
        end
        return cache[code] or nil
    end

    -- current() -> language code in use (override, else the game's, else "en")
    function l.current()
        return override or (detect and detect()) or "en"
    end
    function l.set(code) override = type(code) == "string" and code or nil end

    -- t(key, args?) -> translated text; falls back to en, then to the key itself.
    function l.t(key, args)
        for _, c in ipairs(L.candidates(l.current())) do
            local tbl = table_for(c)
            if tbl and type(tbl[key]) == "string" then return L.interpolate(tbl[key], args) end
        end
        return tostring(key)
    end
    return l
end

return L
