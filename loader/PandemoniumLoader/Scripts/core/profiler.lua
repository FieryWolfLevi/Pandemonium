-- core.profiler: per-mod callback timing for the profiling dashboard (Mod.debug.profiler).
--
-- Pure Lua. Hooks, timers and key handlers are wrapped with `wrap(modId, kind, label, fn)`.
-- While the profiler is disabled (the default) a wrapped function costs one boolean test; while it is
-- enabled every call records its wall time (os.clock, CPU seconds on the game thread) per mod, kind and label.
--
-- One shared instance (`profiler.shared`) serves all mods; tests create independent ones with `profiler.new`.

local P = {}

P.KINDS = { "hook", "timer", "key", "event", "other" }
P.MAX_LABELS = 512 -- distinct (mod, kind, label) rows kept; further labels are folded into "(other)"

local function ms(seconds) return seconds * 1000 end

-- opts.clock() -> seconds (default os.clock)
function P.new(opts)
    opts = opts or {}
    local clock = opts.clock or os.clock
    local S = { enabled = false, rows = {}, order = {}, startedAt = nil, dropped = 0 }
    local prof = {}

    local function row(modId, kind, label)
        local key = modId .. "\0" .. kind .. "\0" .. label
        local r = S.rows[key]
        if r then return r end
        if #S.order >= P.MAX_LABELS then
            key = modId .. "\0" .. kind .. "\0(other)"
            r = S.rows[key]
            if r then return r end
            label = "(other)"
        end
        r = { mod = modId, kind = kind, label = label, calls = 0, errors = 0, total = 0, max = 0, last = 0 }
        S.rows[key] = r
        S.order[#S.order + 1] = key
        return r
    end

    function prof.enable()
        if not S.enabled then
            S.enabled = true
            S.startedAt = S.startedAt or clock()
        end
        return true
    end

    function prof.disable() S.enabled = false; return true end
    function prof.isEnabled() return S.enabled end

    function prof.reset()
        S.rows, S.order, S.startedAt = {}, {}, S.enabled and clock() or nil
        return true
    end

    -- Records one finished call (seconds). Used by wrap() and available for custom measurements.
    function prof.record(modId, kind, label, seconds, failed)
        if not S.enabled then return false end
        if type(seconds) ~= "number" or seconds < 0 then return false end
        local r = row(tostring(modId), tostring(kind), tostring(label))
        r.calls = r.calls + 1
        r.total = r.total + seconds
        r.last = seconds
        if seconds > r.max then r.max = seconds end
        if failed then r.errors = r.errors + 1 end
        return true
    end

    -- Returns fn wrapped so that each call is timed while the profiler is enabled. Errors propagate unchanged.
    function prof.wrap(modId, kind, label, fn)
        if type(fn) ~= "function" then return fn end
        return function(...)
            if not S.enabled then return fn(...) end
            local t0 = clock()
            local res = table.pack(pcall(fn, ...))
            prof.record(modId, kind, label, clock() - t0, not res[1])
            if not res[1] then error(res[2], 0) end
            return table.unpack(res, 2, res.n)
        end
    end

    -- Runs fn() under measurement (also when disabled it just calls fn). Returns fn's results.
    function prof.measure(modId, kind, label, fn, ...)
        return prof.wrap(modId, kind, label, fn)(...)
    end

    -- Snapshot: { enabled, elapsed, totalCalls, totalMs, mods = [{mod, calls, errors, totalMs, maxMs,
    --   rows = [{kind, label, calls, errors, totalMs, avgMs, maxMs, lastMs}]}] }, mods sorted by totalMs desc.
    -- filter: optional mod id.
    function prof.snapshot(filter)
        local byMod, mods = {}, {}
        for _, key in ipairs(S.order) do
            local r = S.rows[key]
            if r and (filter == nil or r.mod == filter) then
                local m = byMod[r.mod]
                if not m then
                    m = { mod = r.mod, calls = 0, errors = 0, totalMs = 0, maxMs = 0, rows = {} }
                    byMod[r.mod] = m
                    mods[#mods + 1] = m
                end
                local tm = ms(r.total)
                m.calls, m.errors, m.totalMs = m.calls + r.calls, m.errors + r.errors, m.totalMs + tm
                if ms(r.max) > m.maxMs then m.maxMs = ms(r.max) end
                m.rows[#m.rows + 1] = {
                    kind = r.kind, label = r.label, calls = r.calls, errors = r.errors,
                    totalMs = tm, avgMs = r.calls > 0 and tm / r.calls or 0,
                    maxMs = ms(r.max), lastMs = ms(r.last),
                }
            end
        end
        local totalCalls, totalMs = 0, 0
        for _, m in ipairs(mods) do
            totalCalls, totalMs = totalCalls + m.calls, totalMs + m.totalMs
            table.sort(m.rows, function(a, b)
                if a.totalMs ~= b.totalMs then return a.totalMs > b.totalMs end
                if a.kind ~= b.kind then return a.kind < b.kind end
                return a.label < b.label
            end)
        end
        table.sort(mods, function(a, b)
            if a.totalMs ~= b.totalMs then return a.totalMs > b.totalMs end
            return a.mod < b.mod
        end)
        return {
            enabled = S.enabled,
            elapsed = S.startedAt and (clock() - S.startedAt) or 0,
            totalCalls = totalCalls, totalMs = totalMs, mods = mods,
        }
    end

    -- Fixed-width text dashboard. opts: { top = rows per mod (default 5), mod = filter }
    function prof.dashboard(o)
        o = o or {}
        local top = math.max(1, math.floor(tonumber(o.top) or 5))
        local snap = prof.snapshot(o.mod)
        local out = {}
        out[#out + 1] = string.format("Pandemonium profiler  [%s]  elapsed %.1fs  calls %d  total %.3f ms",
            snap.enabled and "ON" or "OFF", snap.elapsed, snap.totalCalls, snap.totalMs)
        if #snap.mods == 0 then
            out[#out + 1] = "(no samples)"
            return table.concat(out, "\n")
        end
        out[#out + 1] = string.format("%-22s %-6s %-28s %7s %6s %10s %9s %9s", "mod", "kind", "label",
            "calls", "errs", "total ms", "avg ms", "max ms")
        for _, m in ipairs(snap.mods) do
            out[#out + 1] = string.format("%-22s %-6s %-28s %7d %6d %10.3f %9s %9.3f", m.mod:sub(1, 22), "*", "(all)",
                m.calls, m.errors, m.totalMs, "", m.maxMs)
            for i = 1, math.min(top, #m.rows) do
                local r = m.rows[i]
                out[#out + 1] = string.format("%-22s %-6s %-28s %7d %6d %10.3f %9.4f %9.3f", "", r.kind,
                    r.label:sub(1, 28), r.calls, r.errors, r.totalMs, r.avgMs, r.maxMs)
            end
        end
        return table.concat(out, "\n")
    end

    return prof
end

P.shared = P.new()

return P
