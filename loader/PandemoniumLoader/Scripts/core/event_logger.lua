-- core.event_logger: opt-in, bounded ring-buffer event logger for developer diagnostics.
-- Disabled by default; never retains raw UObject/userdata references.
local log = require("core.log")

local M = {}

local DEFAULT_MAX = 500
local MIN_MAX = 1
local MAX_MAX = 10000

local enabled = false
local mirror = false
local maxEntries = DEFAULT_MAX
local filterSet = nil -- nil means accept all events
local buffer = {}
local head = 0
local count = 0
local seq = 0
local dropped = 0
local listeners = {}

local function clampMax(n)
    local v = tonumber(n)
    if not v or v ~= v then return DEFAULT_MAX end
    v = math.floor(v)
    if v < MIN_MAX then return MIN_MAX end
    if v > MAX_MAX then return MAX_MAX end
    return v
end

local function normalizeFilter(f)
    if f == nil then return nil end
    if type(f) == "string" then
        if f == "" then return nil end
        return { [f] = true }
    end
    if type(f) == "table" then
        local set = {}
        local any = false
        for k, v in pairs(f) do
            if type(k) == "number" and type(v) == "string" and v ~= "" then
                set[v] = true
                any = true
            elseif type(k) == "string" and v then
                set[k] = true
                any = true
            end
        end
        return any and set or nil
    end
    return nil
end

-- Summarize arguments without retaining userdata or large tables.
local function summarizeValue(v, depth)
    local t = type(v)
    if t == "nil" or t == "boolean" or t == "number" then
        return tostring(v)
    elseif t == "string" then
        if #v > 80 then return string.format("%q", v:sub(1, 77) .. "...") end
        return string.format("%q", v)
    elseif t == "userdata" then
        local ok, name = pcall(function() return v:GetName() end)
        if ok and type(name) == "string" and name ~= "" then return "<UObject:" .. name .. ">" end
        return "<userdata>"
    elseif t == "table" then
        if depth >= 1 then return "{...}" end
        local parts = {}
        local n = 0
        for k, val in pairs(v) do
            n = n + 1
            if n > 4 then parts[#parts + 1] = "..."; break end
            parts[#parts + 1] = tostring(k) .. "=" .. summarizeValue(val, depth + 1)
        end
        return "{" .. table.concat(parts, ", ") .. "}"
    end
    return "<" .. t .. ">"
end

local function summarizeArgs(...)
    local n = select("#", ...)
    if n == 0 then return "" end
    local parts = {}
    local limit = n > 6 and 6 or n
    for i = 1, limit do
        parts[#parts + 1] = summarizeValue(select(i, ...), 0)
    end
    if n > limit then parts[#parts + 1] = "..." end
    return table.concat(parts, ", ")
end

local function rebuildCapacity(newMax)
    if newMax == maxEntries then return end
    local current = M.entries()
    maxEntries = newMax
    buffer = {}
    head = 0
    count = 0
    local start = 1
    if #current > maxEntries then
        dropped = dropped + (#current - maxEntries)
        start = #current - maxEntries + 1
    end
    for i = start, #current do
        count = count + 1
        head = count
        buffer[head] = current[i]
    end
end

function M.enable(opts)
    opts = type(opts) == "table" and opts or {}
    if opts.maxEntries ~= nil then rebuildCapacity(clampMax(opts.maxEntries)) end
    if opts.mirror ~= nil then mirror = opts.mirror == true end
    if opts.filter ~= nil then filterSet = normalizeFilter(opts.filter)
    elseif opts.clearFilter then filterSet = nil end
    enabled = true
    return true
end

function M.disable()
    enabled = false
    return true
end

function M.isEnabled()
    return enabled
end

function M.clear()
    local prev = count
    buffer = {}
    head = 0
    count = 0
    return prev
end

function M.reset()
    enabled = false
    mirror = false
    maxEntries = DEFAULT_MAX
    filterSet = nil
    buffer = {}
    head = 0
    count = 0
    seq = 0
    dropped = 0
    listeners = {}
end

function M.stats()
    return {
        enabled = enabled,
        count = count,
        dropped = dropped,
        maxEntries = maxEntries,
        seq = seq,
    }
end

function M.record(source, event, ...)
    if not enabled then return false end
    local src = tostring(source or "loader")
    local ev = tostring(event or "?")
    if filterSet and not filterSet[ev] and not filterSet[src .. ":" .. ev] then
        return false
    end
    seq = seq + 1
    local entry = {
        seq = seq,
        time = os.clock(),
        source = src,
        event = ev,
        summary = summarizeArgs(...),
    }
    if count < maxEntries then
        count = count + 1
        head = (head % maxEntries) + 1
    else
        head = (head % maxEntries) + 1
        dropped = dropped + 1
    end
    buffer[head] = entry
    if mirror then
        if entry.summary ~= "" then
            log.info("[EventLog] %s:%s (%s)", src, ev, entry.summary)
        else
            log.info("[EventLog] %s:%s", src, ev)
        end
    end
    if #listeners > 0 then
        local snap = { table.unpack(listeners) }
        for _, fn in ipairs(snap) do
            pcall(fn, entry)
        end
    end
    return true
end

function M.entries(limit)
    local out = {}
    if count == 0 then return out end
    local startIdx
    if count < maxEntries then
        startIdx = 1
    else
        startIdx = (head % maxEntries) + 1
    end
    local n = count
    if limit ~= nil then
        local l = math.floor(tonumber(limit) or count)
        if l <= 0 then return out end
        if l < n then
            startIdx = ((startIdx - 1 + (n - l)) % maxEntries) + 1
            n = l
        end
    end
    for i = 0, n - 1 do
        local idx = ((startIdx - 1 + i) % maxEntries) + 1
        local e = buffer[idx]
        if e then
            out[#out + 1] = {
                seq = e.seq,
                time = e.time,
                source = e.source,
                event = e.event,
                summary = e.summary,
            }
        end
    end
    return out
end

function M.onEvent(fn)
    if type(fn) ~= "function" then error("eventLogger.onEvent expects a function", 2) end
    listeners[#listeners + 1] = fn
    return function()
        for i = #listeners, 1, -1 do
            if listeners[i] == fn then table.remove(listeners, i); return true end
        end
        return false
    end
end

return M
