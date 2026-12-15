-- core.conflicts: one shared registry of data ids registered by mods.
--
-- Mods can register data under ids that live in the game's own namespaces (drink ids, card/skill-item ids,
-- rule names, soul ids, key-bind signatures, text keys). Two mods using the same id usually overwrite each
-- other's data, so every registration records its owner here. The Mods menu reads conflicts.list() (through
-- ModInfo.warnings) and shows a warning for every clash.
--
-- This module is pure Lua (no engine globals). The registry creates one instance and passes it to mods as
-- `api.shared.conflicts`; feature modules call:
--
--     conflicts.claim("drink", 3001, modId)          -- true, or false + reason when someone else owns it
--     conflicts.release("drink", 3001, modId)
--
-- Known kinds (new ones are accepted too, so future features need no change here):
--   "drink"   drink id
--   "card"    card / skill-item id (the game calls them skill items)
--   "rule"    rule name (see Mod.game.ruleNames)
--   "soul"    soul id
--   "keybind" key-bind signature such as "CTRL+F6"
--   "text"    game text-table key
--   "asset"   asset/reference replacement target

local conflicts = {}

conflicts.KINDS = { "asset", "drink", "card", "rule", "soul", "keybind", "text" }

local KIND_SET = {}
for _, k in ipairs(conflicts.KINDS) do KIND_SET[k] = true end

-- True for a kind this API version documents (unknown kinds are still accepted).
function conflicts.isKnownKind(kind) return KIND_SET[kind] == true end

local function sortedKeys(t)
    local out = {}
    for k in pairs(t) do out[#out + 1] = k end
    table.sort(out)
    return out
end

-- Creates an independent store. opts.onError(err) is called when a change listener throws.
function conflicts.new(opts)
    opts = opts or {}
    local C = { claims = {}, listeners = {}, version = 0 }

    local function notify()
        C.version = C.version + 1
        for _, fn in ipairs(C.listeners) do
            local ok, err = pcall(fn)
            if not ok and opts.onError then opts.onError(err) end
        end
    end

    -- Claims id for modId. Returns true when this mod is the only owner (or already owned it), otherwise
    -- false + a message. The conflicting claim is still recorded so the report can name both mods.
    function C.claim(kind, id, modId)
        if type(kind) ~= "string" or kind == "" then return false, "kind must be text" end
        if id == nil or tostring(id) == "" then return false, "id must not be empty" end
        if type(modId) ~= "string" or modId == "" then return false, "modId must be text" end
        local key = tostring(id)
        local byKind = C.claims[kind]
        if not byKind then byKind = {}; C.claims[kind] = byKind end
        local owners = byKind[key]
        if not owners then owners = {}; byKind[key] = owners end
        for _, owner in ipairs(owners) do
            if owner == modId then return true end -- the same mod registering again is not a conflict
        end
        owners[#owners + 1] = modId
        table.sort(owners)
        notify()
        if #owners > 1 then
            return false, string.format("%s '%s' is already provided by %s", kind, key, table.concat(owners, ", "))
        end
        return true
    end

    -- Removes one owner (for disable/unregister paths). Returns true if something was removed.
    function C.release(kind, id, modId)
        local byKind = C.claims[kind]
        local owners = byKind and byKind[tostring(id)]
        if not owners then return false end
        for i, owner in ipairs(owners) do
            if owner == modId then
                table.remove(owners, i)
                if #owners == 0 then byKind[tostring(id)] = nil end
                notify()
                return true
            end
        end
        return false
    end

    -- Removes every claim made by modId. Returns the number of removed claims.
    function C.releaseAll(modId)
        local n = 0
        for kind, byKind in pairs(C.claims) do
            for id, owners in pairs(byKind) do
                for i = #owners, 1, -1 do
                    if owners[i] == modId then
                        table.remove(owners, i)
                        n = n + 1
                    end
                end
                if #owners == 0 then byKind[id] = nil end
            end
            if next(byKind) == nil then C.claims[kind] = nil end
        end
        if n > 0 then notify() end
        return n
    end

    -- All owners of kind/id (a copy, sorted). Empty when unclaimed.
    function C.owners(kind, id)
        local byKind = C.claims[kind]
        local owners = byKind and byKind[tostring(id)]
        local out = {}
        for i, owner in ipairs(owners or {}) do out[i] = owner end
        return out
    end

    -- [{kind=, id=, mods={...}}] for every id claimed by two or more mods, sorted by kind then id.
    -- `active` is an optional predicate modId -> boolean; inactive claimants are ignored.
    function C.list(active)
        local out = {}
        for _, kind in ipairs(sortedKeys(C.claims)) do
            local byKind = C.claims[kind]
            for _, id in ipairs(sortedKeys(byKind)) do
                local mods = {}
                for _, owner in ipairs(byKind[id]) do
                    if not active or active(owner) then mods[#mods + 1] = owner end
                end
                if #mods > 1 then
                    out[#out + 1] = { kind = kind, id = id, mods = mods }
                end
            end
        end
        return out
    end

    -- Every claim made by modId: [{kind=, id=}], sorted.
    function C.claimsFor(modId)
        local out = {}
        for _, kind in ipairs(sortedKeys(C.claims)) do
            for id, owners in pairs(C.claims[kind]) do
                for _, owner in ipairs(owners) do
                    if owner == modId then out[#out + 1] = { kind = kind, id = id } end
                end
            end
        end
        table.sort(out, function(a, b)
            if a.kind ~= b.kind then return a.kind < b.kind end
            return a.id < b.id
        end)
        return out
    end

    -- Warning lines for modId (one per clash with another active mod). Empty when there is none.
    function C.warningsFor(modId, active)
        local out = {}
        for _, c in ipairs(C.list(active)) do
            local others = {}
            for _, owner in ipairs(c.mods) do
                if owner == modId then
                    for _, other in ipairs(c.mods) do
                        if other ~= modId then others[#others + 1] = other end
                    end
                end
            end
            if #others > 0 then
                out[#out + 1] = string.format("data conflict: %s '%s' is also used by %s",
                    c.kind, c.id, table.concat(others, ", "))
            end
        end
        return out
    end

    -- inspect(kind, id, active?) -> { kind, id, known, owners = { {mod=, active=} }, conflict = bool, activeMods = {...} }
    -- Describes one id, including claims that are not (yet) a conflict. `active` ignores inactive mods for `conflict`.
    function C.inspect(kind, id, active)
        local owners, activeMods = {}, {}
        for _, owner in ipairs(C.owners(kind, id)) do
            local isActive = not active or active(owner) and true or false
            owners[#owners + 1] = { mod = owner, active = isActive }
            if isActive then activeMods[#activeMods + 1] = owner end
        end
        return {
            kind = kind, id = tostring(id), known = conflicts.isKnownKind(kind),
            owners = owners, activeMods = activeMods, conflict = #activeMods > 1,
        }
    end

    -- report(active?) -> {
    --   claims = total claims, kinds = { kind = { claims = n, conflicts = n } },
    --   conflicts = [ {kind, id, mods} ],
    --   mods = { modId = { claims = n, conflicts = n, with = { otherModId = n } } } }
    -- Stable: every list is sorted.
    function C.report(active)
        local r = { claims = 0, kinds = {}, conflicts = C.list(active), mods = {} }
        local function modRow(id)
            local row = r.mods[id]
            if not row then row = { claims = 0, conflicts = 0, with = {} }; r.mods[id] = row end
            return row
        end
        for _, kind in ipairs(sortedKeys(C.claims)) do
            local k = { claims = 0, conflicts = 0 }
            r.kinds[kind] = k
            for _, id in ipairs(sortedKeys(C.claims[kind])) do
                for _, owner in ipairs(C.claims[kind][id]) do
                    k.claims, r.claims = k.claims + 1, r.claims + 1
                    modRow(owner).claims = modRow(owner).claims + 1
                end
            end
        end
        for _, c in ipairs(r.conflicts) do
            r.kinds[c.kind].conflicts = r.kinds[c.kind].conflicts + 1
            for _, a in ipairs(c.mods) do
                local row = modRow(a)
                row.conflicts = row.conflicts + 1
                for _, b in ipairs(c.mods) do
                    if a ~= b then row.with[b] = (row.with[b] or 0) + 1 end
                end
            end
        end
        return r
    end

    -- Removes every claim (used by tests and by a full rescan).
    function C.clear()
        local had = next(C.claims) ~= nil
        C.claims = {}
        if had then notify() end
    end

    -- onChange(fn): called after every claim/release. Returns an unsubscribe function.
    function C.onChange(fn)
        if type(fn) ~= "function" then return function() end end
        C.listeners[#C.listeners + 1] = fn
        return function()
            for i, f in ipairs(C.listeners) do
                if f == fn then table.remove(C.listeners, i); return end
            end
        end
    end

    function C.count()
        local n = 0
        for _, byKind in pairs(C.claims) do
            for _, owners in pairs(byKind) do n = n + #owners end
        end
        return n
    end

    return C
end

-- Readable multi-line text for a report returned by C.report().
function conflicts.format(report)
    local out = {}
    out[#out + 1] = string.format("%d claim(s), %d conflict(s)", report.claims or 0, #(report.conflicts or {}))
    for _, c in ipairs(report.conflicts or {}) do
        out[#out + 1] = string.format("  CONFLICT %s '%s': %s", c.kind, c.id, table.concat(c.mods, ", "))
    end
    local kinds = sortedKeys(report.kinds or {})
    for _, kind in ipairs(kinds) do
        local k = report.kinds[kind]
        out[#out + 1] = string.format("  %-8s claims=%d conflicts=%d", kind, k.claims, k.conflicts)
    end
    return table.concat(out, "\n")
end

return conflicts
