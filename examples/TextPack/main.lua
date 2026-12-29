-- TextPack: localized text rows plus a dialogue line and subtitle.
-- Rows, lines, key binds, event subscriptions and subtitle handles are owned
-- by the mod and are cleaned up automatically on disable/reload (A5 cleanup).
local NOTICE = "TEXTPACK_NOTICE"
local GREETING = "TEXTPACK_GREETING"
local GREETING_JA = "こんばんは、バーテンダー。"

-- A generic UI text row; Mod.dialogue.addLine below adds its own dialogue row.
local okText, textErr = Mod.text.add("UI", NOTICE, {
    en = "Press F9 to greet the barkeep.",
    ja = "F9 でバーテンダーに挨拶します。",
})
if not okText then
    Mod.log.warn("text row unavailable: %s", tostring(textErr))
end

local okLine, lineErr = Mod.dialogue.addLine({
    key = GREETING,
    group = "Event",
    text = {
        en = "Evening, barkeep. What is on the menu tonight?",
        ja = GREETING_JA,
    },
    voice = "voice/greeting.wav", -- optional; the line still shows as a subtitle without it
})
if not okLine then
    Mod.log.warn("dialogue line unavailable: %s", tostring(lineErr))
end

Mod.dialogue.react("drink", function(ctx)
    if ctx and ctx.who == "player" then
        return "TEXTPACK_GREETING"
    end
    return nil
end)

Mod.keys.bind("F9", function()
    local text = Mod.text.get(GREETING) or Mod.text.format(GREETING)
    local handle, err = Mod.dialogue.subtitle(text, 3)
    if not handle then
        Mod.log.warn("subtitle unavailable: %s", tostring(err))
    end
end)

Mod.game.on("battleEnd", function()
    Mod.dialogue.say(GREETING)
end)
