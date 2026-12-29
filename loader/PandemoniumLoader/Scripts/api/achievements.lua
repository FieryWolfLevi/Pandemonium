-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.achievements: Mod.achievements, a shared vanilla Steam achievement guard.
--
-- While any mod has an active suppression, the local guard blocks
-- BCS_AchievementSubsystem:Unlock, AddStat and SetStatMax before the original runs, so no
-- vanilla achievement or stat is granted. Suppressions are reference-counted per mod and
-- removed automatically when the mod is disabled; the last removal uninstalls the hooks.
local ownership = require("core.ownership")

local M = {}

local HOOKS = {
    "/Script/Bacchus.BCS_AchievementSubsystem:Unlock",
    "/Script/Bacchus.BCS_AchievementSubsystem:AddStat",
    "/Script/Bacchus.BCS_AchievementSubsystem:SetStatMax",
}

local S = {
    suppressions = {},
    hooks = {},
    installed = false,
    seen = 0,
    blocked = 0,
}

local function reasonText(reason, label)
    if reason == nil then return "mod" end
    if type(reason) ~= "string" then return nil, label .. ": reason must be a string or nil" end
    local text = reason:match("^%s*(.-)%s*$")
    if text == "" then return "mod" end
    if #text > 128 then return nil, label .. ": reason must be at most 128 characters" end
    if text:find("[%c]") then return nil, label .. ": reason must not contain control characters" end
    return text
end

local function intercept(_, ...)
    S.seen = S.seen + 1
    if #S.suppressions == 0 then return end
    local n = select("#", ...)
    local ctx = n > 0 and select(n, ...) or nil
    if (type(ctx) == "userdata" or type(ctx) == "table") and type(ctx.skip) == "function" then
        S.blocked = S.blocked + 1
        ctx:skip()
    end
end

local function installHooks()
    if S.installed and #S.hooks > 0 then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return false, "RegisterHook is unavailable" end
    local handles = {}
    for _, path in ipairs(HOOKS) do
        local ok, a, b = pcall(reg, path, intercept, nil)
        if not ok or (a == nil or a == 0) then
            local un = rawget(_G, "UnregisterHook")
            if type(un) == "function" then
                for _, id in ipairs(handles) do pcall(un, id) end
            end
            return false, "could not hook " .. path .. ": " .. tostring(a)
        end
        handles[#handles + 1] = a
        if b ~= nil and b ~= 0 and b ~= a then handles[#handles + 1] = b end
    end
    S.hooks = handles
    S.installed = true
    return true
end

local function uninstallHooks()
    if #S.hooks == 0 then S.installed = false; return true end
    local un = rawget(_G, "UnregisterHook")
    if type(un) ~= "function" then return false, "UnregisterHook is unavailable" end
    local failure
    for _, id in ipairs(S.hooks) do
        local ok, removed = pcall(un, id)
        if not ok or removed == false then failure = tostring(removed or "UnregisterHook failed") end
    end
    if failure then return false, failure end
    S.hooks = {}
    S.installed = false
    return true
end

local function removeEntry(entry)
    if not entry.active then return true end
    entry.active = false
    for i = #S.suppressions, 1, -1 do
        if S.suppressions[i] == entry then table.remove(S.suppressions, i); break end
    end
    if entry.cleanup then
        pcall(ownership.removeCleanup, entry.mod, entry.cleanup)
        entry.cleanup = nil
    end
    if #S.suppressions == 0 then
        local ok, err = uninstallHooks()
        if not ok then return false, err end
    end
    return true
end

-- forMod(m, api, Mod) -> Mod.achievements
function M.forMod(m, api, Mod)
    local id = m.id
    local t = {}

    -- suppress(reason?) -> true, or nil, err. Adds one suppression owned by this mod.
    function t.suppress(reason)
        if m.enabled == false then return nil, "mod is disabled" end
        local text, err = reasonText(reason, "Mod.achievements.suppress")
        if not text then return nil, err end
        local ok, hookErr = installHooks()
        if not ok then return nil, "Mod.achievements.suppress: " .. tostring(hookErr) end
        local entry = { mod = m, modId = id, reason = text, active = true }
        entry.cleanup = ownership.defer(m, "achievement guard", function()
            return removeEntry(entry)
        end)
        S.suppressions[#S.suppressions + 1] = entry
        return true
    end

    -- restore(reason?) -> true, or nil, err. Removes this mod's most recent suppression
    -- (optionally only one with `reason`); the last removal uninstalls the guard hooks.
    function t.restore(reason)
        local wanted
        if reason ~= nil then
            local text, err = reasonText(reason, "Mod.achievements.restore")
            if not text then return nil, err end
            wanted = text
        end
        local entry
        for i = #S.suppressions, 1, -1 do
            local item = S.suppressions[i]
            if item.active and item.modId == id and (wanted == nil or item.reason == wanted) then
                entry = item
                break
            end
        end
        if not entry then
            if wanted then
                return nil, "no active suppression with reason '" .. wanted .. "'"
            end
            return nil, "no active suppression"
        end
        local ok, err = removeEntry(entry)
        if not ok then return nil, "Mod.achievements.restore: " .. tostring(err) end
        return true
    end

    -- isSuppressed() -> boolean. True while any mod holds a suppression.
    function t.isSuppressed()
        return #S.suppressions > 0
    end

    -- suppressions() -> { { mod = id, reason = text }, ... } copies in activation order.
    function t.suppressions()
        local out = {}
        for _, item in ipairs(S.suppressions) do
            if item.active then out[#out + 1] = { mod = item.modId, reason = item.reason } end
        end
        return out
    end

    -- status() -> { suppressed, hooks, seen, blocked } local guard-boundary counters.
    function t.status()
        return {
            suppressed = #S.suppressions > 0,
            hooks = #S.hooks,
            seen = S.seen,
            blocked = S.blocked,
        }
    end

    return t
end

-- Note: `m` and `api` are accepted to match the shared module contract.
return M
