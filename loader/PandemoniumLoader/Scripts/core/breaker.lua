-- core.breaker: per-mod consecutive-error circuit breaker for repeating callbacks
-- (timers, hooks, object listeners and frame-scheduled callbacks).
--
-- A callback state is independent of the mod's other callbacks: a broken timer does
-- not stop a hook or a healthy timer owned by the same mod. After THRESHOLD consecutive
-- unhandled errors the callback is marked quarantined, its trip handler runs once
-- (to cancel a timer or unregister a hook), and all later invocations are skipped
-- before user code runs. Error logging and toast attempts stop at that point, so a
-- failing callback cannot spam the loader log or the screen.
local log = require("core.log")

local B = {}

B.THRESHOLD = 3
B.MAX_SUMMARY = 160

-- mod id -> { callbacks = N, quarantined = N, errors = N } diagnostics
local stats = {}

local function summary(err)
    local text
    if type(err) == "string" then
        text = err
    else
        local ok, result = pcall(tostring, err)
        text = ok and result or "<unprintable error>"
    end
    text = text:match("^[^\r\n]*") or ""
    if #text > B.MAX_SUMMARY then text = text:sub(1, B.MAX_SUMMARY - 3) .. "..." end
    return text
end
B.summary = summary

local function toast(modId, message)
    local ok, errortoast = pcall(require, "core.errortoast")
    if ok and type(errortoast) == "table" and type(errortoast.report) == "function" then
        pcall(errortoast.report, modId, message)
    end
end

local function bump(modId, key)
    local row = stats[modId]
    if not row then
        row = { callbacks = 0, quarantined = 0, errors = 0 }
        stats[modId] = row
    end
    row[key] = (row[key] or 0) + 1
    return row
end

-- Read-only diagnostic snapshot (used by tests and diagnostics).
function B.stats(modId)
    if modId ~= nil then
        local row = stats[modId]
        if not row then return { callbacks = 0, quarantined = 0, errors = 0 } end
        return { callbacks = row.callbacks, quarantined = row.quarantined, errors = row.errors }
    end
    local out = {}
    for id, row in pairs(stats) do
        out[id] = { callbacks = row.callbacks, quarantined = row.quarantined, errors = row.errors }
    end
    return out
end

local keyedStates = setmetatable({}, { __mode = "k" })

function B.reset()
    stats = {}
    keyedStates = setmetatable({}, { __mode = "k" })
end

-- Internal cache-size probe for regression tests. Production diagnostics should use
-- B.stats; this helper intentionally reports only the number of retained callback
-- generations for one function identity.
function B._functionStateCount(fn)
    local byKey = keyedStates[fn]
    if not byKey then return 0 end
    local count = 0
    for _ in pairs(byKey) do count = count + 1 end
    return count
end

-- Create an independent breaker state for one callback registration.
-- opts: { modId, kind, label, threshold?, onTrip?(state, err), report? }
function B.new(opts)
    opts = opts or {}
    local modId = tostring(opts.modId or "?")
    local kind = tostring(opts.kind or "callback")
    local label = tostring(opts.label or kind)
    local threshold = tonumber(opts.threshold) or B.THRESHOLD
    if threshold ~= threshold or threshold < 1 or threshold == math.huge then
        threshold = B.THRESHOLD
    end
    threshold = math.floor(threshold)
    local onTrip = opts.onTrip
    local report = opts.report or toast
    local state = {
        modId = modId, kind = kind, label = label, threshold = threshold,
        consecutive = 0, totalErrors = 0, quarantined = false, trips = 0,
        logs = 0, toasts = 0, calls = 0, skipped = 0, lastError = nil,
        quarantinedAt = nil,
    }
    bump(modId, "callbacks")
    local function emitToast(message)
        state.toasts = state.toasts + 1
        pcall(report, modId, message)
    end

    -- Record a successful invocation. Any success clears the consecutive streak.
    function state:success()
        if self.quarantined then return false end
        self.consecutive = 0
        return true
    end

    -- Record an unhandled exception. Returns "quarantined" when this failure tripped
    -- the breaker, "failed" below the threshold, or "ignored" once already quarantined.
    function state:fail(err)
        if self.quarantined then return "ignored" end
        local msg = summary(err)
        self.lastError = msg
        self.consecutive = self.consecutive + 1
        self.totalErrors = self.totalErrors + 1
        bump(modId, "errors")
        if self.logs < threshold then
            self.logs = self.logs + 1
            log.modError(modId, "%s failed: %s", self.label, msg)
        end
        if self.consecutive >= threshold then
            self.quarantined = true
            self.trips = self.trips + 1
            self.quarantinedAt = self.consecutive
            bump(modId, "quarantined")
            log.modError(modId, "%s quarantined after %d consecutive errors: %s",
                self.label, threshold, msg)
            emitToast(string.format("%s quarantined after %d consecutive errors: %s",
                self.label, threshold, msg))
            if type(onTrip) == "function" then
                local ok, err = pcall(onTrip, self, msg)
                if not ok then
                    log.modError(modId, "quarantine handler for %s failed: %s", self.label, tostring(err))
                end
            end
            return "quarantined", msg
        end
        emitToast(string.format("%s failed: %s", self.label, msg))
        return "failed", msg
    end

    -- Count a skipped invocation after quarantine without running user code.
    function state:skip()
        if self.quarantined then self.skipped = self.skipped + 1 end
    end
    return state
end

-- Shared state for short-lived scheduling callbacks (Mod.nextTick, Mod.gameThread,
-- Mod.delay, Mod.timer.after/nextFrame) keyed by the Lua function identity. A
-- callback that reschedules itself on every frame keeps tripping the same state and
-- is eventually quarantined even though each call created a new handle.
--
-- `api`, `modId`, and `generation` isolate chains: the same callback function used by
-- a different scheduling API, another mod, or a reloaded mod instance receives a
-- fresh state instead of inheriting an unrelated chain's quarantine.
function B.forFunction(fn, opts)
    opts = opts or {}
    local key = tostring(opts.modId or "?") .. "\0" .. tostring(opts.api or "") .. "\0"
        .. tostring(opts.kind or "frame") .. "\0" .. tostring(opts.label or "callback")
    local generation = tostring(opts.generation or "")
    local byKey = keyedStates[fn]
    if not byKey then
        byKey = {}
        keyedStates[fn] = byKey
    end
    local entry = byKey[key]
    if entry and entry.generation == generation then
        return entry.state
    end

    -- A reload can deliberately reuse a function identity rooted in _G. Keeping
    -- generation in the map key retained every old breaker for as long as that
    -- function lived. Store one replaceable entry per logical callback instead.
    local state = B.new(opts)
    byKey[key] = { generation = generation, state = state }
    return state
end

return B
