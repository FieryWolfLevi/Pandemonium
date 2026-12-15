-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.input: Mod.input, controller and Steam Deck awareness.
--
-- Reads the game's own CommonInput subsystem (the same one the UI uses to switch between keyboard and gamepad
-- prompts), so the answer matches what the player sees. Key binds stay keyboard-based: on Steam Deck the default Steam
-- Input layout turns controller buttons into keyboard keys, and `bindAction` lets a mod offer a second key for that.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}

M.TYPES = { "keyboard", "gamepad", "touch" }
M.POLL_MS = 500

-- ECommonInputType: MouseAndKeyboard = 0, Gamepad = 1, Touch = 2
local BY_INDEX = { [0] = "keyboard", [1] = "gamepad", [2] = "touch" }

-- Normalizes whatever GetCurrentInputType returned (number or enum name) to "keyboard"|"gamepad"|"touch"|nil.
function M.normalizeType(v)
    if type(v) == "number" then return BY_INDEX[math.floor(v)] end
    if type(v) == "string" then
        local s = v:lower()
        if s:find("gamepad", 1, true) then return "gamepad" end
        if s:find("touch", 1, true) then return "touch" end
        if s:find("mouse", 1, true) or s:find("keyboard", 1, true) then return "keyboard" end
    end
    return nil
end

local function valid(o)
    if o == nil then return false end
    local ok, alive = pcall(function() return o:IsValid() end)
    return ok and alive == true
end

-- True when the process looks like it runs on a Steam Deck (SteamOS / gaming mode environment).
-- env(name) -> string|nil is injectable for tests.
function M.detectSteamDeck(env, gamepadName)
    env = env or os.getenv
    local evidence = {}
    if env("SteamDeck") == "1" then evidence[#evidence + 1] = "SteamDeck=1" end
    if env("SteamGameId") and env("SteamOS") == "1" then evidence[#evidence + 1] = "SteamOS=1" end
    local gp = type(gamepadName) == "string" and gamepadName:lower() or ""
    if gp:find("steam deck", 1, true) or gp:find("neptune", 1, true) or gp:find("jupiter", 1, true) then
        evidence[#evidence + 1] = "gamepad=" .. gamepadName
    end
    return #evidence > 0, evidence
end

-- opts: find(className) -> UObject|nil, env(name), schedule(ms, fn) for the change poller.
function M.forMod(m, api, Mod, opts)
    opts = opts or {}
    local I = {}
    local subsystem
    local actions, actionOrder = {}, {}
    local listeners = {}
    local lastType
    local polling = false

    local function find()
        if opts.find then return opts.find("CommonInputSubsystem") end
        local f = rawget(_G, "FindAllOf")
        if type(f) ~= "function" then return nil end
        local ok, list = pcall(f, "CommonInputSubsystem")
        if not ok or type(list) ~= "table" then return nil end
        for _, o in ipairs(list) do
            local okN, name = pcall(function() return o:GetName() end)
            if valid(o) and not (okN and type(name) == "string" and name:match("^Default__")) then return o end
        end
        return nil
    end

    local function sub()
        if subsystem ~= nil and valid(subsystem) then return subsystem end
        subsystem = find()
        return subsystem
    end

    -- "keyboard" | "gamepad" | "touch", or nil + reason when the game has no input subsystem yet (title not loaded).
    function I.type()
        local s = sub()
        if not s then return nil, "input subsystem is not available yet" end
        local ok, v = pcall(function() return s:GetCurrentInputType() end)
        if not ok then return nil, tostring(v) end
        local t = M.normalizeType(v)
        if not t then return nil, "unknown input type " .. tostring(v) end
        return t
    end

    function I.isGamepad() return I.type() == "gamepad" end

    -- Name of the connected gamepad family as reported by the game (e.g. "XInput", "PS5"), or nil.
    function I.gamepadName()
        local s = sub()
        if not s then return nil end
        local ok, v = pcall(function() return s:GetCurrentGamepadName() end)
        if not ok or v == nil then return nil end
        if type(v) ~= "string" then
            local okS, str = pcall(function() return v:ToString() end)
            if okS and type(str) == "string" then v = str else v = tostring(v) end
        end
        if v == "" or v == "None" then return nil end
        return v
    end

    -- true + evidence list when the game runs on a Steam Deck.
    function I.isSteamDeck()
        return M.detectSteamDeck(opts.env, I.gamepadName())
    end

    -- { type, gamepad, steamDeck, evidence } in one call.
    function I.info()
        local t, err = I.type()
        local gp = I.gamepadName()
        local deck, evidence = M.detectSteamDeck(opts.env, gp)
        return { type = t, error = err, gamepad = gp, steamDeck = deck, evidence = evidence }
    end

    local function schedule(ms, fn)
        if opts.schedule then return opts.schedule(ms, fn) end
        if type(Mod.timer) == "table" and type(Mod.timer.after) == "function" then return Mod.timer.after(ms, fn) end
        return nil
    end

    local function poll()
        if #listeners == 0 then polling = false; return end
        local t = I.type()
        if t and t ~= lastType then
            local old = lastType
            lastType = t
            for _, fn in ipairs({ table.unpack(listeners) }) do
                local ok, err = pcall(fn, t, old)
                if not ok then log.modError(m.id, "[input] change handler failed: %s", tostring(err)) end
            end
        end
        schedule(M.POLL_MS, poll)
    end

    -- onChange(fn(newType, oldType)) -> unsubscribe. Polls every 500 ms only while a handler is registered.
    function I.onChange(fn)
        if type(fn) ~= "function" then error("Mod.input.onChange: callback must be a function", 2) end
        listeners[#listeners + 1] = fn
        if not polling then
            polling = true
            lastType = I.type()
            schedule(M.POLL_MS, poll)
        end
        local function off()
            for i, f in ipairs(listeners) do if f == fn then table.remove(listeners, i); return end end
        end
        ownership.defer(m, "input change handler", function() off() end)
        return off
    end

    -- bindAction(name, spec, fn) -> handle { unbind = fn, keys = {...} } | nil, err
    -- spec = { key = "F6", alt? = "F7", ctrl?, shift?, alt?, label? = {keyboard = "F6", gamepad = "Y"} }
    -- `altKey` is the second key; with Steam Input it is the key a controller button is mapped to. Both keys run fn.
    function I.bindAction(name, spec, fn)
        if type(name) ~= "string" or name == "" then error("Mod.input.bindAction: name must be a non-empty string", 2) end
        if type(spec) ~= "table" then error("Mod.input.bindAction: spec must be a table", 2) end
        if type(fn) ~= "function" then error("Mod.input.bindAction: callback must be a function", 2) end
        if actions[name] then return nil, "action '" .. name .. "' is already bound" end
        if type(Mod.keys) ~= "table" or type(Mod.keys.bind) ~= "function" then return nil, "Mod.keys is unavailable" end
        local mods = { ctrl = spec.ctrl, shift = spec.shift, alt = spec.alt }
        local handles, keys = {}, {}
        for _, key in ipairs({ spec.key, spec.altKey }) do
            if type(key) == "string" then
                local h, err = Mod.keys.bind(key, fn, mods)
                if not h then
                    for _, x in ipairs(handles) do pcall(x.unbind) end
                    return nil, tostring(err)
                end
                handles[#handles + 1] = h
                keys[#keys + 1] = key
            end
        end
        if #handles == 0 then return nil, "spec.key is required" end
        local entry = { name = name, keys = keys, label = type(spec.label) == "table" and spec.label or nil }
        actions[name] = entry
        actionOrder[#actionOrder + 1] = name
        local function unbind()
            if actions[name] ~= entry then return false end
            actions[name] = nil
            for i = #actionOrder, 1, -1 do if actionOrder[i] == name then table.remove(actionOrder, i) end end
            for _, h in ipairs(handles) do pcall(h.unbind) end
            return true
        end
        ownership.defer(m, "input action " .. name, function() unbind() end)
        return { unbind = unbind, keys = keys }
    end

    -- The prompt to show for an action right now: label[currentInputType] or the first key.
    function I.hint(name)
        local a = actions[name]
        if not a then return nil, "unknown action '" .. tostring(name) .. "'" end
        local t = I.type() or "keyboard"
        if a.label and type(a.label[t]) == "string" then return a.label[t] end
        return a.keys[1]
    end

    function I.actions()
        local out = {}
        for _, name in ipairs(actionOrder) do
            local a = actions[name]
            out[#out + 1] = { name = name, keys = { table.unpack(a.keys) } }
        end
        return out
    end

    return I
end

return M
