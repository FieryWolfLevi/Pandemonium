-- BattleSpeed: toggle reversible battle animation speed from a key binding.
local token

local function applySpeed()
    if token and token:active() then
        token:clear()
        token = nil
        Mod.log("Battle speed off")
        return
    end
    local multiplier = tonumber(Mod.config.get("multiplier")) or 2.0
    token = Mod.battle.setSpeed(multiplier)
    if token then
        Mod.log("Battle speed on (%sx)", tostring(token:value()))
    else
        Mod.log.warn("Battle speed unavailable")
    end
end

Mod.keys.bind("speedKey", applySpeed)

Mod.game.on("battleEnd", function()
    if token and token:active() then
        token:clear()
    end
    token = nil
end)
