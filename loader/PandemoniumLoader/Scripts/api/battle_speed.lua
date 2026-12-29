-- Internal shared controller for Mod.battle.setSpeed / Mod.anim.setPlayRate.
-- It scales targeted playback component rates (paper flipbooks, timelines, level
-- sequence players, media players, skeletal single-node play rates and tracked
-- AnimInstance montages) instead of global WorldSettings.TimeDilation, then
-- restores the exact per-target baseline on clear or owning-mod teardown.
local ownership = require("core.ownership")

local M = {}
M.MIN_SPEED = 0.25
M.MAX_SPEED = 4.0
M.REFRESH_MS = 100
M.MIN_REFRESH_MS = 10
M.MAX_REFRESH_MS = 5000

local EPS = 1e-4
local RESTORE_ATTEMPTS_PER_PASS = 3
local MAX_RESTORE_ATTEMPTS = 8
local DETACHED_RETRY_MS = 100

local function finite(v)
    return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function normalizeRefreshMs(value)
    if value == nil then return M.REFRESH_MS end
    if not finite(value) then
        return nil, "refreshMs must be a finite number"
    end
    return math.max(M.MIN_REFRESH_MS, math.min(M.MAX_REFRESH_MS, math.floor(value)))
end

local function clampMultiplier(v)
    if not finite(v) or v <= 0 then
        return nil, "setSpeed expects a finite positive number"
    end
    if v < M.MIN_SPEED then return M.MIN_SPEED end
    if v > M.MAX_SPEED then return M.MAX_SPEED end
    return v
end

local function closeEnough(a, b)
    if type(a) ~= "number" or type(b) ~= "number" then return a == b end
    return math.abs(a - b) <= math.max(EPS, math.abs(b) * EPS)
end

local function defaultValid(o)
    if o == nil then return false end
    if type(o) ~= "userdata" and type(o) ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function defaultFindAll(className)
    local f = rawget(_G, "FindAllOf")
    if type(f) ~= "function" then return {} end
    local ok, list = pcall(f, className)
    if ok and type(list) == "table" then return list end
    return {}
end

local function defaultFullName(o)
    if o == nil then return nil end
    local ok, n = pcall(function() return o:GetFullName() end)
    if ok and type(n) == "string" and n ~= "" then return n end
    return nil
end

local function defaultIsCDO(o)
    if o == nil then return false end
    local fn = defaultFullName(o)
    if fn and fn:find("Default__", 1, true) then return true end
    local ok, n = pcall(function() return o:GetName() end)
    return ok and type(n) == "string" and n:match("^Default__") ~= nil
end

local function defaultAddress(o)
    if o == nil then return nil end
    local ok, a = pcall(function() return o:GetAddress() end)
    if ok and a ~= nil then return tostring(a) end
    return tostring(o)
end

local function defaultOwner(o)
    if o == nil then return nil end
    local ok, owner = pcall(function() return o:GetOwner() end)
    if ok and owner ~= nil then return owner end
    return nil
end

local function defaultMethod(o, name)
    if o == nil then return nil end
    local ok, fn = pcall(function() return o[name] end)
    if ok and type(fn) == "function" then return fn end
    return nil
end

local function defaultReadProp(o, name)
    if o == nil then return nil end
    local ok, v = pcall(function() return o[name] end)
    if ok and type(v) == "number" then return v end
    return nil
end

local function defaultWriteProp(o, name, value)
    if o == nil then return false, "no object" end
    local ok, err = pcall(function() o[name] = value end)
    if ok then return true end
    return false, tostring(err)
end

local function defaultNotify()
    local f = rawget(_G, "NotifyOnNewObject")
    if type(f) == "function" then return f end
    return nil
end

local function defaultUnregister()
    local f = rawget(_G, "UnregisterNotify")
    if type(f) == "function" then return f end
    return nil
end

-- Class paths dispatched through the SuperStruct chain by the native runtime
-- (base classes also see subclass instances).
local NOTIFY_CLASSES = {
    { path = "/Script/Paper2D.PaperFlipbookComponent", kind = "flipbook" },
    { path = "/Script/Engine.TimelineComponent", kind = "timeline" },
    { path = "/Script/MovieScene.MovieSceneSequencePlayer", kind = "sequence" },
    { path = "/Script/Engine.SkeletalMeshComponent", kind = "skeletal" },
    { path = "/Script/MediaAssets.MediaPlayer", kind = "media" },
}

local SCAN_CLASSES = {
    { name = "PaperFlipbookComponent", kind = "flipbook" },
    { name = "TimelineComponent", kind = "timeline" },
    { name = "MovieSceneSequencePlayer", kind = "sequence" },
    { name = "SkeletalMeshComponent", kind = "skeletal" },
    { name = "MediaPlayer", kind = "media" },
}

local BATTLE_TOKENS = {
    "bp_drink", "bp_glass", "bp_drinkboard", "bp_board", "bp_bt0000",
    "bp_drinker", "bp_pl0000", "bp_skillcard", "bp_skillitem",
    "bp_flipbookactor", "bp_maingamedirector", "bcs_audio_director",
    "bcs_famanimation", "ls_glassshuffle", "glassshuffle", "playdrink",
    "bp_gameplaycamera",
}

local MEDIA_TOKENS = {
    "mp_maingame", "mp_eventscript", "gameplay/character/fam",
}

local SEQUENCE_TOKENS = {
    "glassshuffle", "playdrink", "shuffle", "maingame", "battle", "cheer", "drink",
}

local function matchesTokens(text, tokens)
    if type(text) ~= "string" or text == "" then return false end
    local lower = text:lower()
    for _, token in ipairs(tokens) do
        if lower:find(token, 1, true) then return true end
    end
    return false
end

function M.new(opts)
    opts = opts or {}
    local valid = opts.isValid or opts.valid or defaultValid
    local findAll = opts.findAll or defaultFindAll
    local fullName = opts.fullName or defaultFullName
    local isCDO = opts.isCDO or defaultIsCDO
    local address = opts.address or defaultAddress
    local ownerOf = opts.ownerOf or defaultOwner
    local methodOf = opts.methodOf or defaultMethod
    local readProp = opts.readProp or defaultReadProp
    local writeProp = opts.writeProp or defaultWriteProp
    local notifyNew = opts.notifyOnNewObject
    if notifyNew == nil then notifyNew = defaultNotify() end
    if opts.useNotify == false then notifyNew = nil end
    local unregisterNotify = opts.unregisterNotify or defaultUnregister()

    local ctrl = {}

    local state = {
        rules = {},
        records = {},
        trackedMontages = {},
        candidates = {},
        notifyIds = {},
        notifyReady = false,
        pending = {},
        nextId = 0,
        lastErrors = {},
        recoveryGeneration = 0,
        recoveryScheduled = false,
    }

    local function isLive(o)
        return o ~= nil and valid(o) and not isCDO(o)
    end

    local function objLabel(o)
        return fullName(o) or tostring(o)
    end

    local function targetAllowed(o, kind, explicit, ruleOpts)
        if explicit[address(o)] then return true end
        local fn = fullName(o)
        if fn and fn:find("/Game/Bacchus/Art/LevelSequence/", 1, true) then
            return false
        end
        if ruleOpts and ruleOpts.includeAll == true then return true end
        if kind == "media" then
            return matchesTokens(fullName(o), MEDIA_TOKENS)
        end
        if kind == "sequence" then
            if matchesTokens(fullName(o), BATTLE_TOKENS) or matchesTokens(fullName(o), SEQUENCE_TOKENS) then
                return true
            end
            local ok, seq = pcall(function() return o.Sequence end)
            if not ok then
                local getter = methodOf(o, "GetSequence")
                if getter then
                    ok, seq = pcall(getter, o)
                end
            end
            if ok and seq ~= nil then
                return matchesTokens(fullName(seq), BATTLE_TOKENS) or matchesTokens(fullName(seq), SEQUENCE_TOKENS)
            end
            return false
        end
        if matchesTokens(fullName(o), BATTLE_TOKENS) then return true end
        local owner = ownerOf(o)
        if owner ~= nil and isLive(owner) then
            if matchesTokens(fullName(owner), BATTLE_TOKENS) then return true end
            local ok, cls = pcall(function() return owner:GetClass():GetFName():ToString() end)
            if ok and matchesTokens(tostring(cls), BATTLE_TOKENS) then return true end
        end
        return false
    end

    local function rateSpec(o, kind, getter, setter)
        local key = "rate:" .. address(o)
        return {
            key = key,
            kind = kind,
            obj = o,
            get = getter,
            set = setter,
            valid = function() return isLive(o) end,
        }
    end

    local function makeMethodSpec(o, kind, getterName, setterName)
        local getter = methodOf(o, getterName)
        local setter = methodOf(o, setterName)
        if not getter or not setter then return nil end
        return rateSpec(o, kind,
            function()
                local ok, v = pcall(getter, o)
                if ok and finite(v) then return v end
                return nil
            end,
            function(v)
                local ok, res = pcall(setter, o, v)
                if not ok then return false, tostring(res) end
                if res == false then return false, "engine rejected play rate" end
                return true
            end)
    end

    local function makePropertySpec(o, kind, prop)
        local getter = readProp(o, prop)
        if type(getter) ~= "number" then return nil end
        return rateSpec(o, kind,
            function()
                local v = readProp(o, prop)
                if finite(v) then return v end
                return nil
            end,
            function(v)
                return writeProp(o, prop, v)
            end)
    end

    local function playRateSpec(o, kind)
        local spec = makeMethodSpec(o, kind, "GetPlayRate", "SetPlayRate")
        if spec then return spec end
        return makePropertySpec(o, kind, "PlayRate")
    end

    local function mediaSpec(o)
        local getter = methodOf(o, "GetRate")
        local setter = methodOf(o, "SetRate")
        if getter and setter then
            return rateSpec(o, "media",
                function()
                    local ok, v = pcall(getter, o)
                    if ok and finite(v) then return v end
                    return nil
                end,
                function(v)
                    local ok, res = pcall(setter, o, v)
                    if not ok then return false, tostring(res) end
                    if res == false then return false, "engine rejected media rate" end
                    return true
                end)
        end
        return makePropertySpec(o, "media", "Rate")
    end

    local function dilationSpec(o)
        local current = readProp(o, "CustomTimeDilation")
        if type(current) ~= "number" then return nil end
        local key = "dilation:" .. address(o)
        return {
            key = key,
            kind = "dilation",
            obj = o,
            get = function()
                local v = readProp(o, "CustomTimeDilation")
                if finite(v) then return v end
                return nil
            end,
            set = function(v)
                return writeProp(o, "CustomTimeDilation", v)
            end,
            valid = function() return isLive(o) end,
        }
    end

    local function explicitSpecs(ruleOpts)
        local out, seen = {}, {}
        local function add(spec)
            if not spec then return end
            if not seen[spec.key] then
                seen[spec.key] = true
                out[#out + 1] = spec
            end
        end
        local list = ruleOpts and ruleOpts._explicitList
        if type(list) == "table" then
            for _, o in ipairs(list) do
                if isLive(o) then
                    local spec = playRateSpec(o, "explicit")
                    if not spec then spec = mediaSpec(o) end
                    if not spec then spec = dilationSpec(o) end
                    add(spec)
                end
            end
        end
        return out, seen
    end

    local function explicitAddressSet(ruleOpts)
        local set = {}
        local list = ruleOpts and ruleOpts._explicitList
        if type(list) == "table" then
            for _, o in ipairs(list) do
                if o ~= nil then set[address(o)] = true end
            end
        end
        return set
    end

    local function montageSpec(entry)
        local instance, montage = entry.instance, entry.montage
        if not isLive(instance) or not isLive(montage) then return nil end
        local getter = methodOf(instance, "Montage_GetPlayRate")
        local setter = methodOf(instance, "Montage_SetPlayRate")
        if not setter and not getter then return nil end
        local key = "montage:" .. address(instance) .. ":" .. address(montage)
        return {
            key = key,
            kind = "montage",
            instance = instance,
            montage = montage,
            fallbackBaseline = entry.baseline,
            get = function()
                if getter then
                    local ok, v = pcall(getter, instance, montage)
                    if ok and finite(v) then return v end
                end
                return entry.baseline
            end,
            set = function(v)
                if not setter then return false, "Montage_SetPlayRate unavailable" end
                local ok, res = pcall(setter, instance, montage, v)
                if not ok then return false, tostring(res) end
                if res == false then return false, "engine rejected montage play rate" end
                return true
            end,
            verify = getter ~= nil,
            valid = function() return isLive(instance) and isLive(montage) end,
        }
    end

    local function rememberCandidate(kind, o)
        if not isLive(o) then return end
        local key = kind .. ":" .. address(o)
        local existing = state.candidates[key]
        if existing == nil or existing.obj ~= o then
            state.candidates[key] = { kind = kind, obj = o }
        end
    end

    local function candidateSpec(kind, o)
        if kind == "flipbook" then return playRateSpec(o, "flipbook") end
        if kind == "timeline" then return playRateSpec(o, "timeline") end
        if kind == "sequence" then return playRateSpec(o, "sequence") end
        if kind == "skeletal" then return playRateSpec(o, "skeletal") end
        if kind == "media" then
            local spec = mediaSpec(o)
            if not spec then return nil end
            local ok, r = pcall(function() return spec.get() end)
            local playing = false
            local isPlaying = methodOf(o, "IsPlaying")
            if isPlaying then
                local pok, pv = pcall(isPlaying, o)
                playing = pok and pv == true
            end
            if ok and type(r) == "number" and (r > 0 or playing) then return spec end
            return nil
        end
        return nil
    end

    local function fullScan()
        state.candidates = {}
        for _, def in ipairs(SCAN_CLASSES) do
            for _, o in ipairs(findAll(def.name) or {}) do
                if isLive(o) then rememberCandidate(def.kind, o) end
            end
        end
    end

    local function releaseNotify()
        if not state.notifyReady then return end
        state.notifyReady = false
        local ids = state.notifyIds
        state.notifyIds = {}
        if type(unregisterNotify) == "function" then
            for i = #ids, 1, -1 do
                pcall(unregisterNotify, ids[i])
            end
        end
    end

    local function ensureNotify()
        if state.notifyReady then return true end
        if type(notifyNew) ~= "function" then return false end
        state.notifyReady = true
        for _, def in ipairs(NOTIFY_CLASSES) do
            local kind = def.kind
            local ok, id = pcall(notifyNew, def.path, function(o)
                if not isLive(o) then return end
                rememberCandidate(kind, o)
                for i = #state.rules, 1, -1 do
                    if state.rules[i].active then
                        if type(ctrl.refresh) == "function" then ctrl.refresh(false) end
                        break
                    end
                end
            end)
            if ok and id ~= nil and id ~= false then
                state.notifyIds[#state.notifyIds + 1] = id
            end
        end
        return #state.notifyIds > 0
    end

    local function discover(ruleOpts, full)
        local specs, seen = {}, {}
        local function add(spec)
            if not spec then return end
            if not seen[spec.key] then
                seen[spec.key] = true
                specs[#specs + 1] = spec
            end
        end

        local explicit = explicitSpecs(ruleOpts)
        for _, spec in ipairs(explicit) do add(spec) end
        local explicitAddrs = explicitAddressSet(ruleOpts)

        if full then fullScan() end
        local stale = {}
        for key, cand in pairs(state.candidates) do
            local o = cand.obj
            if not isLive(o) then
                stale[#stale + 1] = key
            elseif targetAllowed(o, cand.kind, explicitAddrs, ruleOpts) then
                add(candidateSpec(cand.kind, o))
            end
        end
        for _, key in ipairs(stale) do state.candidates[key] = nil end

        for key, entry in pairs(state.trackedMontages) do
            if entry.active then
                local spec = montageSpec(entry)
                if spec then
                    spec.key = key
                    add(spec)
                else
                    state.trackedMontages[key] = nil
                end
            end
        end

        return specs
    end

    local function readSpec(spec)
        local ok, v = pcall(spec.get)
        if not ok then return false, tostring(v) end
        if finite(v) then return true, v end
        return false, "play rate is unavailable"
    end

    local function writeSpec(spec, value)
        local ok, res, detail = pcall(spec.set, value)
        local setErr
        if not ok then
            setErr = tostring(res)
        elseif res == false then
            setErr = tostring(detail or "write rejected")
        end
        if spec.verify == false then
            if setErr then return false, setErr, nil end
            return true, nil, nil
        end
        local rok, readback = readSpec(spec)
        if rok and closeEnough(readback, value) then
            return true, nil, readback
        end
        if setErr then
            return false, setErr, rok and readback or nil
        end
        if not rok then
            return false, "write verification failed: " .. tostring(readback), nil
        end
        return false, string.format("write did not take effect (read %.6f expected %.6f)",
            readback, value), readback
    end

    local function effectiveRule()
        for i = #state.rules, 1, -1 do
            local rule = state.rules[i]
            if rule.active then return rule end
        end
        return nil
    end

    local function makeRecord(spec, baseline, applied)
        return {
            key = spec.key, kind = spec.kind, obj = spec.obj,
            instance = spec.instance, montage = spec.montage,
            get = spec.get, set = spec.set, valid = spec.valid,
            verify = spec.verify,
            baseline = baseline, applied = applied, attempts = 0,
        }
    end

    local function pendingDetail(rec)
        local attempts = rec.attempts or 0
        local suffix = rec.exhausted and " (retry limit reached)" or ""
        return string.format("%s: restore failed after %d attempt(s)%s: %s",
            tostring(rec.key), attempts, suffix, tostring(rec.lastError or "restore failed"))
    end

    local function tryRestoreOnce(rec)
        if not rec.valid() then
            return true
        end
        if rec.verify == false then
            local wok, err = writeSpec(rec, rec.baseline)
            if not wok then return false, err end
            return true
        end
        local rok, current = readSpec(rec)
        if not rok then
            return false, "read failed: " .. tostring(current)
        end
        if closeEnough(current, rec.baseline) then
            return true
        end
        if not closeEnough(current, rec.applied) then
            -- Something else changed the target after our last write; preserve it.
            return true
        end
        local wok, err = writeSpec(rec, rec.baseline)
        if not wok then
            return false, err
        end
        return true
    end

    local function restoreWithBudget(rec)
        if rec.exhausted then
            if not rec.valid() then
                return true
            end
            if rec.verify ~= false then
                local rok, current = readSpec(rec)
                if not rok then
                    return false, rec.lastError or "restore attempts exhausted"
                end
                if closeEnough(current, rec.baseline) or not closeEnough(current, rec.applied) then
                    rec.exhausted = false
                    rec.lastError = nil
                    return true
                end
            end
            return false, rec.lastError or "restore attempts exhausted"
        end
        local attempts = rec.attempts or 0
        local remaining = MAX_RESTORE_ATTEMPTS - attempts
        if remaining <= 0 then
            rec.exhausted = true
            return false, rec.lastError or "restore attempts exhausted"
        end
        local budget = math.min(RESTORE_ATTEMPTS_PER_PASS, remaining)
        local lastErr
        for i = 1, budget do
            rec.attempts = attempts + i
            local ok, err = tryRestoreOnce(rec)
            if ok then
                rec.lastError = nil
                rec.exhausted = false
                return true
            end
            lastErr = err
        end
        rec.lastError = lastErr or "restore failed"
        if (rec.attempts or 0) >= MAX_RESTORE_ATTEMPTS then
            rec.exhausted = true
        end
        return false, rec.lastError
    end

    local function retryPending(resetExhausted)
        local errors = {}
        for key, rec in pairs(state.pending) do
            if resetExhausted and rec.exhausted then
                rec.exhausted = false
                rec.attempts = 0
            end
            local ok, err = restoreWithBudget(rec)
            if ok then
                state.pending[key] = nil
            else
                rec.lastError = err or rec.lastError
                errors[#errors + 1] = pendingDetail(rec)
            end
        end
        table.sort(errors)
        return errors
    end

    local function restoreActiveRecords()
        local errors = {}
        for key, rec in pairs(state.records) do
            state.records[key] = nil
            local ok, err = restoreWithBudget(rec)
            if not ok then
                rec.lastError = err or rec.lastError
                state.pending[key] = rec
                errors[#errors + 1] = pendingDetail(rec)
            end
        end
        table.sort(errors)
        return errors
    end

    local function pendingFailure()
        local errors = {}
        for key, rec in pairs(state.pending) do
            errors[#errors + 1] = pendingDetail(rec)
        end
        table.sort(errors)
        if #errors > 0 then return table.concat(errors, "; ") end
        return nil
    end

    local function pendingHasRetry()
        for _, rec in pairs(state.pending) do
            -- An invalid target can be cleared without a write, so keep one more
            -- pass for it even after the retry budget is exhausted.
            if not rec.exhausted or not rec.valid() then return true end
        end
        return false
    end

    -- Owner teardown cancels Mod.timer handles. Pending restores therefore need a
    -- small engine-owned retry loop that survives the owning mod's drain. The
    -- callback is generation-guarded so a controller reset cancels it logically,
    -- and it stops as soon as the bounded retry budget is exhausted.
    local scheduleDetachedRecovery
    scheduleDetachedRecovery = function()
        if state.recoveryScheduled then return true end
        if not pendingHasRetry() then return false end
        local delay = rawget(_G, "ExecuteWithDelay")
        if type(delay) ~= "function" then return false end
        local generation = state.recoveryGeneration
        state.recoveryScheduled = true
        local ok, scheduled = pcall(delay, DETACHED_RETRY_MS, function()
            local function run()
                if generation ~= state.recoveryGeneration then return end
                state.recoveryScheduled = false
                ctrl.refresh(false)
                if pendingHasRetry() then scheduleDetachedRecovery() end
            end
            local thread = rawget(_G, "ExecuteInGameThread")
            if type(thread) == "function" then
                local okT = pcall(thread, run)
                if not okT then
                    state.recoveryScheduled = false
                    run()
                end
            else
                run()
            end
        end)
        if not ok or scheduled == false then
            state.recoveryScheduled = false
            return false
        end
        return true
    end

    local function moveToPending(rec, err)
        rec.lastError = err or rec.lastError or "restore failed"
        state.records[rec.key] = nil
        state.pending[rec.key] = rec
    end

    function ctrl.refresh(full)
        local rule = effectiveRule()
        local errors = {}
        for _, err in ipairs(retryPending(false)) do
            errors[#errors + 1] = err
        end
        if not rule then
            for _, err in ipairs(restoreActiveRecords()) do
                errors[#errors + 1] = err
            end
            table.sort(errors)
            state.lastErrors = errors
            return 0
        end
        local eff = rule.multiplier
        local ruleOpts = rule.opts or {}
        local forceFull = full == true or not state.notifyReady
        local specs = discover(ruleOpts, forceFull)
        local seen = {}
        local appliedCount = 0

        local function addError(key, msg)
            errors[#errors + 1] = tostring(key) .. ": " .. tostring(msg)
        end

        for _, spec in ipairs(specs) do
            if spec.valid() then
                seen[spec.key] = true
                local pendingRecord = state.pending[spec.key]
                if pendingRecord then
                    -- The previous restore is still unresolved; do not stack a
                    -- new scaled value on top of it. The pending error is already
                    -- included in `errors` above.
                    if pendingRecord.exhausted then
                        addError(spec.key, "restore pending (retry limit reached); target not rescaled")
                    end
                else
                    local ok, current = readSpec(spec)
                    if not ok then
                        addError(spec.key, "read failed: " .. tostring(current))
                    else
                        local rec = state.records[spec.key]
                        if not rec then
                            if not closeEnough(eff, 1) then
                                local baseline = current
                                if spec.fallbackBaseline ~= nil then baseline = spec.fallbackBaseline end
                                local target = baseline * eff
                                local wok, werr, wread = writeSpec(spec, target)
                                if wok then
                                    state.records[spec.key] = makeRecord(spec, baseline, target)
                                    appliedCount = appliedCount + 1
                                else
                                    addError(spec.key, werr)
                                    local actual = wread
                                    if (type(actual) ~= "number" or actual ~= actual) and spec.verify ~= false then
                                        local rok, readback = readSpec(spec)
                                        if rok then actual = readback end
                                    end
                                    if type(actual) == "number" and actual == actual and not closeEnough(actual, baseline) then
                                        local partial = makeRecord(spec, baseline, actual)
                                        local rok, rerr = restoreWithBudget(partial)
                                        if not rok then
                                            state.pending[spec.key] = partial
                                            addError(spec.key, pendingDetail(partial))
                                        end
                                    end
                                end
                            end
                        else
                            rec.obj = spec.obj
                            rec.instance = spec.instance
                            rec.montage = spec.montage
                            rec.get = spec.get
                            rec.set = spec.set
                            rec.valid = spec.valid
                            rec.verify = spec.verify
                            if not closeEnough(current, rec.applied) and not closeEnough(current, rec.baseline) then
                                -- Rebase on an external/game-authored rate change so it
                                -- survives restart and restore.
                                rec.baseline = current
                            end
                            local target = rec.baseline * eff
                            if not closeEnough(current, target) then
                                local wok, werr, wread = writeSpec(spec, target)
                                if wok then
                                    rec.applied = target
                                    appliedCount = appliedCount + 1
                                else
                                    addError(spec.key, werr)
                                    if type(wread) == "number" and wread == wread then
                                        rec.applied = wread
                                    end
                                end
                            else
                                rec.applied = current
                            end
                        end
                    end
                end
            end
        end

        for key, rec in pairs(state.records) do
            if not seen[key] then
                local ok, err = restoreWithBudget(rec)
                if ok then
                    state.records[key] = nil
                else
                    moveToPending(rec, err)
                    errors[#errors + 1] = pendingDetail(rec)
                end
            end
        end

        table.sort(errors)
        state.lastErrors = errors
        return appliedCount
    end

    function ctrl.setSpeed(multiplier, sopt)
        local clamped, err = clampMultiplier(multiplier)
        if not clamped then return nil, err end
        if sopt ~= nil and type(sopt) ~= "table" then
            return nil, "setSpeed options must be a table"
        end
        sopt = sopt or {}
        if sopt.refreshMs ~= nil then
            local _, refreshErr = normalizeRefreshMs(sopt.refreshMs)
            if refreshErr then return nil, refreshErr end
        end
        local list = {}
        local explicit = sopt.targets
        if explicit ~= nil then
            if type(explicit) == "table" and #explicit > 0 then
                for _, item in ipairs(explicit) do list[#list + 1] = item end
            elseif type(explicit) == "table" and next(explicit) == nil then
                -- empty table is an empty list
            else
                list[#list + 1] = explicit
            end
        end
        sopt._explicitList = list

        state.nextId = state.nextId + 1
        local rule = {
            id = state.nextId,
            multiplier = clamped,
            opts = sopt,
            active = true,
        }
        state.rules[#state.rules + 1] = rule
        ensureNotify()
        if state.notifyReady and next(state.candidates) ~= nil then
            ctrl.refresh(false)
        else
            ctrl.refresh(true)
        end

        local token = {}
        function token:set(value)
            if not rule.active then return false, "token cleared" end
            local clampedValue, cerr = clampMultiplier(value)
            if not clampedValue then return false, cerr end
            rule.multiplier = clampedValue
            ctrl.refresh(false)
            return true
        end
        function token:setSpeed(value)
            return token:set(value)
        end
        function token:clear()
            if not rule.active then
                local perr = pendingFailure()
                if perr then return false, perr end
                return false
            end
            rule.active = false
            for i = #state.rules, 1, -1 do
                if state.rules[i] == rule then table.remove(state.rules, i); break end
            end
            ctrl.refresh(false)
            local perr = pendingFailure()
            if perr then return false, perr end
            return true
        end
        function token:active()
            return rule.active == true
        end
        function token:value()
            return rule.active and rule.multiplier or nil
        end
        return token
    end

    function ctrl.trackMontage(instance, montage, baseRate)
        if not isLive(instance) or not isLive(montage) then return nil end
        local hasGet = methodOf(instance, "Montage_GetPlayRate") ~= nil
        local hasSet = methodOf(instance, "Montage_SetPlayRate") ~= nil
        if not hasGet and not hasSet then return nil end
        if not finite(baseRate) or baseRate <= 0 then baseRate = 1 end
        local key = "montage:" .. address(instance) .. ":" .. address(montage)
        local entry = {
            key = key,
            instance = instance,
            montage = montage,
            baseline = baseRate,
            active = true,
        }
        state.trackedMontages[key] = entry
        if effectiveRule() then ctrl.refresh(false) end
        local function untrack()
            if not entry.active then return false end
            entry.active = false
            if state.trackedMontages[key] == entry then state.trackedMontages[key] = nil end
            local rec = state.records[key]
            if rec then
                state.records[key] = nil
                local ok, err = restoreWithBudget(rec)
                if not ok then
                    rec.lastError = err or rec.lastError
                    state.pending[key] = rec
                    return false, pendingDetail(rec)
                end
                return true
            end
            local pendingRec = state.pending[key]
            if pendingRec then
                local ok, err = restoreWithBudget(pendingRec)
                if ok then
                    state.pending[key] = nil
                    return true
                end
                pendingRec.lastError = err or pendingRec.lastError
                return false, pendingDetail(pendingRec)
            end
            return true
        end
        return untrack
    end

    function ctrl.untrackMontage(instance, montage)
        local key = "montage:" .. address(instance) .. ":" .. address(montage)
        local entry = state.trackedMontages[key]
        if not entry then return false end
        entry.active = false
        state.trackedMontages[key] = nil
        local rec = state.records[key]
        if rec then
            state.records[key] = nil
            local ok, err = restoreWithBudget(rec)
            if not ok then
                rec.lastError = err or rec.lastError
                state.pending[key] = rec
                return false, pendingDetail(rec)
            end
            return true
        end
        local pendingRec = state.pending[key]
        if pendingRec then
            local ok, err = restoreWithBudget(pendingRec)
            if ok then
                state.pending[key] = nil
                return true
            end
            pendingRec.lastError = err or pendingRec.lastError
            return false, pendingDetail(pendingRec)
        end
        return true
    end

    function ctrl.retryPending(reset)
        local errors = retryPending(reset == true)
        state.lastErrors = errors
        if #errors > 0 then return false, table.concat(errors, "; ") end
        return true
    end

    function ctrl.scheduleDetachedRecovery()
        return scheduleDetachedRecovery()
    end

    function ctrl.pendingError()
        return pendingFailure()
    end

    function ctrl.hasPending()
        return next(state.pending) ~= nil
    end

    function ctrl.hasPendingRetry()
        return pendingHasRetry()
    end

    function ctrl.prime()
        return ensureNotify()
    end

    function ctrl._destroy()
        state.recoveryGeneration = state.recoveryGeneration + 1
        state.recoveryScheduled = false
        local errors = retryPending(true)
        for _, err in ipairs(restoreActiveRecords()) do
            errors[#errors + 1] = err
        end
        if #errors > 0 then
            table.sort(errors)
            state.lastErrors = errors
        end
        releaseNotify()
        state.candidates = {}
        state.trackedMontages = {}
    end

    -- Expose internal state for unit tests.
    ctrl._state = state
    return ctrl
end

---------------------------------------------------------------------------------------------------
-- shared controller + per-mod facade with automatic teardown and refresh timer
---------------------------------------------------------------------------------------------------

local sharedCtrl

local function getShared()
    if not sharedCtrl then sharedCtrl = M.new({}) end
    return sharedCtrl
end

function M.shared()
    return getShared()
end

function M.forMod(m, _api, _Mod)
    local facade = {}
    local shared = getShared()
    local function enabled()
        return type(m) ~= "table" or m.enabled ~= false
    end
    if enabled() and type(shared.prime) == "function" then shared.prime() end

    local function apply(label, multiplier, sopt)
        if not enabled() then return nil, "mod is disabled" end
        if sopt ~= nil and type(sopt) ~= "table" then
            return nil, "setSpeed options must be a table"
        end
        local interval, intervalErr = normalizeRefreshMs(sopt and sopt.refreshMs)
        if not interval then return nil, intervalErr end
        local ctrl = getShared()
        local token, err = ctrl.setSpeed(multiplier, sopt)
        if not token then return nil, err end

        local timerHandle
        local function stopTimer()
            if timerHandle and type(timerHandle.cancel) == "function" then
                pcall(timerHandle.cancel, timerHandle)
            end
            timerHandle = nil
        end

        local wantsRefresh = type(sopt) ~= "table" or sopt.refresh ~= false
        local timerApi = _Mod and _Mod.timer
        if wantsRefresh and type(timerApi) == "table" and type(timerApi.every) == "function" then
            local okT, handle = pcall(timerApi.every, interval, function()
                if token:active() or ctrl.hasPendingRetry() then
                    ctrl.refresh(false)
                end
                if not token:active() and not ctrl.hasPendingRetry() then
                    stopTimer()
                end
            end)
            if okT then timerHandle = handle end
        end

        local wrapper = {}
        local function clear()
            if not enabled() then return false, "mod is disabled" end
            if not token:active() then return false end
            local ok, cerr = token:clear()
            if not ctrl.hasPendingRetry() then stopTimer() end
            if not ok and not timerHandle and type(ctrl.scheduleDetachedRecovery) == "function" then
                ctrl.scheduleDetachedRecovery()
            end
            return ok, cerr
        end
        function wrapper:clear()
            return clear()
        end
        function wrapper:set(value)
            if not enabled() then return false, "mod is disabled" end
            return token:set(value)
        end
        function wrapper:setSpeed(value)
            if not enabled() then return false, "mod is disabled" end
            return token:set(value)
        end
        function wrapper:active()
            return token:active()
        end
        function wrapper:value()
            return token:value()
        end

        ownership.defer(m, label, function()
            local ok, cerr = true, nil
            if token:active() then
                ok, cerr = token:clear()
            else
                ctrl.refresh(false)
                local perr = ctrl.pendingError()
                if perr then
                    ok, cerr = false, perr
                end
            end
            if not ctrl.hasPendingRetry() then stopTimer() end
            if not ok then
                if type(ctrl.scheduleDetachedRecovery) == "function" then
                    ctrl.scheduleDetachedRecovery()
                end
                return false, cerr
            end
            return true
        end)

        return wrapper
    end

    function facade.setSpeed(multiplier, sopt)
        return apply("battle.setSpeed", multiplier, sopt)
    end

    function facade.setPlayRate(multiplier, sopt)
        return apply("anim.setPlayRate", multiplier, sopt)
    end

    return facade
end

function M._reset()
    if sharedCtrl then
        pcall(sharedCtrl._destroy)
        sharedCtrl = nil
    end
end

return M
