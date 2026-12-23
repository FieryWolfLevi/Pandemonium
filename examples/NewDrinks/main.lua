-- Drink definitions live in drinks.json; Lua adds Sinoff Ice's random ABV and consumed effect.
local DRINK_ID = 2001

-- 3 s freeze border: fades in/out and covers the game's 16:9 picture (built once, reused).
local freeze = Mod.ui.overlay{ image = "art/freeze.png", seconds = 3, fadeIn = 0.5, fadeOut = 1.0 }

-- Lifetime count of Sinoff Ice shots; saved in Mod.data, toast on each milestone.
local COUNTER = "sinoff_ice_shots"
local MILESTONES = { 5, 10, 25 }
Mod.counters.define(COUNTER, { scope = "forever", min = 0 })
for _, milestone in ipairs(MILESTONES) do
    Mod.counters.onReach(COUNTER, milestone, function()
        Mod.ui.toast(("Sinoff Ice shot #%d - stay frosty!"):format(milestone), 3)
    end)
end

-- Icy camera effects last as long as the freeze overlay. Each drink gets a token so a
-- timer from an earlier shot cannot stop the effects of a newer one.
local FX_SECONDS = 3
local fxToken = 0

local function stopIcyFx()
    Mod.fx.postProcess({ vignette = false, chromaticAberration = false })
    Mod.fx.cameraShake(false)
end

local function startIcyFx()
    if Mod.config.get("cameraEffects") == false then return end
    fxToken = fxToken + 1
    local token = fxToken
    Mod.fx.postProcess({ vignette = 2, chromaticAberration = 1.5 })
    Mod.fx.cameraShake(0.3)
    -- scope "mod": run even if the battle ends first, so nothing stays stuck
    Mod.delay(FX_SECONDS, function()
        if token == fxToken then stopIcyFx() end
    end, { scope = "mod" })
end

local function onSinoffIceConsumed(ctx)
    if not ctx or ctx.id ~= DRINK_ID or ctx.who ~= "player" then return end
    local ok, result, err = pcall(Mod.audio.play, "/Game/Bacchus/Audio/SE/Soul_Gain")
    if not ok or result == nil or result == false then
        Mod.log("could not play Sinoff Ice sound: %s", tostring(ok and err or result))
    end
    freeze:show()
    startIcyFx()
    Mod.counters.add(COUNTER, 1)
end

-- Queues the -1 ABV modifier and shows it as a one-turn status.
local function chillNextDrink()
    local handle, err = Mod.nextDrinkModifier({ target = "player", addAbv = -1, preventPuke = true })
    if not handle then
        Mod.log("could not queue Sinoff Ice modifier: %s", tostring(err))
        return
    end
    Mod.status.apply{ id = "sinoff_chill", target = "player", label = "Chilled (-1 ABV next)", turns = 1, expires = "turn" }
    Mod.ui.banner{ title = "Chilled", text = "Your next drink has -1 ABV and can't make you puke.", seconds = 3 }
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
                    if ctx and ctx.id == DRINK_ID and ctx.who == "player" then chillNextDrink() end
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
