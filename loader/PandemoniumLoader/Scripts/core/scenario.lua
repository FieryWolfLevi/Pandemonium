-- core.scenario: isolated scenario controls for developer testing and live probes.
local ownership = require("core.ownership")
local eventLogger = require("core.event_logger")
local log = require("core.log")

local M = {}

local active = nil

function M.status()
    if not active then
        return { active = false, name = nil, durationMs = 0, cleanups = 0 }
    end
    return {
        active = true,
        name = active.name,
        durationMs = (os.clock() - active.startedAt) * 1000,
        cleanups = #active.cleanups,
    }
end

function M.defer(label, fn)
    if not active then return false, "no active scenario" end
    if type(fn) ~= "function" then error("scenario.defer expects a function", 2) end
    local cleanups = active.cleanups
    cleanups[#cleanups + 1] = function()
        local ok, err = ownership.run(fn)
        if not ok then return false, tostring(label or "cleanup") .. ": " .. err end
        return true
    end
    return true
end

function M.finish()
    if not active then
        return { name = nil, durationMs = 0, cleanupOk = true }
    end
    local current = active
    active = nil
    local cleanupOk, cleanupErr = ownership.drain(current.cleanups)
    local durationMs = (os.clock() - current.startedAt) * 1000
    eventLogger.record("loader", "scenarioFinish", current.name, cleanupOk)
    if not cleanupOk then
        log.warn("scenario '%s' cleanup had errors: %s", tostring(current.name), tostring(cleanupErr))
    end
    return {
        name = current.name,
        durationMs = durationMs,
        cleanupOk = cleanupOk,
        cleanupError = cleanupErr,
    }
end

function M.begin(name, opts)
    if type(name) ~= "string" or name == "" then
        error("scenario.begin expects a non-empty scenario name", 2)
    end
    opts = type(opts) == "table" and opts or {}
    if active then M.finish() end
    if opts.clearEventLog then eventLogger.clear() end
    if opts.eventLog then eventLogger.enable(type(opts.eventLog) == "table" and opts.eventLog or {}) end
    active = {
        name = name,
        startedAt = os.clock(),
        cleanups = {},
    }
    eventLogger.record("loader", "scenarioBegin", name)
    return M.status()
end

function M.resetState()
    if active then M.finish() end
    eventLogger.clear()
    local okL, lifecycle = pcall(require, "api.lifecycle")
    if okL and type(lifecycle) == "table" and type(lifecycle.reset) == "function" then
        pcall(lifecycle.reset)
    end
    return true
end

function M.reload(registry)
    local reg = registry
    if not reg then
        local okR, loaded = pcall(require, "core.registry")
        if okR then reg = loaded end
    end
    if type(reg) ~= "table" or type(reg.reload) ~= "function" then
        return { ok = false, status = "unavailable", restartRequired = false, errors = { "registry.reload unavailable" } }
    end
    return reg.reload()
end

function M.run(name, fn, opts)
    if type(fn) ~= "function" then error("scenario.run expects a function", 2) end
    M.begin(name, opts)
    local ok, res = xpcall(fn, debug.traceback)
    local summary = M.finish()
    return ok, res, summary
end

return M
