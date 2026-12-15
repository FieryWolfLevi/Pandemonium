-- Per-mod cleanup actions run in reverse acquisition order. Run every action even
-- when an earlier rollback fails, and retain the operation's context for the log.
local log = require("core.log")
local M = {}

function M.removeCleanup(mod, entry)
    if type(mod) ~= "table" or type(mod.cleanups) ~= "table" or entry == nil then return false end
    local cleanups = mod.cleanups
    for i = #cleanups, 1, -1 do
        if cleanups[i] == entry then
            table.remove(cleanups, i)
            return true
        end
    end
    return false
end

function M.defer(mod, label, undo)
    mod.cleanups = mod.cleanups or {}
    local entry = function()
        local ok, err = M.run(undo)
        if not ok then return false, label .. ": " .. err end
        return true
    end
    mod.cleanups[#mod.cleanups + 1] = entry
    return entry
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
    while #actions > 0 do
        local undo = table.remove(actions)
        if undo ~= nil then
            local ok, err = M.run(undo)
            if not ok then errors[#errors + 1] = err end
        end
    end
    if #errors > 0 then return false, table.concat(errors, "; ") end
    return true
end

function M.failed(mod, label, err)
    mod.cleanupFailed = true
    log.modError(mod.id, "cleanup failed: %s: %s", label, tostring(err))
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
    if owner.enabled == false then
        local ok, err = M.run(remove)
        if not ok then M.failed(owner, "delegate", err) end
    else
        M.defer(owner, "delegate", remove)
    end
end

return M
