-- Tests for api.game_minigames (Heaven or Hell speed/outcome/events & glass-pick AI).
local test, eq, truthy = T.test, T.eq, T.truthy
local mgMod = require("api.game_minigames")
local modenv = require("core.modenv")
local ownership = require("core.ownership")

local function uobj(fields)
    local o = {}
    for k, v in pairs(fields or {}) do o[k] = v end
    function o:IsValid() return true end
    return o
end

test("game_minigames: normalizeOutcome and normalizeSpeed", function()
    eq(mgMod.normalizeOutcome("front"), true)
    eq(mgMod.normalizeOutcome("water"), true)
    eq(mgMod.normalizeOutcome("back"), false)
    eq(mgMod.normalizeOutcome("hell"), false)
    eq(mgMod.normalizeOutcome(true), true)
    eq(mgMod.normalizeOutcome(false), false)
    local badO, errO = mgMod.normalizeOutcome("invalid")
    eq(badO, nil)
    T.contains(errO, "outcome")

    eq(mgMod.normalizeSpeed(25.4), 25)
    local badS, errS = mgMod.normalizeSpeed(0)
    eq(badS, nil)
    T.contains(errS, "positive")
end)

test("game_minigames: speed, forced outcome, coinFlip event, and onGlassPick", function()
    local hooks = {}
    local ctrl = mgMod.new({
        hook = function(path, cbs)
            hooks[path] = cbs
            return function() hooks[path] = nil end
        end,
    })

    local spd = ctrl.setSpeed(15)
    local out = ctrl.setOutcome("hell")
    local flips = {}
    local offFlip = ctrl.onCoinFlip(function(ev) flips[#flips + 1] = ev end)

    local glassA = uobj({ name = "GlassA" })
    local glassB = uobj({ name = "GlassB" })
    local offPick = ctrl.onGlassPick("coinflip", function(_glass, ctx)
        eq(ctx.kind, "coinflip")
        return glassB
    end)

    -- 1) Effect Activate sets RotateSpeedPercent
    local effect = uobj({ RotateSpeedPercent = 100 })
    hooks[mgMod.PATHS.effectActivate].pre(effect)
    eq(effect.RotateSpeedPercent, 15)

    -- 2) Widget IsCurrentFront? forces return value & emits coinFlip
    local widget = uobj({ bUseFallbackResult = false, bFallbackFront = true })
    local widgetRet
    local wCtx = {
        setReturn = function(_, v) widgetRet = v end,
        getReturn = function() return widgetRet end,
    }
    hooks[mgMod.PATHS.isCurrentFront].pre(widget, wCtx)
    hooks[mgMod.PATHS.isCurrentFront].post(widget, wCtx)
    eq(widgetRet, false)
    eq(widget.bUseFallbackResult, true)
    eq(widget.bFallbackFront, false)
    eq(#flips, 1)
    eq(flips[1].front, false)
    eq(flips[1].drink, "hell")
    eq(flips[1].forced, true)

    -- 3) Ability Change Drink sets IsFront
    local ability = uobj({ IsFront = true })
    hooks[mgMod.PATHS.changeDrink].pre(ability)
    hooks[mgMod.PATHS.changeDrink].post(ability)
    eq(ability.IsFront, false)
    eq(#flips, 2)

    -- 4) onGlassPick replaces glass param
    local chosen = glassA
    local param = {
        get = function() return chosen end,
        set = function(_, v) chosen = v end,
    }
    hooks[mgMod.PATHS.pickCoinflip].pre(ability, param)
    eq(chosen, glassB)

    -- Cleanup tokens
    eq(spd:clear(), true)
    eq(out:clear(), true)
    eq(offFlip(), true)
    eq(offPick(), true)
    eq(ctrl.state().speed, nil)
    eq(ctrl.state().outcomeForced, false)
end)

test("game_minigames: Mod.game.minigames attached with automatic cleanup", function()
    mgMod._reset()
    local m = { id = "mg_a5", name = "Minigame A5", version = "1.0.0", dir = "/", handlers = { config = {}, title = {} }, enabled = true }
    local _, Mod = modenv.create(m, {
        fs = { read = function() return nil end, write = function() return true end },
        getSetting = function() return nil end,
        setSetting = function() return true end,
    })
    truthy(type(Mod.game.minigames) == "table", "Mod.game.minigames attached")
    truthy(type(Mod.addRule) == "function", "Mod.addRule attached")
    local hh = Mod.game.minigames.heavenOrHell({ speed = 25, outcome = "front" })
    eq(hh.state().speed, 25)
    eq(hh.state().outcome, "water")
    eq(hh.state().outcomeForced, true)
    eq(hh.clear(), true)
    eq(hh.state().speed, nil)
    eq(hh.state().outcome, nil)
    eq(hh.state().outcomeForced, false)

    local spd = Mod.game.minigames.speed(15)
    truthy(spd)
    eq(Mod.game.minigames.state().speed, 15)
    truthy(spd:clear())
    eq(Mod.game.minigames.state().speed, nil)
    local outAlias = Mod.game.minigames.outcome("hell")
    truthy(outAlias)
    eq(Mod.game.minigames.state().outcome, "hell")
    truthy(outAlias:clear())
    eq(Mod.game.minigames.state().outcome, nil)

    m.enabled = false
    ownership.drain(m.cleanups)
    eq(hh.state().speed, nil)
    eq(hh.state().outcome, nil)
    eq(hh.state().outcomeForced, false)
    mgMod._reset()
end)
