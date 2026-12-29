-- Per-mod cleanup actions run in reverse acquisition order. Run every action even
-- when an earlier rollback fails, and retain the operation's context for the log.
local log = require("core.log")
local M = {}

-- Per-activation liveness contract (H31).
-- A mod record survives disable/re-enable and failure+retry; a mod id, m.enabled or a
-- record pointer alone cannot distinguish the old activation from the replacement.
-- modenv.create() calls activate(m) per load attempt and captures that activation in
-- the facade's alive closure; registry teardown/disable/rollback calls retire(m, act).
-- isLive(m, act) is the reusable check. H31 gates events, the game bus,
-- modenv-passed alive closures and the game/dialogue/text/UI/cutscene/net/bridge/
-- world/objects facades. H59 routes persistence facades (config/storage/data)
-- through inactiveReason(m, activation) so stale mutations reject with a stable
-- reason while cached reads, closed no-op flushes and legitimate cleanup/retry
-- closures stay intact. Remaining API consumers that still test m.enabled
-- directly can capture aliveFn(m) or check isLive(m, activation).
-- Bare records created by unit tests without an activation keep the historical enabled flag.
function M.activate(m)
    if type(m) ~= "table" then return nil end
    if type(m.activation) == "table" then m.activation.live = false end
    local activation = { live = true, mod = m, titleDelivered = {} }
    m.activation = activation
    return activation
end

function M.retire(m, activation)
    if type(activation) ~= "table" then return false end
    local wasLive = activation.live == true
    activation.live = false
    -- Leave the pointer in m.activation as a dead marker only when it is the current
    -- activation; a newer activation keeps its own pointer and liveness.
    if type(m) == "table" and m.activation == activation then
        activation.mod = m
    end
    return wasLive
end

function M.isLive(m, activation)
    return type(m) == "table" and type(activation) == "table"
        and activation.live == true and m.activation == activation
end

function M.alive(m, activation)
    if type(m) ~= "table" or m.enabled == false then return false end
    if activation ~= nil then return M.isLive(m, activation) end
    local current = m.activation
    if current ~= nil then return M.isLive(m, current) end
    return true -- legacy/bare record without an activation
end

function M.aliveFn(m)
    local activation = type(m) == "table" and m.activation or nil
    return function()
        if type(m) ~= "table" or m.enabled == false then return false end
        if activation ~= nil then return M.isLive(m, activation) end
        return true
    end
end

-- Stable reason for a persistence facade whose captured activation is no longer
-- current (H59). A dead activation always reports the same stale reason even
-- when the record was also disabled, while a live activation on a legacy/bare
-- disabled record keeps the historical "mod is disabled" wording. nil means live.
function M.inactiveReason(m, activation)
    if type(m) ~= "table" then return "mod is not active" end
    local id = tostring(m.id or "?")
    if activation ~= nil then
        if not M.isLive(m, activation) then
            return "mod '" .. id .. "' is not active"
        end
        if m.enabled == false then return "mod is disabled" end
        return nil
    end
    local current = m.activation
    if type(current) == "table" and not M.isLive(m, current) then
        return "mod '" .. id .. "' is not active"
    end
    if m.enabled == false then return "mod is disabled" end
    return nil
end

function M.removeCleanup(mod, entry)
    if type(mod) ~= "table" or entry == nil then return false end
    local removed = false
    if type(mod.cleanups) == "table" then
        local cleanups = mod.cleanups
        for i = #cleanups, 1, -1 do
            if cleanups[i] == entry then
                table.remove(cleanups, i)
                removed = true
            end
        end
    end
    if type(mod.failedCleanups) == "table" then
        local failed = mod.failedCleanups
        for i = #failed, 1, -1 do
            local item = failed[i]
            local fn = type(item) == "table" and item.fn or item
            if item == entry or fn == entry then
                table.remove(failed, i)
                removed = true
            end
        end
    end
    return removed
end

local deferInfo = setmetatable({}, { __mode = "k" })

-- opts.retryable = true explicitly marks an undo that can be retried safely until
-- it genuinely restores its owner. Unmarked cleanups are one-shot: replaying them
-- may double-run side effects or be a no-op after consuming their undo state.
function M.defer(mod, label, undo, opts)
    mod.cleanups = mod.cleanups or {}
    local entry = function()
        local ok, err = M.run(undo)
        if not ok then return false, label .. ": " .. err end
        return true
    end
    deferInfo[entry] = { retryable = type(opts) == "table" and opts.retryable == true, label = label }
    mod.cleanups[#mod.cleanups + 1] = entry
    return entry
end

function M.isRetryable(entry)
    local info = deferInfo[entry]
    return info ~= nil and info.retryable == true
end

function M.run(undo)
    local ok, result, detail = pcall(undo)
    if not ok then return false, tostring(result) end
    if result == false or (result == nil and detail ~= nil) then
        return false, tostring(detail or "operation rejected")
    end
    return true
end

function M.drain(actions)
    local errors = {}
    if type(actions) ~= "table" then return true end
    -- Snapshot the exact actions registered when drain starts. Failed operations may
    -- re-register themselves for a later retry; those new registrations must not loop
    -- inside this pass and must not make us skip an earlier original action.
    local snapshot, seen = {}, {}
    for i = 1, #actions do
        local undo = actions[i]
        if undo ~= nil and not seen[undo] then
            seen[undo] = true
            snapshot[#snapshot + 1] = undo
        end
    end
    for i = #actions, 1, -1 do
        local undo = actions[i]
        if undo ~= nil then
            if seen[undo] then table.remove(actions, i) end
        end
    end
    for i = #snapshot, 1, -1 do
        local ok, err = M.run(snapshot[i])
        if not ok then errors[#errors + 1] = err end
    end
    if #errors > 0 then return false, table.concat(errors, "; ") end
    return true
end

function M.failed(mod, label, err)
    if type(mod) ~= "table" then return end
    mod.cleanupFailed = true
    mod.cleanupFailureCount = (mod.cleanupFailureCount or 0) + 1
    -- Ownership failures are sticky until a retryable owner genuinely restores
    -- the state it recorded. External callers (rules.clear, cutscene finalize,
    -- UI release wrappers) never queue a retry, so their failures stay sticky.
    mod.cleanupFailureSticky = (mod.cleanupFailureSticky or 0) + 1
    mod.cleanupFailureMessage = tostring(label) .. ": " .. tostring(err)
    log.modError(mod.id, "cleanup failed: %s", mod.cleanupFailureMessage)
end

-- Marks a mod as holding state that cannot be reversed at runtime (requires restart on reload).
function M.markIrreversible(mod, reason)
    if type(mod) ~= "table" then return end
    mod.reloadBlocked = tostring(reason or "irreversible runtime state")
end

-- An unsubscribe that has already run is a completed cleanup.
function M.subscription(mod, label, off)
    local active = true
    local entry
    local function remove()
        if not active then return false end
        local ok, err = off()
        if ok ~= false then
            active = false
            M.removeCleanup(mod, entry)
            entry = nil
        end
        return ok, err
    end
    entry = M.defer(mod, label, function()
        if active then return remove() end
    end)
    return remove
end

-- Layer writes to a shared slot. Removing an older writer leaves the newer value
-- in place, and the last removal restores the original value.
function M.patch(actions, slots, key, read, write, value)
    local slot = slots[key]
    if not slot then
        slot = { original = read() }
        slots[key] = slot
    end
    local layer = { value = value, write = write }
    slot[#slot + 1] = layer
    actions[#actions + 1] = function()
        local top = slot[#slot] == layer
        for i = #slot, 1, -1 do
            if slot[i] == layer then table.remove(slot, i); break end
        end
        if #slot == 0 then slots[key] = nil end
        if top then
            local previous = slot[#slot]
            if previous then return previous.write(previous.value) end
            return write(slot.original)
        end
    end
    local ok, err = M.run(function() return write(value) end)
    local function update(nextValue)
        if slot[#slot] ~= layer then return nil end
        layer.value = nextValue
        return M.run(function() return write(nextValue) end)
    end
    return ok, err, update
end

local modSources = setmetatable({}, { __mode = "v" })
function M.trackDelegates(mod)
    if type(mod.dir) == "string" and mod.dir ~= "" then modSources[mod.dir] = mod end
end

-- Called by the native bridge for both BindDelegate and delegate:Add. Match the
-- calling script path so callbacks work even when their functions have no _ENV.
local function delegateOwner(source)
    local owner, length
    for dir, mod in pairs(modSources) do
        if source:sub(1, #dir + 1) == "@" .. dir and (not length or #dir > length) then
            owner, length = mod, #dir
        end
    end
    return owner
end

_G._PNDMOwnDelegate = function(remove, callbackSource)
    local level, owner = 2, nil
    while not owner do
        local frame = debug.getinfo(level, "S")
        if not frame then break end
        owner = delegateOwner(frame.source)
        level = level + 1
    end
    owner = owner or delegateOwner(callbackSource or "")
    if not owner then return end
    if not M.alive(owner) then
        local ok, err = M.run(remove)
        if not ok then M.failed(owner, "delegate", err) end
    else
        M.defer(owner, "delegate", remove)
    end
end

return M
