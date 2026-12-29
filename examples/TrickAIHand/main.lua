-- Example: inspect Femme's Trick decisions and allow a larger hand.
local off
local limit

local function enable()
    off = Mod.battle.onOpponentTrickSelect(function(ctx)
        Mod.log("Femme candidate: %s (%s glasses left)",
            tostring(ctx.candidate and ctx.candidate.name or "none"), tostring(#(ctx.glasses or {})))
        -- Prefer Triple (FamSkill id 2) when it is in her hand; otherwise keep vanilla.
        for _, card in ipairs(ctx.hand or {}) do
            if card.id == 2 then return card.id end
        end
        return nil
    end)
    limit = Mod.battle.setHandLimit(8)
    if limit == nil then
        Mod.log.warn("hand limit override is unavailable")
    end
end

local function disable()
    if off then off(); off = nil end
    if limit then limit:clear(); limit = nil end
end

-- main.lua runs after the game and API are available.
enable()

-- Expose a setting or a key bind in a real mod instead of freeing immediately.
-- The loader calls the mod's cleanup on disable, which also removes these.
