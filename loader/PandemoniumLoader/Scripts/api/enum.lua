-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.enum: Mod.enum(name) and name<->value helpers over the native GetEnum global.
--
--   local mode = Mod.enum("EBCS_SearchModeInteractPointID")
--   mode.WallMirror            --> 3
--   Mod.enum.name("EBCS_SearchModeInteractPointID", 3) --> "WallMirror"
--   Mod.enum.value("EBCS_SearchModeInteractPointID", "WallMirror") --> 3
--
-- The returned table holds both directions: string keys map to values and
-- integer keys map back to the entry name. Enum property reads/writes keep using
-- plain numbers; this module is only for readable constants.
local enumMod = {}

local cache = {}

local function nativeEntries(name)
    local get = rawget(_G, "GetEnum")
    if type(get) ~= "function" then
        return nil, "GetEnum is unavailable (native runtime too old)"
    end
    local ok, entries, nativeErr = pcall(get, name)
    if not ok then return nil, tostring(entries) end
    if type(entries) ~= "table" then
        return nil, tostring(nativeErr or ("unknown enum '" .. name .. "'"))
    end
    return entries
end

local function entries(name)
    if type(name) ~= "string" or name == "" then
        return nil, "enum name must be a non-empty string"
    end
    local hit = cache[name]
    if hit then return hit end
    local found, err = nativeEntries(name)
    if not found then return nil, err end
    cache[name] = found
    return found
end

-- Reads are cached: UEnum data is static for the lifetime of the process.
function enumMod.entries(name)
    return entries(name)
end

-- name(enumName, value) -> entry string, or nil, err
function enumMod.name(name, value)
    if type(value) ~= "number" then
        return nil, "enum value must be a number"
    end
    local found, err = entries(name)
    if not found then return nil, err end
    local entry = found[value]
    if type(entry) ~= "string" then
        return nil, string.format("enum '%s' has no value %s", name, tostring(value))
    end
    return entry
end

-- value(enumName, entry) -> number, or nil, err
function enumMod.value(name, entry)
    if type(entry) ~= "string" then
        return nil, "enum entry must be a string"
    end
    local found, err = entries(name)
    if not found then return nil, err end
    local value = found[entry]
    if type(value) ~= "number" then
        return nil, string.format("enum '%s' has no entry '%s'", name, entry)
    end
    return value
end

-- forMod(m, api, Mod) -> Mod.enum (callable table with .name / .value / .entries)
function enumMod.forMod(m, api, Mod)
    local warned = false
    local apiTable = {
        entries = enumMod.entries,
        name = enumMod.name,
        value = enumMod.value,
    }
    setmetatable(apiTable, {
        __call = function(_, name)
            local found, err = entries(name)
            if not found then
                if not warned and Mod and Mod.log and type(Mod.log.warn) == "function" then
                    warned = true
                    Mod.log.warn("Mod.enum(%s): %s", tostring(name), tostring(err))
                end
                return nil, err
            end
            return found
        end,
    })
    return apiTable
end

-- Note: `m` and `api` are unused today; they are accepted to match the module
-- contract shared by the other api/*.lua modules.
return enumMod
