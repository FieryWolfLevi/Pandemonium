local ownership = require("core.ownership")
-- Mod.anim: narrow wrappers for Unreal's UAnimInstance montage functions.
-- Paths resolve already-loaded objects only; this module does not load assets.
local M = {}
local MAX_TRACKED = 128

local function valid(o)
    if o == nil then return false end
    local ok, value = pcall(function() return o:IsValid() end)
    return ok and value == true
end

local function isA(o, className)
    local ok, value = pcall(function() return o:IsA(className) end)
    return ok and value == true
end

local function resolveMontage(value)
    if type(value) == "string" then
        if value == "" or value:sub(1, 1) ~= "/" then
            return nil, "montage path must be a full cooked object path"
        end
        local find = rawget(_G, "StaticFindObject")
        if type(find) ~= "function" then return nil, "StaticFindObject is unavailable" end
        local ok, object = pcall(find, value)
        if not ok or not valid(object) then
            return nil, "montage path is not a loaded object: " .. value
        end
        value = object
    end
    if not valid(value) then return nil, "montage must be a valid AnimMontage UObject or path" end
    if not isA(value, "AnimMontage") then return nil, "montage object is not an AnimMontage" end
    return value
end

local function address(o)
    local ok, value = pcall(function() return o:GetAddress() end)
    return ok and value or nil
end

local function isActive(record)
    if not valid(record.instance) or not valid(record.montage) then return false end
    local ok, value = pcall(function() return record.instance:Montage_IsActive(record.montage) end)
    return ok and value == true
end

local function stop(record, blendOut)
    if record.stopped then return false end
    if not valid(record.instance) or not valid(record.montage) then
        record.stopped = true
        return true
    end
    local ok, err = ownership.run(function() return record.instance:Montage_Stop(blendOut, record.montage) end)
    if ok then record.stopped = true end
    return ok, err
end

function M.forMod(m, _api, _Mod)
    local active = {}
    local api = { apiVersion = require("core.version") }
    local function enabled() return m.enabled ~= false end
    local function prune()
        for i = #active, 1, -1 do
            local record = active[i]
            if record.stopped or not valid(record.instance) or not valid(record.montage) or not isActive(record) then
                record.stopped = true
                table.remove(active, i)
            end
        end
    end

    local function validBlend(value, default)
        if value == nil then value = default end
        if type(value) ~= "number" or value < 0 or value ~= value or value == math.huge then
            return nil, "blendOut must be a finite non-negative number"
        end
        return value
    end

    -- Starts one montage on an explicitly supplied live AnimInstance. All five reflected
    -- Montage_Play parameters are supplied to avoid relying on C++ default arguments.
    function api.play(instance, montageValue, opts)
        if not enabled() then return nil, "mod is disabled" end
        opts = opts or {}
        if type(opts) ~= "table" then return nil, "options must be a table" end
        if not valid(instance) then return nil, "instance must be a valid AnimInstance UObject" end
        if not isA(instance, "AnimInstance") then return nil, "instance object is not an AnimInstance" end
        local montage, err = resolveMontage(montageValue)
        if not montage then return nil, err end
        local blendOut, blendErr = validBlend(opts.blendOut, 0.2)
        if blendOut == nil then return nil, blendErr end
        local rate = opts.rate
        if rate == nil then rate = 1 end
        if type(rate) ~= "number" or rate <= 0 or rate ~= rate or rate == math.huge then
            return nil, "rate must be a finite positive number"
        end
        prune()
        local instanceAddress, montageAddress = address(instance), address(montage)
        if not instanceAddress or not montageAddress then
            return nil, "could not identify stable instance and montage addresses"
        end
        for _, record in ipairs(active) do
            if record.instanceAddress == instanceAddress and record.montageAddress == montageAddress then
                record.stopped = true
                break
            end
        end
        prune()
        if #active >= MAX_TRACKED then
            return nil, "animation tracking limit reached (128 active instance/montage pairs)"
        end
        -- UAnimInstance::Montage_Play(UAnimMontage*, float, enum, float, bool).
        -- 0 is EMontagePlayReturnType::MontageLength; all five params are explicit.
        local ok, duration = pcall(function()
            return instance:Montage_Play(montage, rate, 0, 0, false)
        end)
        if not ok or type(duration) ~= "number" or duration <= 0 then
            return nil, ok and "Montage_Play did not start the montage" or tostring(duration)
        end

        local record = {
            instance = instance, montage = montage, blendOut = blendOut,
            instanceAddress = instanceAddress, montageAddress = montageAddress,
        }
        active[#active + 1] = record
        ownership.defer(m, "animation montage", function()
            if not record.stopped then return stop(record, record.blendOut) end
        end)
        local handle = { duration = duration }
        function handle:stop(blendOut)
            if not enabled() then return false, "mod is disabled" end
            local safeBlend, safeErr = validBlend(blendOut, record.blendOut)
            if safeBlend == nil then return false, safeErr end
            local ok, err = stop(record, safeBlend)
            prune()
            return ok, err
        end
        return handle
    end

    function api.stop(instance, montageValue, blendOut)
        if not enabled() then return false, "mod is disabled" end
        if not valid(instance) or not isA(instance, "AnimInstance") then
            return false, "instance must be a valid AnimInstance UObject"
        end
        local montage, err = resolveMontage(montageValue)
        if not montage then return false, err end
        local safeBlend, blendErr = validBlend(blendOut, 0.2)
        if safeBlend == nil then return false, blendErr end
        local instanceAddress, montageAddress = address(instance), address(montage)
        if not instanceAddress or not montageAddress then return false, "could not identify stable instance and montage addresses" end
        for _, record in ipairs(active) do
            if record.instanceAddress == instanceAddress and record.montageAddress == montageAddress then
                local ok, err = stop(record, safeBlend)
                prune()
                return ok, err
            end
        end
        return false, "this mod has not started that instance/montage pair"
    end

    function api.stopAll()
        if not enabled() then return 0, "mod is disabled" end
        local count, errors = 0, {}
        for i = #active, 1, -1 do
            local record = active[i]
            if not record.stopped then
                local ok, err = stop(record, record.blendOut)
                if ok then count = count + 1 else errors[#errors + 1] = err end
            end
        end
        prune()
        return count, #errors > 0 and table.concat(errors, "; ") or nil
    end
    return api
end

return M
