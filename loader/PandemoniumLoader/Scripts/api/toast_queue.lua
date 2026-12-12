-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.toast_queue: pure bookkeeping for on-screen notifications (unit tested). api.ui_toast renders it.
local M = {}

function M.new(maxVisible)
    local q = { max = maxVisible or 5, items = {}, nextId = 1 }
    -- Adds a toast; seconds is clamped to 0.5..30. Returns id.
    function q.push(text, seconds, now)
        text = tostring(text or "")
        if text == "" then return nil end
        if #text > 200 then text = text:sub(1, 197) .. "..." end
        seconds = tonumber(seconds) or 4
        if seconds < 0.5 then seconds = 0.5 elseif seconds > 30 then seconds = 30 end
        local id = q.nextId; q.nextId = id + 1
        q.items[#q.items + 1] = { id = id, text = text, expires = now + seconds }
        while #q.items > q.max do table.remove(q.items, 1) end -- oldest is dropped first
        return id
    end
    -- Drops expired toasts; returns the live list (oldest first) and the earliest expiry (or nil).
    function q.active(now)
        local keep, nextExp = {}, nil
        for _, it in ipairs(q.items) do
            if it.expires > now then
                keep[#keep + 1] = it
                if not nextExp or it.expires < nextExp then nextExp = it.expires end
            end
        end
        q.items = keep
        return keep, nextExp
    end
    function q.clear() q.items = {} end
    return q
end

return M
