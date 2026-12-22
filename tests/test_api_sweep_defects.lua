-- Known failing assertions revealed while closing the 1.3.3 API-sweep gaps.
-- Kept out of tests/run.lua so the main offline suite stays green; run this file directly.
local soulsMod = require("api.game_souls")

local function soulObj(full, fields)
    local o = {
        IsValid = function() return true end,
        GetFullName = function() return full end,
        GetFName = function() return { ToString = function() return (full:match("([^/%.]+)$") or full) end } end,
        GetOuter = function() return {} end,
    }
    for k, v in pairs(fields or {}) do o[k] = v end
    return o
end

local function withGlobals(values, fn)
    local saved = {}
    for k, v in pairs(values) do saved[k] = rawget(_G, k); rawset(_G, k, v) end
    local ok, err = pcall(fn)
    for k in pairs(values) do rawset(_G, k, saved[k]) end
    if not ok then error(err, 0) end
end

-- DEFECT (1.3.3): Mod.game.souls.acquire silently falls back to the soul's default
-- duration when an invalid opts.duration is supplied instead of returning false, err.
-- The unreachable "invalid duration" branch in api/game_souls.lua is exposed by this test.
T.test("DEFECT souls: acquire rejects an invalid opts.duration instead of using the default", function()
    soulsMod._clear()
    local greed = soulObj("/Game/Bacchus/Gameplay/MainGame/Soul/DA_Soul_Unique_Greed_01.DA_Soul_Unique_Greed_01", {
        SoulID = 101, SoulName = "Greed", RequiredCoin = 50, SpawnPoint = 1, bPermanent = true,
        FixedSpotCandidates = { GetArrayNum = function() return 0 end },
    })
    local m = { id = "SoulBadDuration", dir = "/tmp/", enabled = true, cleanups = {} }
    local Mod = { game = {} }
    withGlobals({
        FindAllOf = function(cls) if cls == "BCS_SoulDataAsset" then return { greed } end return {} end,
        FindFirstOf = function() return nil end,
        GetEnum = function() return { WallMirror = 1, ToiletMirror = 2 } end,
        FName = function(s) return s end,
        FText = function(s) return { ToString = function() return s end } end,
        ExecuteInGameThread = function(fn) fn() end,
        RegisterHook = function() return 1 end,
    }, function()
        local ext = soulsMod.forMod(m, {}, Mod)
        local ok, err = ext.souls.acquire(101, { duration = "forever" })
        T.eq(ok, false)
        T.contains(tostring(err), "invalid duration")
    end)
    soulsMod._clear()
end)
