-- core.log: tiny logger. Everything goes through print() so it lands in the loader log.
local log = {}

-- sink(line) receives a finished line without trailing newline. Tests replace it.
log.sink = function(line)
    print(line .. "\n")
end

local function emit(level, tag, fmt, ...)
    local msg
    if select("#", ...) > 0 then
        local ok, res = pcall(string.format, tostring(fmt), ...)
        if ok then
            msg = res
        else
            local parts = { tostring(fmt) }
            for i = 1, select("#", ...) do parts[#parts + 1] = tostring((select(i, ...))) end
            msg = table.concat(parts, " ")
        end
    else
        msg = tostring(fmt)
    end
    local prefix = tag and ("[" .. tag .. "] ") or "[Pandemonium] "
    if level ~= "INFO" then prefix = prefix .. level .. ": " end
    local ok = pcall(log.sink, prefix .. msg)
    return ok
end

function log.info(fmt, ...) return emit("INFO", nil, fmt, ...) end
function log.warn(fmt, ...) return emit("WARN", nil, fmt, ...) end
function log.error(fmt, ...) return emit("ERROR", nil, fmt, ...) end

-- Logs on behalf of a mod: "[ModId] message".
function log.mod(id, fmt, ...) return emit("INFO", id, fmt, ...) end
log.debugEnabled = false -- set from state.json "debug": true

function log.modWarn(id, fmt, ...) return emit("WARN", id, fmt, ...) end
function log.modDebug(id, fmt, ...)
    if not log.debugEnabled then return false end
    return emit("DEBUG", id, fmt, ...)
end
function log.modError(id, fmt, ...) return emit("ERROR", id, fmt, ...) end

return log
