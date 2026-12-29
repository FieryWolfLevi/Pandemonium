-- SoulsAndRules: custom soul + custom Femme rule + house-rule tweak.
-- Every registration, handler and hook below is owned by the mod and is
-- removed automatically when the mod is disabled or reloaded (A5 cleanup).
local SOUL_ID = 7101
local RULE_ID = 7101

local okSoul, soulErr = Mod.addSoul({
    id = SOUL_ID,
    name = "Last Call Soul",
    description = "The next drink is a little weaker.",
    price = 20,
    slots = { "bar", "restroom" },
    duration = "nextRound",
    template = "Greed",
    onSwallow = function(ctx)
        Mod.log.info("swallowed %s (%s)", tostring(ctx.name), tostring(ctx.source))
    end,
})
if not okSoul then
    Mod.log.warn("soul registration unavailable: %s", tostring(soulErr))
end

local okRule, ruleErr = Mod.addRule({
    id = RULE_ID,
    name = "Barkeep's Favour",
    description = "The player gets a free rule change on the next suggestion.",
    category = "mod",
    levels = { 3, 4, 5 },
    template = 1,
    onApply = function() Mod.log.info("rule %d active", RULE_ID) end,
    onTurn = function(ctx)
        Mod.log.debug("rule %d turn %s", RULE_ID, tostring(ctx.game and ctx.game.turn))
    end,
    onRemove = function() Mod.log.info("rule %d removed", RULE_ID) end,
})
if not okRule then
    Mod.log.warn("rule registration unavailable: %s", tostring(ruleErr))
end

-- Grant the soul when a battle starts if the game reports a run.
Mod.game.on("gameStart", function()
    if Mod.run and Mod.run.set then Mod.run.set("lastSoulId", SOUL_ID) end
end)

-- Free the next rule change while the game is suggesting rules.
Mod.game.on("phase", function(name)
    if name == "SuggestChangeRules" then
        Mod.game.rules.set("hardFamRuleChangeCost", 0)
    end
end)

Mod.game.on("battleEnd", function(result)
    if Mod.config.get("announceResult") ~= false then
        Mod.ui.toast("Battle ended: " .. tostring(result), 2)
    end
end)
