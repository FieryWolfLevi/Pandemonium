-- core.inspector: live UObject inspection, property diffing, and watched-property polling.
-- Wired into Mod.debug.inspector (see api/debug.lua).
--
-- Everything here reads live engine objects on the game thread and degrades gracefully when native
-- reflection helpers are unavailable (e.g. in pure-Lua unit tests).
local log = require("core.log")
local ownership = require("core.ownership")

local I = {}

I.DEFAULT_LIMIT = 50
I.MAX_LIMIT = 200
I.DEFAULT_INTERVAL_MS = 500
I.MIN_INTERVAL_MS = 50

local function isValid(obj)
    if obj == nil then return false end
    if type(obj) == "table" and type(obj.IsValid) ~= "function" then return true end
    local ok, alive = pcall(function() return obj:IsValid() end)
    return ok and alive == true
end

local function safeName(obj)
    local ok, v = pcall(function() return obj:GetName() end)
    if ok and type(v) == "string" then return v end
    return nil
end

local function safeFullName(obj)
    local ok, v = pcall(function() return obj:GetFullName() end)
    if ok and type(v) == "string" then return v end
    return safeName(obj) or tostring(obj)
end

local function safeClass(obj)
    local ok, cls = pcall(function() return obj:GetClass() end)
    if not ok or cls == nil then return nil end
    local okN, name = pcall(function() return cls:GetName() end)
    return (okN and type(name) == "string") and name or nil
end

-- Reads a dotted property path such as "PlayerState.Score" on a UObject or table.
function I.readPath(obj, propPath)
    if obj == nil or type(propPath) ~= "string" or propPath == "" then
        return nil, "invalid object or property path"
    end
    local cur = obj
    for seg in propPath:gmatch("[^%.]+") do
        if cur == nil then return nil, "nil intermediate at '" .. seg .. "'" end
        local ok, val = pcall(function() return cur[seg] end)
        if not ok then return nil, tostring(val) end
        cur = val
    end
    return cur
end

-- Parses InspectObject's multiline text output into an ordered list of { name, kind, value, raw }.
-- Handles lines like "  PropName (BoolProperty @0x10) = true" or "  PropName = value".
function I.parseInspectText(text, filter)
    local props = {}
    if type(text) ~= "string" or text == "" then return props end
    local needle = type(filter) == "string" and filter ~= "" and filter:lower() or nil
    local first = true
    for line in text:gmatch("[^\r\n]+") do
        if first then
            first = false
        else
            local trimmed = line:match("^%s*(.-)%s*$")
            if trimmed ~= "" and trimmed ~= "(no properties)" then
                local name, meta, val
                -- Legacy/compact: "PropName (Kind @0x10) = value" or "PropName = value".
                name, meta, val = trimmed:match("^([%w_%.]+)%s*%(([^%)]+)%)%s*=%s*(.*)$")
                if not name then
                    name, val = trimmed:match("^([%w_%.]+)%s*[:=]%s*(.*)$")
                end
                -- Native InspectObject: "PropName<padding> Kind @0x0010 = value".
                if not name then
                    local kind
                    name, kind, val = trimmed:match("^([%w_%.]+)%s+([%a][%w_]*)%s+@0[xX][%da-fA-F]+%s*=%s*(.*)$")
                    if name then meta = kind end
                end
                if name then
                    if not needle or name:lower():find(needle, 1, true)
                        or (val and val:lower():find(needle, 1, true)) then
                        props[#props + 1] = { name = name, kind = meta, value = val or "", raw = trimmed }
                    end
                elseif not needle or trimmed:lower():find(needle, 1, true) then
                    props[#props + 1] = { name = trimmed, kind = nil, value = "", raw = trimmed }
                end
            end
        end
    end
    return props
end

-- Compares two snapshots (from snapshot()) or two { name = value } property maps.
-- Returns { changed = {{name, before, after}}, added = {{name, value}}, removed = {{name, value}} }.
function I.diff(before, after)
    local function toMap(src)
        local map = {}
        if type(src) ~= "table" then return map end
        if type(src.properties) == "table" then
            for _, p in ipairs(src.properties) do
                if type(p) == "table" and p.name ~= nil then map[p.name] = p.value end
            end
            return map
        end
        for k, v in pairs(src) do map[tostring(k)] = v end
        return map
    end
    local a, b = toMap(before), toMap(after)
    local changed, added, removed = {}, {}, {}
    local seen = {}
    for k, va in pairs(a) do
        seen[k] = true
        local vb = b[k]
        if vb == nil then
            removed[#removed + 1] = { name = k, value = va }
        elseif tostring(va) ~= tostring(vb) then
            changed[#changed + 1] = { name = k, before = va, after = vb }
        end
    end
    for k, vb in pairs(b) do
        if not seen[k] then added[#added + 1] = { name = k, value = vb } end
    end
    local byName = function(x, y) return x.name < y.name end
    table.sort(changed, byName)
    table.sort(added, byName)
    table.sort(removed, byName)
    return { changed = changed, added = added, removed = removed }
end

function I.forMod(m, _api, Mod, debugApi, opts)
    opts = opts or {}
    local modId = type(m) == "table" and tostring(m.id) or "?"
    local insp = {}
    local panel

    local function schedule(ms, fn)
        if opts.schedule then return opts.schedule(ms, fn) end
        if Mod and Mod.timer and type(Mod.timer.after) == "function" then
            return Mod.timer.after(ms, fn)
        end
        return nil
    end

    -- find(query, opts?) -> [ { object, name, fullName, class } ]
    -- query: class name (FindAllOf) or object path starting with "/" (StaticFindObject).
    -- opts: { filter? = substring, limit? = 50, includeCDO? = false }
    function insp.find(query, o)
        if type(query) ~= "string" or query == "" then
            return {}, "find: query must be a non-empty class name or object path"
        end
        o = o or {}
        local limit = math.max(1, math.min(I.MAX_LIMIT, math.floor(tonumber(o.limit) or I.DEFAULT_LIMIT)))
        local includeCDO = o.includeCDO == true
        local needle = type(o.filter) == "string" and o.filter ~= "" and o.filter:lower() or nil
        local raw = {}
        if query:sub(1, 1) == "/" then
            local sf = opts.staticFind or rawget(_G, "StaticFindObject")
            if type(sf) == "function" then
                local ok, obj = pcall(sf, query)
                if ok and obj ~= nil then raw[1] = obj end
            end
        else
            local fa = opts.findAll or rawget(_G, "FindAllOf")
            if type(fa) == "function" then
                local ok, list = pcall(fa, query)
                if ok and type(list) == "table" then raw = list end
            end
        end
        local out = {}
        for _, obj in ipairs(raw) do
            if #out >= limit then break end
            if isValid(obj) then
                local name = safeName(obj) or ""
                if includeCDO or not name:match("^Default__") then
                    local fullName = safeFullName(obj)
                    if not needle or fullName:lower():find(needle, 1, true) or name:lower():find(needle, 1, true) then
                        out[#out + 1] = {
                            object = obj,
                            name = name,
                            fullName = fullName,
                            class = safeClass(obj),
                        }
                    end
                end
            end
        end
        return out
    end

    -- snapshot(obj, opts?) -> { valid, name, fullName, class, properties, functions, raw } | nil, err
    -- opts: { depth? = 1, filter? = substring, includeFunctions? = true }
    function insp.snapshot(obj, o)
        if obj == nil then return nil, "snapshot: expected a UObject" end
        o = o or {}
        local valid = isValid(obj)
        local snap = {
            valid = valid,
            name = valid and safeName(obj) or nil,
            fullName = valid and safeFullName(obj) or tostring(obj),
            class = valid and safeClass(obj) or nil,
            properties = {},
            functions = {},
            raw = nil,
        }
        if not valid then return snap end
        if debugApi and type(debugApi.inspect) == "function" then
            local text = debugApi.inspect(obj, o.depth or 1)
            if type(text) == "string" then
                snap.raw = text
                snap.properties = I.parseInspectText(text, o.filter)
            end
        end
        if o.includeFunctions ~= false and debugApi and type(debugApi.functions) == "function" then
            local fns = debugApi.functions(obj)
            if type(fns) == "table" then
                local needle = type(o.filter) == "string" and o.filter ~= "" and o.filter:lower() or nil
                for _, fnName in ipairs(fns) do
                    if type(fnName) == "string" and (not needle or fnName:lower():find(needle, 1, true)) then
                        snap.functions[#snap.functions + 1] = fnName
                    end
                end
                table.sort(snap.functions)
            end
        end
        return snap
    end

    insp.diff = I.diff
    insp.readPath = I.readPath

    -- watch(targetOrGetter, propPaths, opts) -> handle { stop, isActive, poll, last } | nil, err
    -- Polls one or more dotted property paths on a UObject (or a getter fn() -> obj) and calls
    -- opts.onChange(changes, values) whenever any watched value changes.
    function insp.watch(target, propPaths, o)
        if target == nil then return nil, "watch: target object or getter is required" end
        if type(propPaths) == "string" then propPaths = { propPaths } end
        if type(propPaths) ~= "table" or #propPaths == 0 then
            return nil, "watch: propPaths must be a non-empty list of property names"
        end
        o = o or {}
        if type(o.onChange) ~= "function" then
            return nil, "watch: opts.onChange must be a function"
        end
        local interval = math.max(I.MIN_INTERVAL_MS, math.floor(tonumber(o.intervalMs) or I.DEFAULT_INTERVAL_MS))
        local active = true
        local lastValues = {}
        local initialized = false

        local function resolve()
            if type(target) == "function" then
                local ok, obj = pcall(target)
                return ok and obj or nil
            end
            return target
        end

        local function sample()
            if not active then return nil end
            local obj = resolve()
            if not isValid(obj) then return nil end
            local current, changes = {}, {}
            for _, path in ipairs(propPaths) do
                local val, err = I.readPath(obj, path)
                local repr = err ~= nil and ("<err:" .. err .. ">") or tostring(val)
                current[path] = val
                if initialized and lastValues[path] ~= repr then
                    changes[#changes + 1] = { name = path, before = lastValues[path], after = repr, value = val }
                end
                lastValues[path] = repr
            end
            initialized = true
            if #changes > 0 then
                local ok, err = pcall(o.onChange, changes, current)
                if not ok then
                    log.modError(modId, "[inspector] watch onChange failed: %s", tostring(err))
                end
            end
            return current, changes
        end

        local function tick()
            if not active then return end
            sample()
            if active then schedule(interval, tick) end
        end

        sample()
        schedule(interval, tick)

        local function stop()
            if not active then return false end
            active = false
            return true
        end
        ownership.defer(m, "inspector watch", function() stop() end)
        return {
            stop = stop,
            isActive = function() return active end,
            poll = sample,
            last = function()
                local copy = {}
                for k, v in pairs(lastValues) do copy[k] = v end
                return copy
            end,
        }
    end

    -- show(targetOrQuery, opts?) -> panel | nil, err. Renders a live inspector panel via Mod.ui.panel.
    function insp.show(targetOrQuery, o)
        if not (Mod and Mod.ui and type(Mod.ui.panel) == "function") then
            return nil, "Mod.ui.panel is unavailable"
        end
        if panel then pcall(function() panel:destroy() end); panel = nil end
        o = o or {}
        local obj = targetOrQuery
        if type(targetOrQuery) == "string" then
            local found = insp.find(targetOrQuery, { limit = 1, filter = o.filter, includeCDO = o.includeCDO })
            obj = found[1] and found[1].object or nil
        end
        if obj == nil then return nil, "no matching live object found" end
        local snap, err = insp.snapshot(obj, { depth = o.depth or 1, filter = o.filter, includeFunctions = false })
        if not snap then return nil, tostring(err) end
        local okP, p = pcall(Mod.ui.panel, {
            title = "Inspector: " .. tostring(snap.class or snap.name or "UObject"),
            x = o.x or 60, y = o.y or 60, width = o.width or 620, height = o.height or 440,
        })
        if not okP or not p then return nil, tostring(p) end
        panel = p
        pcall(function() p:text(tostring(snap.fullName)) end)
        local maxRows = math.max(1, math.floor(tonumber(o.maxRows) or 16))
        if #snap.properties == 0 then
            pcall(function() p:text("(no properties)") end)
        else
            for i = 1, math.min(maxRows, #snap.properties) do
                pcall(function() p:text(snap.properties[i].raw) end)
            end
        end
        pcall(function() p:button("Refresh", function() insp.show(targetOrQuery, o) end) end)
        pcall(function() p:button("Close", function() insp.hide() end) end)
        return p
    end

    function insp.hide()
        if not panel then return false end
        pcall(function() panel:destroy() end)
        panel = nil
        return true
    end

    ownership.defer(m, "inspector panel", function()
        if panel then pcall(function() panel:destroy() end); panel = nil end
    end)

    return insp
end

return I
