-- core.settings: validation of setting definitions and values.
local settings = {}

settings.TYPES = { bool = true, number = true, choice = true, key = true, string = true }
settings.MAX_STRING = 256

local function keyKnown(name)
    if type(name) ~= "string" or not name:match("^[%w_]+$") then return false end
    local K = rawget(_G, "Key")
    if type(K) == "table" then
        local ok, v = pcall(function() return K[name] end)
        return ok and v ~= nil
    end
    return true -- no Key table available (outside the game runtime): accept identifier-shaped names
end
settings.keyKnown = keyKnown

local function decimalsOf(step)
    local s = string.format("%.10g", step)
    local frac = s:match("%.(%d+)")
    return frac and #frac or 0
end

-- Validates/coerces `value` for setting definition `def`.
-- Returns true, coercedValue  or  false, errorMessage.
function settings.coerce(def, value)
    local t = def.type
    if t == "bool" then
        if type(value) ~= "boolean" then return false, "expected true or false" end
        return true, value
    elseif t == "number" then
        if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
            return false, "expected a number"
        end
        local v = value
        if def.max and v > def.max then v = def.max end
        if def.min and v < def.min then v = def.min end
        if def.step and def.step > 0 then
            local base = def.min or 0
            local n = math.floor((v - base) / def.step + 0.5)
            v = base + n * def.step
            if def.max and v > def.max + 1e-12 then v = v - def.step end
            if def.min and v < def.min then v = def.min end
            v = tonumber(string.format("%." .. decimalsOf(def.step) .. "f", v))
            if def.max and v > def.max then v = def.max end
        end
        return true, v
    elseif t == "choice" then
        if type(value) ~= "string" then return false, "expected one of: " .. table.concat(def.choices, ", ") end
        for _, c in ipairs(def.choices) do
            if c == value then return true, value end
        end
        return false, "'" .. value .. "' is not one of: " .. table.concat(def.choices, ", ")
    elseif t == "key" then
        if type(value) ~= "string" or not keyKnown(value) then
            return false, "unknown key name " .. tostring(value)
        end
        return true, value
    elseif t == "string" then
        if type(value) ~= "string" then return false, "expected text" end
        if #value > (def.maxLength or settings.MAX_STRING) then
            return false, "text is too long (max " .. (def.maxLength or settings.MAX_STRING) .. ")"
        end
        return true, value
    end
    return false, "unknown setting type " .. tostring(t)
end

local function isNum(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- Validates one entry of the manifest "settings" array. Returns normalized def or nil, err.
function settings.validateDef(raw)
    if type(raw) ~= "table" then return nil, "setting must be an object" end
    local key = raw.key
    if type(key) ~= "string" or not key:match("^[%w_]+$") then
        return nil, "setting 'key' must be a string of letters, digits or underscores"
    end
    local where = "setting '" .. key .. "': "
    local t = raw.type
    if not settings.TYPES[t] then
        return nil, where .. "'type' must be one of bool, number, choice, key, string"
    end
    if raw.label ~= nil and type(raw.label) ~= "string" then return nil, where .. "'label' must be text" end
    if raw.description ~= nil and type(raw.description) ~= "string" then
        return nil, where .. "'description' must be text"
    end
    local def = { key = key, type = t, label = raw.label or key, description = raw.description }
    if t == "number" then
        for _, f in ipairs({ "min", "max", "step" }) do
            if raw[f] ~= nil and not isNum(raw[f]) then return nil, where .. "'" .. f .. "' must be a number" end
            def[f] = raw[f]
        end
        if def.step and def.step <= 0 then return nil, where .. "'step' must be greater than 0" end
        if def.min and def.max and def.min > def.max then return nil, where .. "'min' is greater than 'max'" end
    elseif t == "choice" then
        if type(raw.choices) ~= "table" or #raw.choices == 0 then
            return nil, where .. "'choices' must be a non-empty array of strings"
        end
        def.choices = {}
        local seen = {}
        for i, c in ipairs(raw.choices) do
            if type(c) ~= "string" then return nil, where .. "'choices' must contain only strings" end
            if seen[c] then return nil, where .. "duplicate choice '" .. c .. "'" end
            seen[c] = true
            def.choices[i] = c
        end
    elseif t == "string" then
        if raw.maxLength ~= nil then
            if type(raw.maxLength) ~= "number" or raw.maxLength < 1 then
                return nil, where .. "'maxLength' must be a positive number"
            end
            def.maxLength = math.floor(raw.maxLength)
        end
    end

    local default = raw.default
    if default == nil then
        if t == "bool" then default = false
        elseif t == "number" then default = def.min or 0
        elseif t == "choice" then default = def.choices[1]
        elseif t == "string" then default = ""
        else return nil, where .. "'default' is required for key settings" end
    end
    local ok, v = settings.coerce(def, default)
    if not ok then return nil, where .. "invalid 'default': " .. v end
    def.default = v
    return def
end

-- Builds the values table (defaults overlaid with `stored` where valid).
-- Returns values, list of problem strings.
function settings.resolve(defs, stored)
    local values, problems = {}, {}
    stored = type(stored) == "table" and stored or {}
    for _, def in ipairs(defs) do
        local v = def.default
        if stored[def.key] ~= nil then
            local ok, res = settings.coerce(def, stored[def.key])
            if ok then v = res
            else problems[#problems + 1] = "config value '" .. def.key .. "' ignored: " .. res end
        end
        values[def.key] = v
    end
    return values, problems
end

return settings
