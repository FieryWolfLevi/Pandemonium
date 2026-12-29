-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.features: runtime feature checks for older 1.4.0 loaders.
-- Old loaders report Mod.apiVersion "1.4.0" even when a later addition is absent, so mods that use a
-- newer API should check it before calling it (see docs/api/compatibility.md).
local catalog = require("api.feature_catalog")
local apiVersion = require("core.version")

local M = {}

local function loaderVersion()
    local pndm = rawget(_G, "PNDM")
    local value = type(pndm) == "table" and pndm.version or nil
    if type(value) == "string" and value ~= "" then return value end
    return "unknown"
end

-- A feature id is the public API path, e.g. "Mod.addSoul" or "Mod.battle.modifyGlass".
local function exists(Mod, id)
    if type(id) ~= "string" or id == "" then return false end
    if catalog.features[id] == nil then return false end
    if id:sub(1, 4) ~= "Mod." then return false end
    local current = Mod
    local found = false
    for part in id:sub(5):gmatch("[^%.]+") do
        if type(current) ~= "table" then return false end
        local value = current[part]
        if value == nil then return false end
        current = value
        found = true
    end
    return found
end

local function upgradeUrl()
    return catalog.upgradeUrl or "https://github.com/FieryWolfLevi/Pandemonium/releases"
end

function M.forMod(m, api, Mod)
    local F = {}

    function F.get(id)
        if type(id) ~= "string" or id == "" then return nil end
        local meta = catalog.features[id]
        if not meta then return nil end
        return {
            id = id,
            stability = meta.stability or "stable",
            minimumLoader = meta.minimumLoader,
            minimumApi = meta.minimumApi,
            description = meta.description,
            available = exists(Mod, id),
            upgrade = upgradeUrl(),
        }
    end

    function F.has(id)
        return exists(Mod, id)
    end

    -- Returns true when available, otherwise false and an actionable upgrade message.
    function F.require(id)
        if exists(Mod, id) then return true end
        local meta = catalog.features[id]
        local message
        if meta then
            message = string.format(
                "%s needs PandemoniumLoader %s or newer (Mod API %s); this loader is %s (API %s). Update PandemoniumLoader: %s",
                tostring(id), tostring(meta.minimumLoader), tostring(meta.minimumApi),
                loaderVersion(), apiVersion, upgradeUrl())
        else
            message = string.format(
                "%s is not available on this loader (%s, Mod API %s); check the feature name or Update PandemoniumLoader: %s",
                tostring(id), loaderVersion(), apiVersion, upgradeUrl())
        end
        return false, message
    end

    function F.list()
        local out = {}
        for id in pairs(catalog.features) do
            if exists(Mod, id) then out[#out + 1] = id end
        end
        table.sort(out)
        return out
    end

    return F
end

return M
