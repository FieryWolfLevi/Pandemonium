-- core.paths: loader-owned paths published by the native host as PNDM.paths.
--
-- Scripts must never guess `../../..`.  The native loader resolves the
-- `PandemoniumLoader/` folder from its own module path and fills this table
-- before running main.lua.  Directory values end in "/"; file values do not.
local paths = {}

local function source()
    local root = rawget(_G, "PNDM")
    if type(root) == "table" then
        local value = root.paths
        if type(value) == "table" then return value end
    end
    return nil
end

-- The whole table (used by Registry.configure / tests).
function paths.table()
    return source()
end

-- One named path, or nil when it was not provided.
function paths.get(name)
    local value = source()
    return value and value[name] or nil
end

return paths
