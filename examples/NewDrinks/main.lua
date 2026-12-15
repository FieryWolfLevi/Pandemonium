-- Drink definitions live in drinks.json; Lua adds Sinoff Ice's random ABV and consumed effect.
local DRINK_ID = 2001

-- 3 s freeze border: fades in/out and covers the game's 16:9 picture (built once, reused).
local freeze = Mod.ui.overlay{ image = "art/freeze.png", seconds = 3, fadeIn = 0.5, fadeOut = 1.0 }

local function onSinoffIceConsumed(ctx)
    if not ctx or ctx.id ~= DRINK_ID or ctx.who ~= "player" then return end
    local ok, result, err = pcall(Mod.audio.play, "/Game/Bacchus/Audio/SE/Soul_Gain")
    if not ok or result == nil or result == false then
        Mod.log("could not play Sinoff Ice sound: %s", tostring(ok and err or result))
    end
    freeze:show()
end

local data, loadErr = Mod.game.loadData("drinks.json")
if type(data) ~= "table" or type(data.drinks) ~= "table" or #data.drinks == 0 then
    Mod.log("could not load drinks from drinks.json: %s", tostring(loadErr or "invalid or empty drink list"))
else
    local registered = 0
    for index, drink in ipairs(data.drinks) do
        if type(drink) ~= "table" then
            Mod.log("skipped invalid drink entry #%d", index)
        else
            if drink.id == DRINK_ID then
                -- re-rolled every time the bar is drawn (turn start and each reroll)
                drink.alcohol = function() return math.random(1, 5) end
                drink.onConsume = function(ctx)
                    onSinoffIceConsumed(ctx)
                    if ctx and ctx.id == DRINK_ID and ctx.who == "player" then
                        Mod.nextDrinkModifier({ target = "player", addAbv = -1, preventPuke = true })
                    end
                end
            end
            local ok, registerErr = Mod.addDrink(drink)
            if ok then
                registered = registered + 1
            else
                Mod.log("could not register drink entry #%d: %s", index, tostring(registerErr))
            end
        end
    end
    Mod.log("registered %d drink(s) from drinks.json", registered)
end
