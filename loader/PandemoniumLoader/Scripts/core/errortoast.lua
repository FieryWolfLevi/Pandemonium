-- core.errortoast: shows a Lua script error as a short in-game toast (through api.ui_toast), rate limited and
-- naming the mod. The error is always logged elsewhere; this only makes it visible while playing.
local log = require("core.log")

local M = {}

M.GAP = 10        -- seconds between any two toasts
M.MOD_GAP = 60    -- seconds before the same mod may toast again
M.MAX_TEXT = 110  -- characters of the message that are shown
M.SECONDS = 6     -- how long a toast stays

M.clock = os.time
-- id -> display name; the registry replaces it with the manifest name.
M.nameOf = function(id) return id end

local lastAny, lastByMod, busy = nil, {}, false

function M.reset() lastAny, lastByMod, busy = nil, {}, false end

-- Pure rate limiter: true (and records the toast) when a toast for `key` may be shown at time `now`.
function M.allow(key, now)
    if lastAny and now - lastAny < M.GAP then return false end
    local last = lastByMod[key]
    if last and now - last < M.MOD_GAP then return false end
    lastAny, lastByMod[key] = now, now
    return true
end

-- The text of one toast.
function M.format(modId, message)
    local who
    if modId == nil or modId == "" then
        who = "PandemoniumLoader"
    elseif modId:sub(1, 7) == "loader:" then
        who = "PandemoniumLoader (" .. modId:sub(8) .. ")"
    else
        local ok, name = pcall(M.nameOf, modId)
        who = (ok and type(name) == "string" and name ~= "") and name or modId
    end
    local msg = tostring(message or ""):match("^[^\r\n]*") or ""
    if #msg > M.MAX_TEXT then msg = msg:sub(1, M.MAX_TEXT - 3) .. "..." end
    return string.format("%s: script error - %s", who, msg)
end

-- Reports one error. Returns true when a toast was queued. Never throws.
function M.report(modId, message)
    if busy then return false end
    busy = true
    local shown = false
    pcall(function()
        local key = (modId == nil or modId == "") and "loader" or modId
        if not M.allow(key, M.clock()) then return end
        local okT, toast = pcall(require, "api.ui_toast")
        if not okT then return end
        local okC, res = pcall(toast.toast, M.format(modId, message), M.SECONDS)
        shown = okC and res == true
        if not okC then log.warn("error toast failed: %s", tostring(res)) end
    end)
    busy = false
    return shown
end

return M
