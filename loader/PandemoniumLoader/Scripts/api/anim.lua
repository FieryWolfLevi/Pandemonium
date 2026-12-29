local ownership = require("core.ownership")
local battleSpeed = require("api.battle_speed")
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

local function untrackMontage(record)
    if record and record.untrackMontage then
        local untrack = record.untrackMontage
        record.untrackMontage = nil
        local ok, result, detail = pcall(untrack)
        if not ok then return false, tostring(result) end
        if result == false and detail ~= nil then return false, tostring(detail) end
        return true
    end
    return true
end

local function stop(record, blendOut)
    if record.stopped then return false end
    if not valid(record.instance) or not valid(record.montage) then
        record.stopped = true
        untrackMontage(record)
        return true
    end
    local ok, err = ownership.run(function() return record.instance:Montage_Stop(blendOut, record.montage) end)
    if ok then
        record.stopped = true
        local untrackOk, untrackErr = untrackMontage(record)
        if not untrackOk then return false, untrackErr end
    end
    return ok, err
end

function M.forMod(m, _api, _Mod)
    local active = {}
    local api = { apiVersion = require("core.version") }
    local speedFacade = battleSpeed.forMod(m, _api, _Mod)
    local enabled = ownership.aliveFn(m)
    local function prune()
        for i = #active, 1, -1 do
            local record = active[i]
            if record.stopped or not valid(record.instance) or not valid(record.montage) or not isActive(record) then
                record.stopped = true
                untrackMontage(record)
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
                untrackMontage(record)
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
        record.untrackMontage = battleSpeed.shared().trackMontage(instance, montage, rate)
        active[#active + 1] = record
        ownership.defer(m, "animation montage", function()
            if not record.stopped then
                local ok, err = stop(record, record.blendOut)
                if not ok then return false, err end
            end
            local ok, err = untrackMontage(record)
            if not ok then return false, err end
            return true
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

    local activeChains = {}

    local function cancelTimer(handle)
        if type(handle) == "function" then
            pcall(handle)
        elseif type(handle) == "table" and type(handle.cancel) == "function" then
            pcall(handle.cancel)
        end
    end

    local function scheduleAfter(seconds, fn)
        local timer = _Mod and _Mod.timer
        if type(timer) == "table" and type(timer.after) == "function" then
            local ok, handle = pcall(timer.after, math.max(0, seconds), fn)
            if ok then return handle end
        end
        return nil
    end

    function api.chain(instance, steps, opts)
        if not enabled() then return nil, "mod is disabled" end
        if not valid(instance) then return nil, "instance must be a valid AnimInstance UObject" end
        if not isA(instance, "AnimInstance") then return nil, "instance object is not an AnimInstance" end
        if type(steps) ~= "table" or #steps == 0 then
            return nil, "chain: steps must be a non-empty array"
        end
        opts = opts or {}
        if type(opts) ~= "table" then return nil, "chain: options must be a table" end
        local defaultBlend, blendErr = validBlend(opts.blendOut, 0.2)
        if defaultBlend == nil then return nil, blendErr end
        local defaultRate = opts.rate == nil and 1 or opts.rate
        if type(defaultRate) ~= "number" or defaultRate <= 0 or defaultRate ~= defaultRate or defaultRate == math.huge then
            return nil, "rate must be a finite positive number"
        end

        local normalized = {}
        for i = 1, #steps do
            local raw = steps[i]
            local step = (type(raw) == "table" and raw.montage ~= nil) and raw or { montage = raw }
            local montage, merr = resolveMontage(step.montage)
            if not montage then return nil, "chain step #" .. i .. ": " .. tostring(merr) end
            local rate = step.rate == nil and defaultRate or step.rate
            if type(rate) ~= "number" or rate <= 0 or rate ~= rate or rate == math.huge then
                return nil, "chain step #" .. i .. ": rate must be a finite positive number"
            end
            local bOut, bErr = validBlend(step.blendOut, defaultBlend)
            if bOut == nil then return nil, "chain step #" .. i .. ": " .. tostring(bErr) end
            local delay = step.delay == nil and 0 or step.delay
            if type(delay) ~= "number" or delay < 0 or delay ~= delay or delay == math.huge then
                return nil, "chain step #" .. i .. ": delay must be a finite non-negative number"
            end
            normalized[i] = {
                montage = montage,
                rate = rate,
                blendOut = bOut,
                delay = delay,
                onStart = type(step.onStart) == "function" and step.onStart or nil,
                onComplete = type(step.onComplete) == "function" and step.onComplete or nil,
            }
        end

        local state = {
            index = 0,
            finished = false,
            interrupted = false,
            currentHandle = nil,
            currentMontage = nil,
            timerHandle = nil,
        }
        activeChains[#activeChains + 1] = state

        local function removeChain()
            for i = #activeChains, 1, -1 do
                if activeChains[i] == state then table.remove(activeChains, i); break end
            end
        end

        local function finish(reason)
            if state.finished then return end
            state.finished = true
            cancelTimer(state.timerHandle)
            state.timerHandle = nil
            state.currentHandle = nil
            state.currentMontage = nil
            removeChain()
            if reason == "completed" then
                if type(opts.onComplete) == "function" then pcall(opts.onComplete) end
            else
                state.interrupted = true
                if type(opts.onInterrupt) == "function" then pcall(opts.onInterrupt, reason) end
            end
        end

        local playStep
        playStep = function(idx)
            if state.finished or not enabled() then
                finish("stopped")
                return
            end
            local step = normalized[idx]
            if not step then
                finish("completed")
                return
            end
            state.index = idx
            local h, perr = api.play(instance, step.montage, { rate = step.rate, blendOut = step.blendOut })
            if not h then
                finish("error: " .. tostring(perr))
                return
            end
            state.currentHandle = h
            state.currentMontage = step.montage
            if step.onStart then pcall(step.onStart, idx, h) end

            local waitSec = (h.duration / step.rate) + step.delay
            local th = scheduleAfter(waitSec, function()
                if state.finished then return end
                state.timerHandle = nil
                if step.onComplete then pcall(step.onComplete, idx) end
                playStep(idx + 1)
            end)
            state.timerHandle = th
        end

        local function stopChain(reason, blendOut)
            if state.finished then return false end
            local safeBlend, safeErr = validBlend(blendOut, defaultBlend)
            if safeBlend == nil then return false, safeErr end
            cancelTimer(state.timerHandle)
            state.timerHandle = nil
            if state.currentHandle then
                pcall(function() state.currentHandle:stop(safeBlend) end)
            end
            finish(reason or "stopped")
            return true
        end

        state.stopChain = stopChain

        ownership.defer(m, "animation chain", function()
            if not state.finished then stopChain("cleanup", defaultBlend) end
            return true
        end)

        playStep(1)
        if state.finished and state.interrupted then
            return nil, "chain failed to start"
        end

        local handle = {}
        function handle:stop(blendOut)
            return stopChain("stopped", blendOut)
        end
        function handle:interrupt(nextMontage, interruptOpts)
            local ok, err = stopChain("interrupted", interruptOpts and interruptOpts.blendOut or defaultBlend)
            if nextMontage ~= nil then
                return api.play(instance, nextMontage, interruptOpts)
            end
            return ok, err
        end
        function handle:isPlaying()
            return not state.finished
        end
        function handle:currentIndex()
            return state.finished and nil or state.index
        end
        function handle:currentMontage()
            return state.finished and nil or state.currentMontage
        end
        return handle
    end

    function api.onPostMatch(fn)
        if type(fn) ~= "function" then
            error("Mod.anim.onPostMatch expects a function", 2)
        end
        if not enabled() then return function() return false end end
        local unsubs = {}
        local firedForMatch = false
        local function dispatch(info)
            if not enabled() or firedForMatch then return end
            firedForMatch = true
            pcall(fn, info)
            -- Reset guard on next tick if timer is available so subsequent matches can fire
            scheduleAfter(0, function() firedForMatch = false end)
        end
        if _Mod and type(_Mod.game) == "table" and type(_Mod.game.on) == "function" then
            for _, ev in ipairs({ "matchEnd", "battleEnd", "roundEnd" }) do
                local ok, off = pcall(_Mod.game.on, ev, function(info) dispatch(info or { event = ev }) end)
                if ok and type(off) == "function" then
                    unsubs[#unsubs + 1] = off
                    break
                end
            end
        end
        return ownership.subscription(m, "anim postMatch transition", function()
            local removed = false
            for i = #unsubs, 1, -1 do
                pcall(unsubs[i])
                unsubs[i] = nil
                removed = true
            end
            return removed
        end)
    end

    function api.playAfterMatch(instance, montageOrSteps, opts)
        if not enabled() then return nil, "mod is disabled" end
        opts = opts or {}
        if type(opts) ~= "table" then return nil, "playAfterMatch: options must be a table" end
        local once = opts.once ~= false
        local off
        off = api.onPostMatch(function(info)
            if once and off then pcall(off) end
            if type(montageOrSteps) == "table" and #montageOrSteps > 0 then
                api.chain(instance, montageOrSteps, opts)
            else
                api.play(instance, montageOrSteps, opts)
            end
            if type(opts.onTransition) == "function" then pcall(opts.onTransition, info) end
        end)
        return off
    end

    function api.setPlayRate(multiplier, opts)
        return speedFacade.setPlayRate(multiplier, opts)
    end

    function api.stopAll()
        if not enabled() then return 0, "mod is disabled" end
        local count, errors = 0, {}
        for i = #activeChains, 1, -1 do
            local ch = activeChains[i]
            if ch and not ch.finished and ch.stopChain then
                ch.stopChain("stopped", 0.2)
            end
        end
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
