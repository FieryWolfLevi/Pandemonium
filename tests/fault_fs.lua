-- Scoped fault injection for real disposable fixture files.
-- Every wrapper only intercepts the exact fixture path/mode passed to it; all
-- other files use the original stdio functions unchanged. Tests restore the
-- original functions in all cases, including assertion errors.
local F = {}

function F.with(overrides, fn)
    local origOpen, origRename, origRemove = io.open, os.rename, os.remove
    if overrides.open then io.open = overrides.open(origOpen) end
    if overrides.rename then os.rename = overrides.rename(origRename) end
    if overrides.remove then os.remove = overrides.remove(origRemove) end
    local ok, a, b, c = pcall(fn)
    io.open, os.rename, os.remove = origOpen, origRename, origRemove
    if not ok then error(a, 0) end
    return a, b, c
end

-- Wraps io.open for one exact path and mode.
-- behavior: open-error, open-throw, write-error, write-throw, write-partial,
--           flush-error, flush-throw, close-error, close-throw, close-partial.
function F.open(target, mode, behavior, options)
    options = options or {}
    local message = options.message
    return function(original)
        return function(path, m, ...)
            if path ~= target or (mode ~= nil and m ~= mode) then
                return original(path, m, ...)
            end
            if behavior == "open-error" then
                if options.errno ~= nil then return nil, message or "injected open failure", options.errno end
                return nil, message or "injected open failure"
            end
            if behavior == "open-throw" then error(message or "injected open exception") end
            local f, err = original(path, m, ...)
            if not f then return f, err end
            local wrapper = {}
            function wrapper:write(data)
                if behavior == "write-error" then return nil, message or "injected write failure" end
                if behavior == "write-throw" then error(message or "injected write exception") end
                if behavior == "write-partial" or behavior == "close-partial" then
                    local piece = tostring(data):sub(1, options.bytes or 1)
                    local res, werr = f:write(piece)
                    if not res then return nil, werr end
                    return self
                end
                local res, werr = f:write(data)
                if not res then return nil, werr end
                return self
            end
            function wrapper:flush()
                if behavior == "flush-error" then return nil, message or "injected flush failure" end
                if behavior == "flush-throw" then error(message or "injected flush exception") end
                return f:flush()
            end
            function wrapper:close()
                if behavior == "close-error" then f:close(); return nil, message or "injected close failure" end
                if behavior == "close-throw" then f:close(); error(message or "injected close exception") end
                if behavior == "close-partial" then f:close(); return nil, message or "injected close failure" end
                return f:close()
            end
            function wrapper:read(...) return f:read(...) end
            function wrapper:seek(...) return f:seek(...) end
            return wrapper
        end
    end
end

-- Wraps io.open for one exact source path. The returned handle fails after
-- `after_reads` successful reads (0 means the first read fails).
function F.read(target, behavior, options)
    options = options or {}
    local message = options.message
    return function(original)
        return function(path, m, ...)
            if path ~= target then return original(path, m, ...) end
            local f, err = original(path, m, ...)
            if not f then return f, err end
            local reads = 0
            return {
                read = function(_, ...)
                    reads = reads + 1
                    if reads > (options.after_reads or 0) then
                        if behavior == "read-error" then return nil, message or "injected read failure" end
                        if behavior == "read-throw" then error(message or "injected read exception") end
                    end
                    return f:read(...)
                end,
                seek = function(_, ...) return f:seek(...) end,
                close = function() return f:close() end,
            }
        end
    end
end

-- Wraps os.rename for one exact from -> to pair. options.calls may be a table
-- mapping call numbers to true to fail only those calls.
function F.rename(fromTarget, toTarget, behavior, options)
    options = options or {}
    local message = options.message
    local calls = 0
    return function(original)
        return function(from, to)
            if from == fromTarget and to == toTarget then
                calls = calls + 1
                if not options.calls or options.calls[calls] then
                    if behavior == "error" then return nil, message or "injected rename failure" end
                    if behavior == "throw" then error(message or "injected rename exception") end
                end
            end
            return original(from, to)
        end
    end
end

return F
