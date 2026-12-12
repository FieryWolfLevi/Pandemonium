-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.deprecate: wraps renamed/obsolete API names so old calls keep working but warn once per mod.
--   deprecate(tbl, "foo", { since="1.1.0", removeIn="2.0.0", replacement="Mod.bar", fn=impl,
--                           label="Mod.foo", modId="MyMod", report=function(msg) end })
-- Message: "uses deprecated Mod.foo (since 1.1, removed in 2.0) - use Mod.bar" (logged as "[MyMod] ...").
local log = require("core.log")
local semver = require("core.semver")

local function message(name, o)
    local label = o.label or ("Mod." .. name)
    local s = "uses deprecated " .. label
    local bits = {}
    if o.since then bits[#bits + 1] = "since " .. semver.short(o.since) end
    if o.removeIn then bits[#bits + 1] = "removed in " .. semver.short(o.removeIn) end
    if #bits > 0 then s = s .. " (" .. table.concat(bits, ", ") .. ")" end
    if o.replacement then s = s .. " - use " .. o.replacement end
    return s
end

local function deprecate(tbl, name, o)
    assert(type(tbl) == "table" and type(name) == "string", "deprecate(tbl, name, opts)")
    assert(type(o) == "table" and type(o.fn) == "function", "deprecate: opts.fn is required")
    local msg = message(name, o)
    local reported = false
    tbl[name] = function(...)
        if not reported then
            reported = true
            if o.modId then log.mod(o.modId, "%s", msg) else log.warn("%s", msg) end
            if o.report then pcall(o.report, msg) end
        end
        return o.fn(...)
    end
    return tbl[name]
end

return setmetatable({ message = message }, { __call = function(_, ...) return deprecate(...) end })
