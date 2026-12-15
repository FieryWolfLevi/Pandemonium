-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.loader: Mod.loader, read access to loader state for tooling mods: installed mods, data-conflict inspection and
-- named mod profiles. Everything here goes through the registry, so enabling or disabling behaves exactly like the
-- Mods menu (cleanup, dependency checks, "restart required").
local M = {}

local function copyInfo(i)
    local w = {}
    for k, v in ipairs(i.warnings or {}) do w[k] = v end
    return {
        id = i.id, name = i.name, version = i.version, enabled = i.enabled == true, state = i.state,
        error = i.error, warnings = w, hasLua = i.hasLua, hasPaks = i.hasPaks,
    }
end

function M.forMod(m, api, Mod)
    local L = {}
    local function registry() return api and api.shared and api.shared.registry end

    -- All mods the loader knows about, in load order: [{ id, name, version, enabled, state, error?, warnings }]
    function L.mods()
        local R = registry()
        if not R then return {} end
        local out = {}
        for _, info in ipairs(R.list()) do out[#out + 1] = copyInfo(info) end
        return out
    end

    function L.get(id)
        local R = registry()
        local info = R and R.get(id)
        return info and copyInfo(info) or nil
    end

    -- Structured data-conflict report for enabled mods:
    --   { claims, kinds = {kind = {claims, conflicts}}, conflicts = [{kind, id, mods}], mods = {id = {claims, conflicts, with}} }
    function L.conflicts()
        local R = registry()
        if not R then return nil, "loader registry is unavailable" end
        return R.conflictReport()
    end

    -- One id in detail: { kind, id, owners = [{mod, active}], activeMods, conflict }
    function L.inspectConflict(kind, id)
        if type(kind) ~= "string" or kind == "" then error("Mod.loader.inspectConflict: kind must be text", 2) end
        if id == nil then error("Mod.loader.inspectConflict: id is required", 2) end
        local R = registry()
        if not R then return nil, "loader registry is unavailable" end
        return R.inspectConflict(kind, id)
    end

    -- Readable multi-line conflict summary.
    function L.conflictText()
        local R = registry()
        if not R then return nil, "loader registry is unavailable" end
        return require("core.conflicts").format(R.conflictReport())
    end

    local function profile(name)
        local R = registry()
        local p = R and R.profiles()
        if not p then return nil end
        return p
    end

    local function wrap(fn)
        return function(...)
            local p = profile()
            if not p then return nil, "loader registry is unavailable" end
            return p[fn](...)
        end
    end

    -- Mod profiles: named sets of enabled mods.
    L.profiles = {
        list = wrap("list"), get = wrap("get"), active = wrap("active"), save = wrap("save"),
        diff = wrap("diff"), apply = wrap("apply"), delete = wrap("delete"), rename = wrap("rename"),
    }
    return L
end

return M
