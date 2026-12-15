-- Public PandemoniumAPI -- semver + deprecation policy apply.
-- api.status: Mod.status.apply with stacking, duration, turn/battle/run/time expiry, and mod ownership.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}

local VALID_STACKING = {
    stack = true,
    refresh = true,
    replace = true,
    ignore = true,
    independent = true,
}

local VALID_EXPIRES = {
    turn = true,
    battle = true,
    run = true,
    manual = true,
    time = true,
}

function M.normalizeTarget(target)
    if target == nil then return "player" end
    if type(target) ~= "string" or target == "" then return nil, "target must be a non-empty string" end
    if target == "bartender" then return "fam" end
    return target
end

function M.forMod(m, api, Mod)
    local id = m.id
    local S = {}
    local entries = {} -- list of active status records
    local nextInstanceId = 1
    local hooked = false
    local disposed = false

    local function now()
        if api and type(api.now) == "function" then return api.now() end
        return os.clock()
    end

    local function safeCall(label, fn, ...)
        if type(fn) ~= "function" then return end
        local ok, err = pcall(fn, ...)
        if not ok then
            log.modError(id, "Mod.status %s callback failed: %s", label, tostring(err))
        end
    end

    local function cancelTimer(rec)
        if rec._timer and type(rec._timer.cancel) == "function" then
            pcall(rec._timer.cancel, rec._timer)
        end
        rec._timer = nil
    end

    local function removeRecord(rec, reason, expired)
        if not rec._active then return false end
        rec._active = false
        cancelTimer(rec)
        for i = #entries, 1, -1 do
            if entries[i] == rec then
                table.remove(entries, i)
                break
            end
        end
        if expired then
            safeCall("onExpire", rec._onExpire, rec, reason)
        end
        safeCall("onRemove", rec._onRemove, rec, reason)
        return true
    end

    local function pruneExpired()
        if disposed then return end
        local t = now()
        local i = 1
        while i <= #entries do
            local rec = entries[i]
            if rec._expiresAt and t >= rec._expiresAt then
                removeRecord(rec, "seconds", true)
            else
                i = i + 1
            end
        end
    end

    local function expireByScope(scopes, reason)
        pruneExpired()
        local i = 1
        while i <= #entries do
            local rec = entries[i]
            if scopes[rec.expires] then
                removeRecord(rec, reason, true)
            else
                i = i + 1
            end
        end
    end

    local function ensureHooks()
        if hooked or disposed then return end
        hooked = true
        if Mod and Mod.game and type(Mod.game.on) == "function" then
            local okT, offT = pcall(Mod.game.on, "turnStart", function()
                if not disposed then S.tickTurn(1) end
            end)
            if okT and type(offT) == "function" then
                ownership.defer(m, "status turnStart", offT)
            end
            local okB, offB = pcall(Mod.game.on, "battleEnd", function()
                if not disposed then expireByScope({ turn = true, battle = true }, "battleEnd") end
            end)
            if okB and type(offB) == "function" then
                ownership.defer(m, "status battleEnd", offB)
            end
        end
        local okL, lc = pcall(require, "api.lifecycle")
        if okL and type(lc) == "table" and type(lc.on) == "function" then
            local okR, offR = pcall(lc.on, "runReset", function()
                if not disposed then expireByScope({ turn = true, battle = true, run = true }, "runReset") end
            end)
            if okR and type(offR) == "function" then
                ownership.defer(m, "status runReset", offR)
            end
        end
    end

    local function scheduleExpiry(rec, seconds)
        cancelTimer(rec)
        if not seconds or seconds <= 0 then
            rec._expiresAt = nil
            return
        end
        rec._expiresAt = now() + seconds
        if Mod and type(Mod.delay) == "function" and type(rawget(_G, "ExecuteWithDelay")) == "function" then
            local scope = (rec.expires == "run" or rec.expires == "manual" or rec.expires == "time") and "mod" or "battle"
            rec._timer = Mod.delay(seconds, function()
                if not disposed and rec._active then
                    removeRecord(rec, "seconds", true)
                end
            end, { scope = scope })
        end
    end

    ownership.defer(m, "status cleanup", function()
        disposed = true
        for i = #entries, 1, -1 do
            removeRecord(entries[i], "teardown", false)
        end
        entries = {}
    end)

    ---Applies a status effect with stacking and expiry semantics.
    ---@param opts table
    ---@return table|nil, string|nil
    function S.apply(opts)
        if disposed or m.enabled == false then return nil, "mod disabled" end
        if type(opts) ~= "table" then return nil, "status.apply expects a table" end
        if type(opts.id) ~= "string" or opts.id == "" then return nil, "status id must be a non-empty string" end

        local target, terr = M.normalizeTarget(opts.target)
        if not target then return nil, terr end

        local stacking = opts.stacking or "stack"
        if not VALID_STACKING[stacking] then
            return nil, "invalid stacking policy: " .. tostring(stacking)
        end

        local stacks = opts.stacks == nil and 1 or tonumber(opts.stacks)
        if not stacks or stacks ~= stacks or stacks < 1 or stacks ~= math.floor(stacks) then
            return nil, "stacks must be a whole number >= 1"
        end

        local maxStacks = opts.maxStacks
        if maxStacks ~= nil then
            maxStacks = tonumber(maxStacks)
            if not maxStacks or maxStacks ~= maxStacks or maxStacks < 1 or maxStacks ~= math.floor(maxStacks) then
                return nil, "maxStacks must be a whole number >= 1"
            end
        end

        local turns = opts.turns ~= nil and opts.turns or opts.duration
        if turns ~= nil then
            turns = tonumber(turns)
            if not turns or turns ~= turns or turns < 1 or turns ~= math.floor(turns) then
                return nil, "turns/duration must be a whole number >= 1"
            end
        end

        local seconds = opts.seconds
        if seconds ~= nil then
            seconds = tonumber(seconds)
            if not seconds or seconds ~= seconds or seconds <= 0 or seconds == math.huge then
                return nil, "seconds must be a positive finite number"
            end
        end

        local expires = opts.expires
        if expires == nil then
            expires = (seconds ~= nil and turns == nil) and "time" or "battle"
        end
        if not VALID_EXPIRES[expires] then
            return nil, "invalid expires policy: " .. tostring(expires)
        end
        if expires == "turn" and turns == nil then turns = 1 end

        pruneExpired()
        ensureHooks()

        local existing
        if stacking ~= "independent" then
            for _, rec in ipairs(entries) do
                if rec.id == opts.id and rec.target == target then
                    existing = rec
                    break
                end
            end
        end

        if existing then
            if stacking == "ignore" then
                return existing
            end
            local prevStacks = existing.stacks
            local nextStacks = prevStacks
            if stacking == "stack" then
                nextStacks = prevStacks + stacks
            elseif stacking == "refresh" then
                nextStacks = math.max(prevStacks, stacks)
            elseif stacking == "replace" then
                nextStacks = stacks
            end
            local effectiveMax = maxStacks or existing.maxStacks
            if effectiveMax then
                existing.maxStacks = effectiveMax
                if nextStacks > effectiveMax then nextStacks = effectiveMax end
            end
            existing.stacks = nextStacks

            if opts.refreshDuration ~= false then
                if turns ~= nil then existing.remainingTurns = turns end
                if seconds ~= nil then scheduleExpiry(existing, seconds) end
            end
            if opts.data ~= nil and stacking == "replace" then
                existing.data = opts.data
            end
            if opts.label ~= nil then existing.label = tostring(opts.label) end
            if type(opts.onTick) == "function" then existing._onTick = opts.onTick end
            if type(opts.onExpire) == "function" then existing._onExpire = opts.onExpire end
            if type(opts.onRemove) == "function" then existing._onRemove = opts.onRemove end

            safeCall("onStack", opts.onStack or existing._onStack, existing, nextStacks - prevStacks, prevStacks)
            return existing
        end

        local initialStacks = maxStacks and math.min(stacks, maxStacks) or stacks
        local rec = {
            instanceId = nextInstanceId,
            id = opts.id,
            target = target,
            label = opts.label and tostring(opts.label) or opts.id,
            stacks = initialStacks,
            maxStacks = maxStacks,
            stacking = stacking,
            expires = expires,
            remainingTurns = turns,
            data = opts.data,
            _active = true,
            _onStack = opts.onStack,
            _onTick = opts.onTick,
            _onExpire = opts.onExpire,
            _onRemove = opts.onRemove,
        }
        nextInstanceId = nextInstanceId + 1

        function rec:isActive() return self._active == true end
        function rec:getStacks() return self._active and self.stacks or 0 end
        function rec:remove(reason) return removeRecord(self, reason or "manual", false) end
        function rec:cancel(reason) return removeRecord(self, reason or "manual", false) end
        function rec:refresh(newTurns, newSeconds)
            if not self._active then return false end
            if newTurns ~= nil then self.remainingTurns = newTurns end
            if newSeconds ~= nil then scheduleExpiry(self, newSeconds) end
            return true
        end

        entries[#entries + 1] = rec
        if seconds ~= nil then scheduleExpiry(rec, seconds) end
        safeCall("onApply", opts.onApply, rec)
        return rec
    end

    function S.get(statusId, target)
        if type(statusId) ~= "string" or statusId == "" then return nil end
        local t = M.normalizeTarget(target)
        if not t then return nil end
        pruneExpired()
        for _, rec in ipairs(entries) do
            if rec.id == statusId and rec.target == t then return rec end
        end
        return nil
    end

    function S.has(statusId, target)
        return S.get(statusId, target) ~= nil
    end

    function S.stacks(statusId, target)
        local rec = S.get(statusId, target)
        return rec and rec.stacks or 0
    end

    function S.list(target)
        pruneExpired()
        local out = {}
        local t = target ~= nil and M.normalizeTarget(target) or nil
        for _, rec in ipairs(entries) do
            if t == nil or rec.target == t then
                out[#out + 1] = rec
            end
        end
        return out
    end

    function S.remove(statusId, target, reason)
        if type(statusId) ~= "string" or statusId == "" then return false end
        local t = M.normalizeTarget(target)
        if not t then return false end
        local removed = false
        for i = #entries, 1, -1 do
            local rec = entries[i]
            if rec.id == statusId and rec.target == t then
                if removeRecord(rec, reason or "manual", false) then removed = true end
            end
        end
        return removed
    end

    function S.clear(target, reason)
        local t = target ~= nil and M.normalizeTarget(target) or nil
        local count = 0
        for i = #entries, 1, -1 do
            local rec = entries[i]
            if t == nil or rec.target == t then
                if removeRecord(rec, reason or "clear", false) then count = count + 1 end
            end
        end
        return count
    end

    function S.tickTurn(n)
        n = tonumber(n) or 1
        if n < 1 then return 0 end
        pruneExpired()
        local expiredCount = 0
        local snapshot = {}
        for i = 1, #entries do snapshot[i] = entries[i] end
        for _, rec in ipairs(snapshot) do
            if rec._active and rec.remainingTurns ~= nil then
                rec.remainingTurns = rec.remainingTurns - n
                safeCall("onTick", rec._onTick, rec, "turn")
                if rec._active and rec.remainingTurns <= 0 then
                    if removeRecord(rec, "turns", true) then
                        expiredCount = expiredCount + 1
                    end
                end
            end
        end
        return expiredCount
    end

    return S
end

return M
