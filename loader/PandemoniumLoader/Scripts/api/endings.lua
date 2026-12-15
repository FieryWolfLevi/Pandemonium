local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.endings: Mod.endings. The 11 vanilla ending ids/titles/headings are pure data and work
-- offline. The "ending" observer watches newly created ending state objects; its engine paths are
-- untested (see PATHS below), so it fails soft and costs nothing when it cannot find them.
-- Mod.endings.add() is an experimental stub: there is no verified way to trigger a custom ending.
local log = require("core.log")

local M = {}

-- The 11 vanilla endings, in the order the game's text table uses (END_000, END_010, ... END_100).
-- Titles and headings come from the game's ending text (Trophy/EndingCall tables).
local VANILLA = {
    { id = "END_000", title = "Perdition", heading = "BAD" },
    { id = "END_010", title = "Lussuria", heading = "BAD" },
    { id = "END_020", title = "Riveder le Stelle", heading = "TRUE END?" },
    { id = "END_030", title = "Cocytus", heading = "BAD" },
    { id = "END_040", title = "Darling Died", heading = "BAD" },
    { id = "END_050", title = "Self-Pollution", heading = "BAD" },
    { id = "END_060", title = "Pandora's Box", heading = "BAD" },
    { id = "END_070", title = "Behold, Hell Is Within You", heading = "BAD" },
    { id = "END_080", title = "Goddess Regained", heading = "TRUE" },
    { id = "END_090", title = "Paradise Lost", heading = "HAPPY" },
    { id = "END_100", title = "A Toast to Hell", heading = "HAPPY" },
}

M.HEADINGS = { "BAD", "TRUE END?", "TRUE", "HAPPY" }
M.EVENT = "ending"

-- Ending-state detection normally lives in api/lifecycle, which registers one observer per process
-- (the GameplayAbility and UserWidget base classes). This module then only maps the reported object
-- to one of the 11 vanilla ids and fans the event out to the mod's handlers. Without a lifecycle
-- detector (headless tests, a runtime without the native primitives) the old per-mod Mod.onObject
-- observer is used as a fallback so Mod.endings still works on its own.
local PATHS = {
    -- untested: base class of the GA_MainGameState_Ending* abilities.
    abilityBase = "/Script/GameplayAbilities.GameplayAbility",
    -- tested class; catches WB_Ending_* widgets.
    widgetBase = "/Script/UMG.UserWidget",
}
local CLASS_PREFIXES = { "GA_MainGameState_Ending", "WB_Ending" }

local function copyEntry(e)
    return { id = e.id, title = e.title, heading = e.heading, textKey = e.id }
end

local function normalized(s)
    return (tostring(s):lower():gsub("[^%w]", ""))
end

local function valid(o)
    if o == nil or (type(o) ~= "userdata" and type(o) ~= "table") then return nil end
    local ok, v = pcall(function() return o:IsValid() end)
    if ok and v == true then return o end
    return nil
end

local function className(obj)
    local ok, name = pcall(function()
        return obj:GetClass():GetFName():ToString()
    end)
    if ok and type(name) == "string" then return name end
    ok, name = pcall(function() return obj:GetClass():GetName() end)
    if ok and type(name) == "string" then return name end
    return nil
end

local function address(obj)
    local ok, a = pcall(function() return obj:GetAddress() end)
    if ok then return a end
    return nil
end

local function findByNormalized(v)
    local n = normalized(v)
    if n == "" then return nil end
    for _, e in ipairs(VANILLA) do
        if normalized(e.id) == n or normalized(e.title) == n then return e.id end
    end
    return nil
end

local function idFromValue(v)
    if type(v) == "string" then
        local upper = v:upper()
        local key = upper:match("(END_%d%d%d)")
        if key and findByNormalized(key) then return key end
        return findByNormalized(v)
    end
    if type(v) == "number" and v == math.floor(v) then
        -- Exact id first: 0 .. 100 in steps of 10.
        if v >= 0 and v <= 100 and v % 10 == 0 then
            local id = string.format("END_%03d", v)
            if findByNormalized(id) then return id end
        end
        -- Zero-based ending index (0..10), then one-based (1..11) as a fallback.
        if v >= 0 and v <= 10 then
            local id = string.format("END_%03d", v * 10)
            if findByNormalized(id) then return id end
        end
        if v >= 1 and v <= 11 then
            local id = string.format("END_%03d", (v - 1) * 10)
            if findByNormalized(id) then return id end
        end
        return nil
    end
    -- FName / FText / enum wrappers expose ToString().
    local ok, s = pcall(function() return v:ToString() end)
    if ok and type(s) == "string" then return idFromValue(s) end
    return nil
end

-- Best-effort read of an ending id from an ending state object. Returns "END_NNN" or nil.
-- Tries the plausible property names and falls back to a title/text-key match.
function M.resolveId(obj)
    if not valid(obj) then return nil end
    local props = {
        "EndingID", "EndingId", "EndingIndex", "EndingNo", "EndingNumber", "EndingType",
        "Ending", "TextKey", "EndingTextKey", "EndingKey", "EndingName", "Title",
    }
    for _, key in ipairs(props) do
        local ok, v = pcall(function() return obj[key] end)
        if ok then
            local id = idFromValue(v)
            if id then return id end
        end
    end
    local cn = className(obj)
    if cn then
        local key = cn:upper():match("(END_%d%d%d)")
        if key and findByNormalized(key) then return key end
    end
    return nil
end

function M.list()
    local out = {}
    for i, e in ipairs(VANILLA) do out[i] = copyEntry(e) end
    return out
end

function M.get(id)
    if type(id) == "number" then id = idFromValue(id) end
    if type(id) ~= "string" then return nil end
    local key = id:upper():match("(END_%d%d%d)") or id
    for _, e in ipairs(VANILLA) do
        if e.id:upper() == key:upper() or normalized(e.title) == normalized(id) then
            return copyEntry(e)
        end
    end
    return nil
end

function M.forMod(m, api, Mod, opts)
    opts = opts or {}
    local modId = m.id
    local e = {
        event = M.EVENT,
        headings = { M.HEADINGS[1], M.HEADINGS[2], M.HEADINGS[3], M.HEADINGS[4] },
        vanilla = M.list(),
    }
    local handlers = {}
    local custom, customOrder = {}, {}
    local installed = false
    local warnedAdd, warnedResolve = false, false
    local warnedPath = {}
    local seen = {}
    local subscription = nil

    local function logError(fmt, ...) log.modError(modId, "[endings] " .. fmt, ...) end
    local function logWarn(fmt, ...) log.modWarn(modId, "[endings] " .. fmt, ...) end

    local function emit(id, info)
        local copy = {}
        for i = 1, #handlers do copy[i] = handlers[i] end
        for _, fn in ipairs(copy) do
            local ok, err = pcall(fn, id, info)
            if not ok then logError("'ending' handler failed: %s", tostring(err)) end
        end
        return #copy
    end

    local function report(id, info)
        info = type(info) == "table" and info or {}
        local obj = info.object
        local cn = info.className or (obj and className(obj)) or "?"
        -- The lifecycle resolver is generic; this module knows the 11 titles as well.
        if obj ~= nil then id = M.resolveId(obj) or id end
        if not id and not warnedResolve then
            warnedResolve = true
            logWarn("ending state '%s': cannot read an ending id (handler receives nil); " ..
                "probe its properties and extend the resolver", cn)
        end
        emit(id, { id = id, className = cn, object = obj })
    end

    -- Fallback observer used only when api/lifecycle is not available (headless tests or a runtime
    -- without RegisterHook/NotifyOnNewObject). The normal path registers one shared observer.
    local function onObject(obj)
        if not valid(obj) then return end
        local cn = className(obj)
        if not cn then return end
        local match = false
        for _, prefix in ipairs(CLASS_PREFIXES) do
            if cn:sub(1, #prefix) == prefix then match = true break end
        end
        if not match then return end
        local key = address(obj)
        if key == nil then key = tostring(obj) end
        if seen[key] then return end
        seen[key] = true
        -- Ending states are created before their parameters are initialized. Read the id one frame
        -- later when the timer API is available; tests and early callers fall back to an immediate read.
        if Mod.timer and type(Mod.timer.nextFrame) == "function" then
            Mod.timer.nextFrame(function()
                local id = M.resolveId(obj)
                report(id, { id = id, className = cn, object = obj })
            end)
        else
            local id = M.resolveId(obj)
            report(id, { id = id, className = cn, object = obj })
        end
    end

    local lifecycle = opts.lifecycle
    if lifecycle == nil then
        local ok, mod = pcall(require, "api.lifecycle")
        if ok then lifecycle = mod end
    end
    local useLifecycle = type(lifecycle) == "table" and type(lifecycle.on) == "function"
    if useLifecycle and opts.lifecycle == nil and type(lifecycle.available) == "function" then
        local ok, live = pcall(lifecycle.available)
        if not ok or not live then useLifecycle = false end
    end

    local function install()
        if installed then return end
        installed = true
        if useLifecycle then
            local ok, off = pcall(lifecycle.on, "ending", function(id, info) report(id, info) end)
            if ok and type(off) == "function" then
                subscription = off
                if type(m.cleanups) == "table" then
                    m.cleanups[#m.cleanups + 1] = function() pcall(off) end
                end
                return
            end
            logWarn("cannot subscribe to api.lifecycle 'ending': %s", tostring(off))
        end
        if type(Mod.onObject) ~= "function" then
            logWarn("ending observer unavailable: Mod.onObject is missing")
            return
        end
        for _, path in ipairs({ PATHS.abilityBase, PATHS.widgetBase }) do
            local handle, err = Mod.onObject(path, onObject)
            if not handle and not warnedPath[path] then
                warnedPath[path] = true
                logWarn("cannot observe %s: %s", path, tostring(err))
            end
        end
    end

    local function copyCustom(d)
        return { id = d.id, title = d.title, heading = d.heading, video = d.video,
            voice = d.voice, reset = d.reset, save = d.save, when = d.when,
            description = d.description, gallery = d.gallery ~= false, custom = true }
    end

    local UNLOCK_KEY = "pndm.endings.unlocked"
    local unlockedMem = nil

    local function loadUnlocked()
        if unlockedMem ~= nil then return unlockedMem end
        if Mod and type(Mod.data) == "table" and type(Mod.data.get) == "function" then
            local saved = Mod.data.get(UNLOCK_KEY)
            if type(saved) == "table" then
                unlockedMem = saved
                return unlockedMem
            end
        end
        unlockedMem = {}
        return unlockedMem
    end

    local function saveUnlocked(tbl)
        unlockedMem = tbl
        if Mod and type(Mod.data) == "table" and type(Mod.data.set) == "function" then
            pcall(Mod.data.set, UNLOCK_KEY, tbl)
        end
    end

    local function isVanillaUnlocked(id)
        local num = tonumber(tostring(id):match("^END_(%d%d%d)$"))
        if not num then return false end
        local findFirst = rawget(_G, "FindFirstOf")
        if type(findFirst) ~= "function" then return false end
        local ok, sub = pcall(findFirst, "BCS_PlayerProgressSubsystem")
        if not ok or not valid(sub) then return false end
        local ok2, achieved = pcall(function() return sub:IsEndingAchieved(num) end)
        return ok2 and achieved == true
    end

    function e.list()
        local out = M.list()
        for _, id in ipairs(customOrder) do out[#out + 1] = copyCustom(custom[id]) end
        return out
    end
    function e.get(id)
        local vanilla = M.get(id)
        if vanilla then return vanilla end
        if type(id) ~= "string" then return nil end
        local d = custom[id]
        return d and copyCustom(d) or nil
    end

    function e.isUnlocked(id)
        if type(id) ~= "string" then return false end
        if custom[id] then
            local tbl = loadUnlocked()
            return tbl[id] ~= nil
        end
        if M.get(id) then
            return isVanillaUnlocked(id)
        end
        return false
    end

    function e.unlock(id)
        if m.enabled == false then return false, "mod is disabled" end
        if type(id) ~= "string" or not custom[id] then return false, "unknown custom ending" end
        local tbl = loadUnlocked()
        local ts = os.time()
        tbl[id] = { unlocked = true, unlockedAt = ts }
        saveUnlocked(tbl)
        return true, ts
    end

    function e.clearUnlocked(id)
        if m.enabled == false then return false, "mod is disabled" end
        local tbl = loadUnlocked()
        if id == nil then
            saveUnlocked({})
            return true
        end
        if type(id) ~= "string" then return false, "id must be a string" end
        tbl[id] = nil
        saveUnlocked(tbl)
        return true
    end

    function e.gallery()
        local out = {}
        local tbl = loadUnlocked()
        for _, v in ipairs(VANILLA) do
            out[#out + 1] = {
                id = v.id,
                title = v.title,
                heading = v.heading,
                textKey = v.id,
                custom = false,
                unlocked = isVanillaUnlocked(v.id),
            }
        end
        for _, cid in ipairs(customOrder) do
            local d = custom[cid]
            if d and d.gallery ~= false then
                local rec = tbl[cid]
                out[#out + 1] = {
                    id = d.id,
                    title = d.title,
                    heading = d.heading,
                    textKey = d.id,
                    description = d.description,
                    video = d.video,
                    voice = d.voice,
                    custom = true,
                    unlocked = rec ~= nil,
                    unlockedAt = type(rec) == "table" and rec.unlockedAt or nil,
                }
            end
        end
        return out
    end

    -- Subscribes to endings. fn(id, info) receives "END_NNN" (or nil when the state could not be
    -- decoded) and { id, className, object }. Returns an unsubscribe function.
    function e.on(name, fn)
        if name ~= M.EVENT then
            error("Mod.endings.on: unknown event '" .. tostring(name) ..
                "' (known: " .. M.EVENT .. ")", 2)
        end
        if type(fn) ~= "function" then error("Mod.endings.on: handler must be a function", 2) end
        install()
        handlers[#handlers + 1] = fn
        return ownership.subscription(m, "ending event", function()
            for i, f in ipairs(handlers) do
                if f == fn then table.remove(handlers, i) return true end
            end
            return false
        end)
    end

    -- Definitions are safe local data; triggering remains disabled until the engine flow and save
    -- behavior are verified. No definition callback or progression mutation runs here.
    function e.add(def)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(def) ~= "table" then return nil, "add: a definition table is required" end
        local id = type(def.id) == "string" and def.id or nil
        if not id or not id:match("^[%w_%-]+$") or #id > 64 then
            return nil, "add: id must contain only letters, digits, underscore or hyphen"
        end
        if custom[id] or M.get(id) then return nil, "add: ending '" .. id .. "' is already registered" end
        if type(def.title) ~= "string" or not def.title:match("%S") then
            return nil, "add: title must be a non-empty string"
        end
        local heading = def.heading or "BAD"
        local allowed = false
        for _, value in ipairs(M.HEADINGS) do if heading == value then allowed = true end end
        if not allowed then return nil, "add: unsupported heading" end
        for _, key in ipairs({ "video", "voice" }) do
            if def[key] ~= nil and (type(def[key]) ~= "string" or not def[key]:match("%S")) then
                return nil, "add: " .. key .. " must be a non-empty string"
            end
        end
        if def.reset ~= nil and type(def.reset) ~= "boolean" then return nil, "add: reset must be boolean" end
        if def.save ~= nil and def.save ~= "sandbox" then return nil, 'add: save must be "sandbox" when specified' end
        if def.when ~= nil and type(def.when) ~= "function" then return nil, "add: when must be a function" end
        if def.description ~= nil and type(def.description) ~= "string" then return nil, "add: description must be a string" end
        if def.gallery ~= nil and type(def.gallery) ~= "boolean" then return nil, "add: gallery must be boolean" end
        local d = { id = id, title = def.title, heading = heading, video = def.video,
            voice = def.voice, reset = def.reset == true, save = def.save or "sandbox", when = def.when,
            description = def.description, gallery = def.gallery ~= false }
        custom[id] = d
        customOrder[#customOrder + 1] = id
        ownership.defer(m, "endings registration " .. id, function()
            custom[id] = nil
            for i = #customOrder, 1, -1 do
                if customOrder[i] == id then table.remove(customOrder, i); break end
            end
        end)
        return true
    end

    function e.trigger(id, triggerOpts)
        if m.enabled == false then return nil, "mod is disabled" end
        if type(id) ~= "string" or not custom[id] then return nil, "unknown custom ending" end
        if triggerOpts ~= nil and type(triggerOpts) ~= "table" then
            return nil, "trigger: options must be a table"
        end
        triggerOpts = triggerOpts or {}
        local d = custom[id]
        if d.when and triggerOpts.skipWhen ~= true then
            local ok, allowed = pcall(d.when, triggerOpts.ctx or triggerOpts)
            if not ok then return nil, "ending condition failed: " .. tostring(allowed) end
            if not allowed then return nil, "ending condition not met" end
        end

        if d.video and Mod and type(Mod.media) == "table" and type(Mod.media.play) == "function" then
            pcall(Mod.media.play, d.video)
        end
        if d.voice and Mod and type(Mod.audio) == "table" and type(Mod.audio.play) == "function" then
            pcall(Mod.audio.play, d.voice)
        end

        e.unlock(id)

        local didReset = false
        if d.reset == true or triggerOpts.reset == true then
            didReset = true
            if Mod and type(Mod.run) == "table" and type(Mod.run.reset) == "function" then
                pcall(Mod.run.reset)
            end
            if Mod and type(Mod.route) == "table" and type(Mod.route.clearRun) == "function" then
                pcall(Mod.route.clearRun)
            end
        end

        local eventInfo = {
            id = id,
            className = "PndmCustomEnding",
            object = nil,
            custom = true,
            isolated = true,
            reset = didReset,
            title = d.title,
            heading = d.heading,
        }
        emit(id, eventInfo)
        return true, { id = id, unlocked = true, reset = didReset, isolated = true }
    end

    return e
end

return M
