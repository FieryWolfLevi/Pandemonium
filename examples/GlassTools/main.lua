-- Example: world-to-screen projection plus reversible native glass commands.
local labelToken, addedToken, arrangeToken, famToken

local function clearAll()
    for _, token in ipairs({ famToken, arrangeToken, addedToken, labelToken }) do
        if token and token:active() then token:clear() end
    end
    famToken, arrangeToken, addedToken, labelToken = nil, nil, nil, nil
end

Mod.game.on("gameStart", function()
    local glasses = Mod.battle.getGlassPositions()
    for _, entry in ipairs(glasses) do
        local world = entry.worldPos
        if world then
            local screen = Mod.world.projectToScreen(world.x, world.y, world.z)
            Mod.log("glass %d -> %s at %s,%s onScreen=%s inViewport=%s", entry.index,
                tostring(entry.address),
                screen and string.format("%.0f", screen.x) or "unavailable",
                screen and string.format("%.0f", screen.y) or "-",
                screen and tostring(screen.onScreen) or "false",
                screen and tostring(screen.inViewport) or "false")
        end
    end
end)

Mod.keys.bind("F8", function()
    clearAll()
    labelToken = Mod.battle.setGlassLabel("left", "Example")
    addedToken = Mod.battle.addGlass(10, { placer = Mod.game.player.get() })
    arrangeToken = Mod.battle.arrangeGlassesSymmetric(1.5)
    famToken = Mod.battle.countUpFamAlcoholMax(2)
    Mod.log("glass tools applied; disabling the mod restores them")
end)
