-- AssetSwap: replace a drink texture and import an extra named image.
-- F11 restores both early; disabling/reloading the mod also restores them
-- automatically (A5 cleanup). Texture imports need the live game on the game thread.
local TARGET = "PUKEY_GODDESS_SHOT_TRICK/Content/Bacchus/Art/Prop/Drink/Texture/T_BOTTLE_I_00_Hellmouth_010.png"

local handle, err = Mod.assets.replace(TARGET, "art/drink_hellmouth.png")
if not handle then
    Mod.log.warn("texture replacement unavailable: %s", tostring(err))
end

local added = Mod.assets.add("asset_swap_banner", "art/banner.png")
if not added then
    Mod.log.warn("extra image unavailable")
end

Mod.keys.bind("F11", function()
    if handle and handle:isActive() then handle:restore() end
    Mod.assets.restore("asset_swap_banner")
    Mod.log.info("asset replacements restored")
end)

Mod.game.on("gameStart", function()
    if added and Mod.assets.get("asset_swap_banner") == nil then
        added = Mod.assets.add("asset_swap_banner", "art/banner.png")
    end
end)
