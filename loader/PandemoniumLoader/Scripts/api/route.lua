-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.route: Mod.route, a small pure-Lua state machine for multi-step quests/routes
-- (three paintings, three visits, ...). State can live for the current game process
-- ("run", the default) or persist in Mod.data ("save").
local log = require("core.log")

local M = {}
M.DATA_PREFIX = "pndm.route."

local function trim(s)
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function normId(id)
    if type(id) == "number" then
        if id ~= math.floor(id) then return nil end
        id = tostring(id)
    end
    if type(id) ~= "string" then return nil end
    id = trim(id)
    if id == "" or #id > 128 then return nil end
    return id
end

local function stepName(s)
    if type(s) == "number" then
        if s ~= math.floor(s) then return nil end
        return tostring(s)
    end
    if type(s) ~= "string" then return nil end
    s = trim(s)
    if s == "" then return nil end
    return s
end

-- opts.now() -> epoch seconds for stored timestamps (tests inject a clock).
function M.forMod(m, api, Mod, opts)
    opts = opts or {}
    local modId = m.id
    local clock = opts.now or os.time

    local routes = {}     -- route id -> handle
    local runStates = {}  -- route id -> state, shared by every "run" route of this mod
    local t = {}

    local function logError(fmt, ...)
        log.modError(modId, "[route] " .. fmt, ...)
    end

    local function logWarn(fmt, ...)
        log.modWarn(modId, "[route] " .. fmt, ...)
    end

    local function timestamp()
        local v = clock()
        if type(v) ~= "number" then v = os.time() end
        return math.floor(v)
    end

    local function copyArray(src)
        local out = {}
        for i = 1, #src do out[i] = src[i] end
        return out
    end

    -- Persists { current, complete, at } for a "save" route. Returns true|nil, err.
    local function writeSave(sid, st)
        if not (Mod.data and type(Mod.data.set) == "function") then
            return false, "Mod.data is unavailable"
        end
        local ok, err = Mod.data.set(M.DATA_PREFIX .. sid, {
            current = st.current,
            complete = st.complete == true,
            at = st.at,
        })
        if not ok then return false, tostring(err or "cannot write Mod.data") end
        return true
    end

    function t.new(id, steps, routeOpts)
        local sid = normId(id)
        if not sid then error("Mod.route.new: id must be a non-empty string or an integer", 2) end
        if routes[sid] then return routes[sid] end

        if type(steps) ~= "table" then error("Mod.route.new: steps must be an array of step names", 2) end
        local list, seen, meta = {}, {}, {}
        for i = 1, #steps do
            local raw = steps[i]
            local name, room, interactable, onEnter
            if type(raw) == "table" then
                name = stepName(raw.name or raw.id)
                room = type(raw.room) == "string" and trim(raw.room) ~= "" and trim(raw.room) or nil
                interactable = type(raw.interactable) == "string" and trim(raw.interactable) ~= "" and trim(raw.interactable) or nil
                if raw.onEnter ~= nil and type(raw.onEnter) ~= "function" then
                    error("Mod.route.new: step #" .. i .. " onEnter must be a function", 2)
                end
                onEnter = raw.onEnter
            else
                name = stepName(raw)
            end
            if not name then
                error("Mod.route.new: step #" .. i .. " must be a non-empty string", 2)
            end
            if seen[name] then
                error("Mod.route.new: duplicate step '" .. name .. "'", 2)
            end
            seen[name] = true
            list[#list + 1] = name
            meta[name] = { name = name, room = room, interactable = interactable, onEnter = onEnter }
        end
        if #list == 0 then error("Mod.route.new: at least one step is required", 2) end

        if type(routeOpts) == "string" then routeOpts = { persist = routeOpts } end
        if routeOpts ~= nil and type(routeOpts) ~= "table" then
            error("Mod.route.new: options must be a table", 2)
        end
        local persist = (routeOpts and routeOpts.persist) or "run"
        if persist ~= "run" and persist ~= "save" then
            error("Mod.route.new: persist must be \"run\" or \"save\"", 2)
        end
        if persist == "save" and not (Mod.data and type(Mod.data.get) == "function") then
            logWarn("route '%s': Mod.data is unavailable, using run persistence", sid)
            persist = "run"
        end

        local st = nil
        local completeHandlers = {}
        local r = {
            id = sid,
            steps = copyArray(list),
            persist = persist,
        }

        local function indexOf(step)
            for i = 1, #list do if list[i] == step then return i end end
            return nil
        end

        -- Distinguish `r.fn(arg)` from `r:fn(arg)`.  The usual
        -- `(a == r) and b or a` idiom is wrong when the method is called with
        -- the colon form and no argument: `b` is nil, so the expression falls
        -- through to `a` (the route itself) and `advance()` treats it as a
        -- bogus step target.
        local function explicitArg(a, b)
            if a == r then return b end
            return a
        end

        local function defaultState()
            return { current = list[1], complete = false }
        end

        local function load()
            if st then return end
            if persist == "save" then
                local saved = Mod.data.get(M.DATA_PREFIX .. sid)
                if type(saved) == "table" and (saved.complete == true or seen[saved.current]) then
                    st = {
                        current = saved.complete == true and nil or saved.current,
                        complete = saved.complete == true,
                        at = saved.at,
                    }
                else
                    st = defaultState()
                    if type(saved) == "table" then
                        logWarn("route '%s': saved step is no longer in the route, starting over", sid)
                    end
                end
            else
                st = runStates[sid]
                if not st then
                    st = defaultState()
                    runStates[sid] = st
                end
            end
        end

        local function save()
            if persist ~= "save" then return true end
            local ok, err = writeSave(sid, st)
            if not ok then logError("route '%s': cannot save: %s", sid, tostring(err)) end
            return ok
        end

        -- A route is done when the completion flag is set or no current step is
        -- left.  Keeping both signals in sync matters after a reload or an
        -- external state write; the old check only looked at `complete`.
        local function isDone()
            load()
            return st.complete == true or st.current == nil
        end

        local function emitComplete()
            local copy = {}
            for i = 1, #completeHandlers do copy[i] = completeHandlers[i] end
            for _, fn in ipairs(copy) do
                local ok, err = pcall(fn)
                if not ok then logError("route '%s': onComplete failed: %s", sid, tostring(err)) end
            end
        end

        -- Current step name, or nil when the route is complete.
        function r.current()
            load()
            return st.current
        end

        function r.is(a, b)
            local step = explicitArg(a, b)
            if type(step) == "number" then step = tostring(step) end
            if type(step) ~= "string" then return false end
            load()
            return st.current ~= nil and st.current == step
        end

        function r.isComplete()
            return isDone()
        end

        -- The step that advance() would move to, or nil when this is the last step.
        function r.next()
            load()
            if isDone() then return nil end
            local i = indexOf(st.current)
            return i and list[i + 1] or nil
        end

        -- progress() -> { index = 1..n|nil, total = n, current = step|nil, complete = bool, room = string|nil }
        function r.progress()
            load()
            local i = st.current and indexOf(st.current) or nil
            local curMeta = st.current and meta[st.current] or nil
            return {
                index = i,
                total = #list,
                current = st.current,
                complete = isDone(),
                room = curMeta and curMeta.room or nil,
            }
        end

        function r.room()
            load()
            if isDone() or not st.current then return nil end
            local curMeta = meta[st.current]
            return curMeta and curMeta.room or nil
        end

        function r.stepInfo(a, b)
            local name = explicitArg(a, b)
            load()
            local key = name ~= nil and stepName(name) or st.current
            if not key or not meta[key] then return nil end
            local d = meta[key]
            return { name = d.name, room = d.room, interactable = d.interactable }
        end

        function r.bindWorld(a, b)
            local worldApi = explicitArg(a, b)
            worldApi = worldApi or (Mod and Mod.world)
            if type(worldApi) ~= "table" or type(worldApi.onEnterRoom) ~= "function" then
                return nil, "Mod.world.onEnterRoom is unavailable"
            end
            local off = worldApi.onEnterRoom(function(room, info)
                load()
                if st.complete or not st.current then return end
                local curMeta = meta[st.current]
                if not curMeta or not curMeta.room then return end
                local zone = type(info) == "table" and info.zone or nil
                if room == curMeta.room or zone == curMeta.room then
                    if curMeta.onEnter then
                        local ok, err = pcall(curMeta.onEnter, room, info, r)
                        if not ok then
                            logError("route '%s': step '%s' onEnter failed: %s", sid, st.current, tostring(err))
                        end
                    end
                end
            end)
            return off
        end

        -- advance()           moves to the next step.
        -- advance("current")  same, but only when "current" is the current step (guard form).
        -- advance("next")     moves when "next" is the next step (target form).
        -- Returns true, newCurrent (nil on completion) or false, err.
        function r.advance(a, b)
            local target = explicitArg(a, b)
            load()
            if st.complete then return false, "route is complete" end
            local i = indexOf(st.current)
            if not i then return false, "route state is invalid" end
            local nxt = list[i + 1]
            if target ~= nil then
                local name = stepName(target)
                if not name then return false, "step must be a non-empty string" end
                if name ~= st.current and name ~= nxt then
                    return false, "expected current step '" .. tostring(st.current) ..
                        "' or next step '" .. tostring(nxt) .. "', got '" .. name .. "'"
                end
            end
            if nxt then
                st.current = nxt
                st.at = timestamp()
            else
                st.current = nil
                st.complete = true
                st.at = timestamp()
            end
            save()
            if st.complete then emitComplete() end
            return true, st.current
        end

        -- reset() returns the route to its first step (callbacks and persistence stay installed).
        -- Accepts both r.reset() and r:reset().
        function r.reset()
            load()
            st.current = list[1]
            st.complete = false
            st.at = timestamp()
            save()
            return true
        end

        -- onComplete(fn) -> unsubscribe. Fires once each time the route completes.
        -- If the route is already complete, fn runs immediately.
        function r.onComplete(a, b)
            local fn = explicitArg(a, b)
            if type(fn) ~= "function" then error("Mod.route: onComplete expects a function", 2) end
            load()
            completeHandlers[#completeHandlers + 1] = fn
            if isDone() then
                local ok, err = pcall(fn)
                if not ok then logError("route '%s': onComplete failed: %s", sid, tostring(err)) end
            end
            return function()
                for k, f in ipairs(completeHandlers) do
                    if f == fn then table.remove(completeHandlers, k) return true end
                end
                return false
            end
        end

        -- Internal: clear in-memory state after Mod.route.clearRun().
        function r._resetMemory()
            if persist ~= "run" then return end
            st = defaultState()
        end

        routes[sid] = r
        return r
    end

    function t.get(id)
        local sid = normId(id)
        return sid and routes[sid] or nil
    end

    -- Clears every "run" route of this mod (call it when a new game/run starts, e.g. from an
    -- ending handler). "save" routes are left alone. Returns the number of in-memory entries cleared.
    function t.clearRun()
        local n = 0
        for k in pairs(runStates) do
            runStates[k] = nil
            n = n + 1
        end
        for _, r in pairs(routes) do r._resetMemory() end
        return n
    end

    -- The shared run-lifecycle detector (api/lifecycle) clears in-memory routes on every new game,
    -- zero-lives game over and ending. `opts.lifecycle` lets tests inject a fake detector.
    local lifecycle = opts.lifecycle
    if lifecycle == nil then
        local ok, mod = pcall(require, "api.lifecycle")
        if ok then lifecycle = mod end
    end
    local lifecycleLive = type(lifecycle) == "table" and type(lifecycle.on) == "function"
    if lifecycleLive and opts.lifecycle == nil and type(lifecycle.available) == "function" then
        local ok, live = pcall(lifecycle.available)
        lifecycleLive = ok and live == true
    end
    if lifecycleLive then
        local ok, off = pcall(lifecycle.on, "runReset", function()
            if m.enabled ~= false then t.clearRun() end
        end)
        if ok and type(off) == "function" and type(m.cleanups) == "table" then
            m.cleanups[#m.cleanups + 1] = function() pcall(off) end
        end
    end

    return t
end

return M
