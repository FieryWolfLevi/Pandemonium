-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_minigames: Mod.game.minigames. Heaven or Hell coin-flip speed/outcome controls,
-- coin-flip event listeners, and trick glass-selection AI hooks, with automatic cleanup.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}
M.apiVersion = require("core.version")

local PATHS = {
    effectActivate = "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/BP_SkillEffect_SelectGlass_ChangeDrink_CoinFlip.BP_SkillEffect_SelectGlass_ChangeDrink_CoinFlip_C:Activate",
    isCurrentFront = "/Game/Bacchus/Art/UI/MainGame/CoinFlip/WB_CoinFlip.WB_CoinFlip_C:IsCurrentFront?",
    changeDrink = "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SelectGlass_ChangeDrinkByCoinflip.GA_SkillEffect_SelectGlass_ChangeDrinkByCoinflip_C:Change Drink",
    pickCoinflip = "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SelectGlass_ChangeDrinkByCoinflip.GA_SkillEffect_SelectGlass_ChangeDrinkByCoinflip_C:OnSelected",
    pickCheck = "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SelectGlass_CheckGlassAlcohol.GA_SkillEffect_SelectGlass_CheckGlassAlcohol_C:OnSelected",
    pickRemove = "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SelectGlass_RemoveGlass.GA_SkillEffect_SelectGlass_RemoveGlass_C:OnSelected",
    pickMultiply = "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/Ability/GA_SkillEffect_SelectGlass_MultiplyAlcohol.GA_SkillEffect_SelectGlass_MultiplyAlcohol_C:OnSelectedGlass",
}
M.PATHS = PATHS

local PICK_KIND_PATHS = {
    coinflip = PATHS.pickCoinflip,
    heavenOrHell = PATHS.pickCoinflip,
    check = PATHS.pickCheck,
    checkAlcohol = PATHS.pickCheck,
    remove = PATHS.pickRemove,
    removeGlass = PATHS.pickRemove,
    multiply = PATHS.pickMultiply,
    multiplyAlcohol = PATHS.pickMultiply,
}

local ALL_PICK_KINDS = { "coinflip", "checkAlcohol", "removeGlass", "multiplyAlcohol" }

local function defaultValid(o)
    if o == nil or (type(o) ~= "userdata" and not (type(o) == "table" and type(o.IsValid) == "function")) then
        return false
    end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function makeRuntime(opts)
    opts = opts or {}
    local valid = opts.isValid or defaultValid

    local function hook(path, cbs)
        if type(opts.hook) == "function" then
            return opts.hook(path, cbs)
        end
        if type(_G.RegisterHook) ~= "function" then return nil end
        local preId, postId = _G.RegisterHook(path, function(...)
            local n = select("#", ...)
            local self = select(1, ...)
            local ctx = cbs._ctxFactory and cbs._ctxFactory(...) or nil
            if cbs.pre then
                if n >= 2 then
                    cbs.pre(self, select(2, ...), ctx)
                else
                    cbs.pre(self, ctx)
                end
            end
        end, function(...)
            if cbs.post then cbs.post(...) end
        end)
        return preId, postId
    end

    local function setParam(param, value)
        if type(opts.setParam) == "function" then
            return opts.setParam(param, value)
        end
        if type(param) == "userdata" and type(param.set) == "function" then
            return pcall(function() param:set(value) end)
        elseif type(param) == "table" and type(param.set) == "function" then
            return pcall(function() param:set(value) end)
        end
        return false
    end

    local function getParam(param)
        if type(param) == "userdata" and type(param.get) == "function" then
            local ok, v = pcall(function() return param:get() end)
            if ok then return v end
        elseif type(param) == "table" and type(param.get) == "function" then
            local ok, v = pcall(function() return param:get() end)
            if ok then return v end
        end
        return param
    end

    return {
        valid = valid,
        hook = hook,
        setParam = setParam,
        getParam = getParam,
    }
end

function M.normalizeOutcome(val)
    if val == nil then return nil end
    if type(val) == "boolean" then return val end
    if type(val) == "function" then return val end
    if type(val) == "string" then
        local s = val:lower()
        if s == "front" or s == "water" or s == "heaven" then return true end
        if s == "back" or s == "hell" or s == "hellspirytus" then return false end
    end
    return nil, "outcome must be 'front'|'water'|true, 'back'|'hell'|false, or a function"
end

function M.normalizeSpeed(percent)
    if type(percent) ~= "number" or percent ~= percent or percent <= 0 then
        return nil, "speed percent must be a positive number"
    end
    local v = math.floor(percent + 0.5)
    if v < 1 then v = 1 end
    if v > 1000 then v = 1000 end
    return v
end

local function evalOutcome(spec, ctx)
    if spec == nil then return nil end
    if type(spec) == "boolean" then return spec end
    if type(spec) == "function" then
        local ok, res = pcall(spec, ctx)
        if not ok then
            log.warn("[minigames] outcome callback error: %s", tostring(res))
            return nil
        end
        local norm = M.normalizeOutcome(res)
        if type(norm) == "boolean" then return norm end
    end
    return nil
end

function M.new(opts)
    opts = opts or {}
    local rt = makeRuntime(opts)
    local state = {
        speedRules = {},     -- { id, value, active }
        outcomeRules = {},   -- { id, spec, active }
        coinFlipListeners = {},
        pickListeners = {},  -- kind -> list of { id, fn, active }
        nextId = 0,
        hooks = {
            effect = false,
            widget = false,
            ability = false,
            pick = {},
        },
        lastFlip = nil,
    }

    local function nextId()
        state.nextId = state.nextId + 1
        return state.nextId
    end

    local function currentSpeed()
        local latest
        for _, r in ipairs(state.speedRules) do
            if r.active then latest = r.value end
        end
        return latest
    end

    local function currentOutcomeSpec()
        local latest
        for _, r in ipairs(state.outcomeRules) do
            if r.active then latest = r.spec end
        end
        return latest
    end

    -- Human-readable view of the active forced outcome.  Boolean specs are
    -- rendered with the same vocabulary the setter accepts; callback specs are
    -- returned as-is because their result depends on the flip context.
    local function currentOutcome()
        local spec = currentOutcomeSpec()
        if spec == nil then return nil end
        if type(spec) == "boolean" then return spec and "water" or "hell" end
        return spec
    end

    local function emitCoinFlip(ev)
        state.lastFlip = ev
        for _, l in ipairs(state.coinFlipListeners) do
            if l.active then
                local ok, err = pcall(l.fn, ev)
                if not ok then
                    log.warn("[minigames] onCoinFlip error: %s", tostring(err))
                end
            end
        end
    end

    local function ensureEffectHook()
        if state.hooks.effect then return end
        state.hooks.effect = true
        rt.hook(PATHS.effectActivate, {
            pre = function(self)
                local spd = currentSpeed()
                if spd ~= nil and rt.valid(self) then
                    pcall(function() self.RotateSpeedPercent = spd end)
                end
            end,
        })
    end

    local function ensureOutcomeHooks()
        if not state.hooks.widget then
            state.hooks.widget = true
            rt.hook(PATHS.isCurrentFront, {
                pre = function(self, ctx)
                    local spec = currentOutcomeSpec()
                    if spec == nil then return end
                    local forced = evalOutcome(spec, { source = "widget", widget = self })
                    if forced ~= nil then
                        if rt.valid(self) then
                            pcall(function()
                                self.bUseFallbackResult = true
                                self.bFallbackFront = forced
                            end)
                        end
                        if (type(ctx) == "table" or type(ctx) == "userdata") and type(ctx.setReturn) == "function" then
                            pcall(function() ctx:setReturn(forced) end)
                        end
                    end
                end,
                post = function(self, ctx)
                    local res
                    if (type(ctx) == "table" or type(ctx) == "userdata") and type(ctx.getReturn) == "function" then
                        local ok, r = pcall(function() return ctx:getReturn() end)
                        if ok then res = r end
                    end
                    if type(res) ~= "boolean" then
                        res = evalOutcome(currentOutcomeSpec(), { source = "widget", widget = self })
                    end
                    if type(res) == "boolean" then
                        emitCoinFlip({
                            front = res,
                            side = res and "front" or "back",
                            drink = res and "water" or "hell",
                            source = "widget",
                            forced = currentOutcomeSpec() ~= nil,
                        })
                    end
                end,
            })
        end
        if not state.hooks.ability then
            state.hooks.ability = true
            rt.hook(PATHS.changeDrink, {
                pre = function(self)
                    local spec = currentOutcomeSpec()
                    if spec == nil or not rt.valid(self) then return end
                    local forced = evalOutcome(spec, { source = "ability", ability = self })
                    if forced ~= nil then
                        pcall(function() self.IsFront = forced end)
                    end
                end,
                post = function(self)
                    if not rt.valid(self) then return end
                    local ok, isFront = pcall(function() return self.IsFront end)
                    if ok and type(isFront) == "boolean" then
                        emitCoinFlip({
                            front = isFront,
                            side = isFront and "front" or "back",
                            drink = isFront and "water" or "hell",
                            source = "ability",
                            forced = currentOutcomeSpec() ~= nil,
                        })
                    end
                end,
            })
        end
    end

    local function ensurePickHook(kind)
        local path = PICK_KIND_PATHS[kind]
        if not path or state.hooks.pick[path] then return end
        state.hooks.pick[path] = true
        rt.hook(path, {
            pre = function(self, glassParam)
                local glass = rt.getParam(glassParam)
                local list = state.pickListeners[kind]
                if not list or #list == 0 then return end
                local chosen
                for _, l in ipairs(list) do
                    if l.active then
                        local ok, res = pcall(l.fn, glass, { kind = kind, ability = self })
                        if ok and res ~= nil then
                            chosen = res
                        elseif not ok then
                            log.warn("[minigames] onGlassPick(%s) error: %s", kind, tostring(res))
                        end
                    end
                end
                if chosen ~= nil and chosen ~= glass then
                    rt.setParam(glassParam, chosen)
                end
            end,
        })
    end

    local ctrl = {}

    function ctrl.setSpeed(percent)
        local v, err = M.normalizeSpeed(percent)
        if not v then return nil, err end
        ensureEffectHook()
        local rule = { id = nextId(), value = v, active = true }
        state.speedRules[#state.speedRules + 1] = rule
        local token = {}
        function token:set(newPct)
            if not rule.active then return false, "token cleared" end
            local nv, nerr = M.normalizeSpeed(newPct)
            if not nv then return false, nerr end
            rule.value = nv
            return true
        end
        function token:clear()
            if not rule.active then return false end
            rule.active = false
            for i, r in ipairs(state.speedRules) do
                if r == rule then table.remove(state.speedRules, i); break end
            end
            return true
        end
        function token:value()
            return rule.active and rule.value or nil
        end
        function token:active()
            return rule.active == true
        end
        return token
    end
    ctrl.speed = ctrl.setSpeed

    function ctrl.setOutcome(outcome)
        local norm, err = M.normalizeOutcome(outcome)
        if outcome ~= nil and norm == nil then return nil, err end
        ensureOutcomeHooks()
        local rule = { id = nextId(), spec = norm, active = true }
        state.outcomeRules[#state.outcomeRules + 1] = rule
        local token = {}
        function token:set(newOutcome)
            if not rule.active then return false, "token cleared" end
            local n2, err2 = M.normalizeOutcome(newOutcome)
            if newOutcome ~= nil and n2 == nil then return false, err2 end
            rule.spec = n2
            return true
        end
        function token:clear()
            if not rule.active then return false end
            rule.active = false
            for i, r in ipairs(state.outcomeRules) do
                if r == rule then table.remove(state.outcomeRules, i); break end
            end
            return true
        end
        function token:active()
            return rule.active == true
        end
        return token
    end
    ctrl.outcome = ctrl.setOutcome

    function ctrl.onCoinFlip(fn)
        if type(fn) ~= "function" then error("onCoinFlip expects a function", 2) end
        ensureOutcomeHooks()
        local listener = { id = nextId(), fn = fn, active = true }
        state.coinFlipListeners[#state.coinFlipListeners + 1] = listener
        return function()
            if not listener.active then return false end
            listener.active = false
            for i, l in ipairs(state.coinFlipListeners) do
                if l == listener then table.remove(state.coinFlipListeners, i); break end
            end
            return true
        end
    end

    function ctrl.onGlassPick(kindOrFn, maybeFn)
        local kinds, fn
        if type(kindOrFn) == "function" then
            kinds = ALL_PICK_KINDS
            fn = kindOrFn
        elseif type(kindOrFn) == "string" then
            fn = maybeFn
            if kindOrFn == "all" or kindOrFn == "*" then
                kinds = ALL_PICK_KINDS
            elseif PICK_KIND_PATHS[kindOrFn] then
                kinds = { kindOrFn }
            else
                error("onGlassPick: unknown kind '" .. kindOrFn .. "'", 2)
            end
        else
            error("onGlassPick expects (fn) or (kind, fn)", 2)
        end
        if type(fn) ~= "function" then error("onGlassPick requires a callback function", 2) end
        local records = {}
        for _, k in ipairs(kinds) do
            ensurePickHook(k)
            state.pickListeners[k] = state.pickListeners[k] or {}
            local rec = { id = nextId(), fn = fn, active = true }
            state.pickListeners[k][#state.pickListeners[k] + 1] = rec
            records[#records + 1] = { kind = k, rec = rec }
        end
        return function()
            local removed = false
            for _, item in ipairs(records) do
                if item.rec.active then
                    item.rec.active = false
                    removed = true
                    local list = state.pickListeners[item.kind]
                    if list then
                        for i, l in ipairs(list) do
                            if l == item.rec then table.remove(list, i); break end
                        end
                    end
                end
            end
            return removed
        end
    end

    function ctrl.state()
        return {
            speed = currentSpeed(),
            outcome = currentOutcome(),
            outcomeForced = currentOutcomeSpec() ~= nil,
            lastFlip = state.lastFlip,
        }
    end

    ctrl._state = state
    return ctrl
end

local sharedCtrl

local function getShared(Mod)
    if not sharedCtrl then
        sharedCtrl = M.new({
            hook = Mod and Mod.hook or nil,
        })
    end
    return sharedCtrl
end

function M.forMod(m, _api, Mod)
    local ctrl = getShared(Mod)
    local mg = {}

    local function wrapTok(label, tok, err)
        if tok then
            ownership.defer(m, label, function() tok:clear() end)
        end
        return tok, err
    end

    function mg.setSpeed(percent)
        return wrapTok("minigames.speed", ctrl.setSpeed(percent))
    end
    mg.speed = mg.setSpeed

    function mg.setOutcome(outcome)
        return wrapTok("minigames.outcome", ctrl.setOutcome(outcome))
    end
    mg.outcome = mg.setOutcome

    function mg.onCoinFlip(fn)
        local unsub = ctrl.onCoinFlip(fn)
        return ownership.subscription(m, "minigames.onCoinFlip", unsub)
    end

    function mg.onGlassPick(kindOrFn, maybeFn)
        local unsub = ctrl.onGlassPick(kindOrFn, maybeFn)
        return ownership.subscription(m, "minigames.onGlassPick", unsub)
    end

    function mg.state()
        return ctrl.state()
    end

    function mg.heavenOrHell(hopts)
        local h = {}
        local tokens = {}
        local function remember(tok)
            if tok then tokens[#tokens + 1] = tok end
            return tok
        end
        function h.setSpeed(percent) return remember(mg.setSpeed(percent)) end
        h.speed = h.setSpeed
        function h.setOutcome(outcome) return remember(mg.setOutcome(outcome)) end
        h.outcome = h.setOutcome
        function h.onCoinFlip(fn) return mg.onCoinFlip(fn) end
        function h.onGlassPick(kindOrFn, maybeFn) return mg.onGlassPick(kindOrFn, maybeFn) end
        function h.state() return mg.state() end
        -- Clear the speed/outcome rules created through this helper (including
        -- the ones applied by the options table below).
        function h.clear()
            for i = #tokens, 1, -1 do pcall(tokens[i].clear, tokens[i]) end
            tokens = {}
            return true
        end
        if type(hopts) == "table" then
            if hopts.speed ~= nil then h.setSpeed(hopts.speed) end
            if hopts.outcome ~= nil then h.setOutcome(hopts.outcome) end
            if type(hopts.onCoinFlip) == "function" then h.onCoinFlip(hopts.onCoinFlip) end
            if type(hopts.onGlassPick) == "function" then h.onGlassPick(hopts.onGlassPick) end
        end
        return h
    end

    return mg
end

function M._reset()
    sharedCtrl = nil
end

return M
