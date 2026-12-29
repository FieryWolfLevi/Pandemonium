local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_souls: souls, player stats, key/inventory flags and the coin pre-hook.
-- Adds Mod.game.souls / Mod.game.player / Mod.game.keys and the "coinsChanging" event.
--
-- Game facts used here (docs/GAME_SYSTEMS.md + the private coverage plan): souls are standalone
-- BCS_SoulDataAsset assets named DA_Soul_{Unique,Common,Special}_*. Price is 50 for normal souls,
-- 10 for Cursed ones and 0 for the Silver/Gold key souls. Each soul names a spawn point of the
-- EBCS_SearchModeInteractPointID enum (WallMirror, ToiletMirror, ...). Everything else (asset field
-- names, the soul cache, the acquisition function) is untested and kept in PATHS below; every
-- feature fails soft: it logs once, returns false/nil + err and never throws into the game.
local log = require("core.log")

local M = {}
M.apiVersion = require("core.version")

-----------------------------------------------------------------------------------------------
-- untested engine names. Trim these after a live probe (see the task report).
-----------------------------------------------------------------------------------------------
local PATHS = {
    soulClasses = { "BCS_SoulDataAsset", "BCS_SoulData" },
    soulClassPath = "/Script/Bacchus.BCS_SoulDataAsset",
    soulSubsystemClass = "BCS_SoulSubsystem",
    progressClass = "BCS_PlayerProgressSubsystem",
    playerDrinker = "BCS_Drinker_Player",
    famDrinker = "BCS_Drinker_Bartender",
    enumName = "EBCS_SearchModeInteractPointID",
    enumPath = "/Script/Bacchus.EBCS_SearchModeInteractPointID",
    -- soul acquisition entry points (tried in order; a missing one is not an error)
    swallowHooks = {
        "/Script/Bacchus.BCS_SoulSubsystem:AcquireSoul",
        "/Script/Bacchus.BCS_PlayerProgressSubsystem:AcquireSoul",
        "/Script/Bacchus.BCS_PlayerProgressSubsystem:AddSoul",
        "/Script/Bacchus.BCS_PlayerProgressSubsystem:SwallowSoul",
        "/Script/Bacchus.BCS_MainGameSubsystem:AcquireSoul",
        "/Script/Bacchus.BCS_MainGameSubsystem:AddSoul",
    },
    -- save/reset persistence hooks on BCS_SoulSubsystem
    readSaveHook = "/Script/Bacchus.BCS_SoulSubsystem:ReadFromSaveData",
    writeSaveHook = "/Script/Bacchus.BCS_SoulSubsystem:WriteToSaveData",
    resetRunHook = "/Script/Bacchus.BCS_SoulSubsystem:ResetRunState",
    -- cheap polling points used when the acquisition function could not be hooked
    -- (this Start hook is registered by ensureStartHook, which also polls)
    startHook = "/Script/Bacchus.BCS_MainGameSubsystem:Start",
    pollHooks = {
        "/Script/Bacchus.BCS_PlayerProgressSubsystem:SetCurrentRoundIndex",
        "/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck",
    },
    -- BCS_PlayerProgressSubsystem:AddCoin (tested name)
    addCoinHook = "/Script/Bacchus.BCS_PlayerProgressSubsystem:AddCoin",
}

local RF_PUBLIC_STANDALONE = 3
local MAX_ERRORS = 5
local MAX_PENDING_SWALLOWS = 16

-----------------------------------------------------------------------------------------------
-- field name candidates (all untested)
-----------------------------------------------------------------------------------------------
local F_ID = { "SoulID", "SoulId", "ID", "Id", "SoulIndex" }
local F_NAME = { "SoulName", "Name", "DisplayName", "SoulDisplayName" }
local F_NAME_KEY = { "SoulNameKey", "NameTextKey", "NameKey", "SoulNameTextID", "TextID", "TextKey" }
local F_DESC = { "DescriptionMain", "SoulDescription", "Description", "Desc", "DetailText", "SoulText" }
local F_DESC_KEY = { "DescriptionMainKey", "SoulDescriptionKey", "DescriptionTextKey", "DescriptionKey", "SoulTextID", "TextID" }
local F_PRICE = { "RequiredCoin", "Price", "Cost", "SoulPrice", "Coin", "CoinCost" }
local F_SPAWN = { "FixedSpotCandidates", "SpawnPoint", "SpawnPointID", "SpawnInteractPoint", "SpawnInteractPointID",
    "SearchModeInteractPointID", "InteractPointID", "InteractPoint" }
local F_PERMANENT = { "bPermanent", "IsPermanent", "bIsPermanent", "Permanent" }
local F_NEXT_ROUND = { "bNextRoundOnly", "NextRoundOnly", "bIsNextRoundOnly", "bTemporary", "bTemporaryOnly" }
local F_ENABLED = { "bIsEnabled", "bEnabled", "bIsUnlocked" }
local F_SOUL_CACHES = { "SoulCache", "SoulDataCache", "Souls", "SoulMap", "SoulDataMap",
    "SoulItems", "AcquiredSouls", "OwnedSouls", "UnlockedSouls", "SoulList" }

local F_KEY_FLAGS = {
    Silver = { "bHasSilverKey", "HasSilverKey", "bSilverKey", "SilverKey", "bKeySilver", "KeySilver", "bHaveSilverKey" },
    Gold = { "bHasGoldKey", "HasGoldKey", "bGoldKey", "GoldKey", "bKeyGold", "KeyGold", "bHaveGoldKey" },
    GoddessFragment = { "bHasGoddessFragment", "HasGoddessFragment", "GoddessFragment",
        "bGoddessFragment", "GoddessFragmentKey", "KeyGoddessFragment", "bHaveGoddessFragment" },
}
local F_KEY_CONTAINERS = { "Keys", "KeyItems", "KeyFlags", "ItemFlags", "Items", "Inventory" }

-----------------------------------------------------------------------------------------------
-- pure helpers
-----------------------------------------------------------------------------------------------
local function isInt(v) return type(v) == "number" and v == math.floor(v) end
local function isStr(v, max) return type(v) == "string" and #v > 0 and #v <= (max or 256) end

M.MIN_CUSTOM_ID = 1000
M.MAX_CUSTOM_ID = 99999
M.DURATIONS = { permanent = true, nextRound = true }
M.SPAWN_ALIASES = {
    bar = "WallMirror",
    mirror = "WallMirror",
    wallmirror = "WallMirror",
    restroom = "ToiletMirror",
    toilet = "ToiletMirror",
    toiletmirror = "ToiletMirror",
}

-- DA_Soul_Unique_Greed_01 -> {asset=..., kind="Unique", base="Greed", tier="01", upperBase="GREED"}
function M.parseAssetName(name)
    local short = tostring(name or ""):match("([^/\\]+)$") or ""
    short = short:match("([^/\\.]+)$") or short
    short = short:gsub("%.uasset$", "")
    if short:sub(-2) == "_C" then short = short:sub(1, -3) end
    local kind, rest = short:match("^DA_Soul_(%a+)_(.+)$")
    if not kind then return { asset = short, upperBase = short:upper():gsub("[^%w]", "_") } end
    local base, tier = rest:match("^(.-)_(%d%d)$")
    if not base then base, tier = rest, nil end
    return {
        asset = short,
        kind = kind,
        base = base,
        tier = tier,
        upperBase = base:upper():gsub("[^%w]", "_"),
    }
end

-- Text key of a soul: SOULS_<KIND>_<NAME>NN_NAME / _TEXT / _010 / _020.
function M.textKeyFor(assetName, suffix)
    local p = M.parseAssetName(assetName)
    if not p.kind then return nil end
    local key = "SOULS_" .. p.kind:upper() .. "_" .. p.upperBase .. (p.tier or "")
    if suffix then key = key .. "_" .. suffix end
    return key
end

-- Stable fallback id for assets that expose no numeric id (kept out of the custom range).
function M.deriveId(assetName)
    local s = tostring(assetName or "")
    local h = 0
    for i = 1, #s do h = (h * 31 + s:byte(i)) % 900000 end
    return 100000 + h
end

function M.spawnName(spawn)
    if type(spawn) == "number" then return spawn end
    if type(spawn) ~= "string" or spawn == "" then return nil end
    local alias = M.SPAWN_ALIASES[spawn:lower():gsub("[%s_]", "")]
    if alias then return alias end
    return spawn
end

function M.durationName(d)
    if d == nil then return "permanent" end
    if type(d) ~= "string" then return nil end
    local k = d:lower():gsub("[%s_%-]", "")
    if k == "permanent" or k == "always" or k == "save" then return "permanent" end
    if k == "nextround" or k == "round" or k == "temporary" or k == "temp" then return "nextRound" end
    return nil
end

local SOUL_KEYS = { id = 1, soulId = 1, name = 1, description = 1, price = 1, spawn = 1, slots = 1, duration = 1,
    template = 1, onSwallow = 1, enabled = 1, unlocksDrink = 1, passiveEffect = 1, nextRoundEffect = 1 }
local SOUL_PATCH_KEYS = { name = 1, description = 1, price = 1, spawn = 1, slots = 1, duration = 1, enabled = 1 }

local function copyKnown(def, allowed)
    local out = {}
    for k, v in pairs(def) do if allowed[k] then out[k] = v end end
    return out
end

local function normalizeSlots(raw)
    if raw == nil then
        local s = M.spawnName("restroom")
        return s, { s }
    end
    if type(raw) == "table" then
        if #raw == 0 then return nil, nil end
        local list = {}
        for _, item in ipairs(raw) do
            local s = M.spawnName(item)
            if s == nil then return nil, nil end
            list[#list + 1] = s
        end
        return list[1], list
    end
    local s = M.spawnName(raw)
    if s == nil then return nil, nil end
    return s, { s }
end

local function normalizeEffectTable(tbl, label, allowed)
    if tbl == nil then return nil end
    if type(tbl) ~= "table" then return nil, label .. " must be an object" end
    local out = {}
    for k, v in pairs(tbl) do
        if allowed[k] then
            if type(v) ~= "number" or v ~= v then
                return nil, label .. "." .. k .. " must be a number"
            end
            out[k] = v
        end
    end
    return out
end

local PASSIVE_KEYS = { alcoholMaxBonus = 1, freeChangeCountBonus = 1, handLimitBonus = 1 }
local NEXT_ROUND_KEYS = { alcoholMaxBonus = 1, coinGainedMultiplier = 1, freeChangeCountBonus = 1, requiredAlcoholOffset = 1 }

-- Returns a clean copy with defaults, or nil, err. Pure (no engine access).
function M.normalizeSoulDef(def)
    if type(def) ~= "table" then return nil, "soul definition must be an object" end
    if not isInt(def.id) or def.id < M.MIN_CUSTOM_ID or def.id > M.MAX_CUSTOM_ID then
        return nil, string.format("id %s out of range %d..%d (ids below %d belong to the game)",
            tostring(def.id), M.MIN_CUSTOM_ID, M.MAX_CUSTOM_ID, M.MIN_CUSTOM_ID)
    end
    if def.soulId ~= nil and not isStr(def.soulId, 128) then return nil, "soulId must be a non-empty string (max 128)" end
    if not isStr(def.name, 64) then return nil, "name must be a non-empty string (max 64)" end
    if def.description ~= nil and type(def.description) ~= "string" then return nil, "description must be a string" end
    if def.price ~= nil and not (isInt(def.price) and def.price >= 0 and def.price <= 99999) then
        return nil, "price must be an integer 0..99999"
    end
    if def.template ~= nil and not (isStr(def.template, 260) or isInt(def.template)) then
        return nil, "template must be a soul id, asset name or path"
    end
    if def.onSwallow ~= nil and type(def.onSwallow) ~= "function" then return nil, "onSwallow must be a function" end
    if def.unlocksDrink ~= nil and not (isInt(def.unlocksDrink) and def.unlocksDrink > 0
            and def.unlocksDrink < math.huge) then
        return nil, "unlocksDrink must be a positive integer drink id"
    end
    if def.enabled ~= nil and type(def.enabled) ~= "boolean" then return nil, "enabled must be true/false" end
    if def.spawn ~= nil and def.slots ~= nil then
        return nil, "specify spawn or slots, not both"
    end
    local spawn, slots = normalizeSlots(def.slots ~= nil and def.slots or def.spawn)
    if spawn == nil then return nil, "spawn must be \"bar\", \"restroom\" or an EBCS_SearchModeInteractPointID name" end
    local duration = M.durationName(def.duration)
    if duration == nil then return nil, "duration must be \"permanent\" or \"nextRound\"" end
    local passiveEffect, perr = normalizeEffectTable(def.passiveEffect, "passiveEffect", PASSIVE_KEYS)
    if perr then return nil, perr end
    local nextRoundEffect, nerr = normalizeEffectTable(def.nextRoundEffect, "nextRoundEffect", NEXT_ROUND_KEYS)
    if nerr then return nil, nerr end
    local d = copyKnown(def, SOUL_KEYS)
    d.price = d.price or 50
    d.spawn = spawn
    d.slots = slots
    d.duration = duration
    d.passiveEffect = passiveEffect
    d.nextRoundEffect = nextRoundEffect
    if d.enabled == nil then d.enabled = true end
    if d.description == nil then d.description = "" end
    return d
end

function M.normalizeSoulPatch(patch)
    if type(patch) ~= "table" then return nil, "patch must be an object" end
    if patch.price ~= nil and not (isInt(patch.price) and patch.price >= 0 and patch.price <= 99999) then
        return nil, "price must be an integer 0..99999"
    end
    if patch.name ~= nil and not isStr(patch.name, 64) then return nil, "name must be a non-empty string (max 64)" end
    if patch.description ~= nil and type(patch.description) ~= "string" then return nil, "description must be a string" end
    if patch.enabled ~= nil and type(patch.enabled) ~= "boolean" then return nil, "enabled must be true/false" end
    if patch.spawn ~= nil and patch.slots ~= nil then return nil, "specify spawn or slots, not both" end
    local p = copyKnown(patch, SOUL_PATCH_KEYS)
    if next(p) == nil then
        return nil, "patch has no known fields (name, description, price, spawn, duration, enabled)"
    end
    if p.spawn ~= nil or p.slots ~= nil then
        local spawn, slots = normalizeSlots(p.slots ~= nil and p.slots or p.spawn)
        if spawn == nil then return nil, "spawn must be a number or an EBCS_SearchModeInteractPointID name" end
        p.spawn = spawn
        p.slots = slots
    end
    if p.duration ~= nil then
        p.duration = M.durationName(p.duration)
        if p.duration == nil then return nil, "duration must be \"permanent\" or \"nextRound\"" end
    end
    return p
end

-----------------------------------------------------------------------------------------------
-- shared module state
-----------------------------------------------------------------------------------------------
local S
local coinHandlers = {}
local swallowListeners = {}

local function resetState()
    S = {
        souls = {},       -- custom id -> {def, modId, modDir, obj, warned, soulId}
        patches = {},     -- full asset path -> patch fields
        swallowed = {},   -- full asset path -> true (de-duplicates hooks and polling)
        activeGrants = {}, -- soulKey (string) -> { soulId, id, duration, count, modId, mod }
        expiredNextRound = {}, -- soulKey -> true when expired before native array clears
        warned = {},      -- feature key -> true
        hooked = {},      -- hook path -> true
        startHooked = false,
        pollHooked = false,
        swallowHooked = false,
        saveHooked = false,
        coinsHooked = false,
        coinsFiring = false,
        soulLinks = {},   -- soul id -> declaration from souls.add
        retiredDrinks = {},
        drinks = {},      -- drink id -> owner and optional declaration from drinks.add
        registeringSoul = false,
        acquiringSoul = false,
        lastRoundIndex = nil,
        resetOff = nil,
        slotPatches = {},
    }
    coinHandlers = {}
    swallowListeners = {}
end
resetState()

-- Test/loader helper: forget all registrations and installed hooks.
function M._clear()
    if S.resetOff then pcall(S.resetOff) end
    resetState()
end

-----------------------------------------------------------------------------------------------
-- engine helpers (all looked up lazily so the module loads in tests)
-----------------------------------------------------------------------------------------------
local function valid(o)
    if o == nil then return false end
    local t = type(o)
    if t ~= "userdata" and t ~= "table" then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function fullName(o)
    if not valid(o) then return nil end
    local ok, n = pcall(function() return o:GetFullName() end)
    return ok and type(n) == "string" and n or nil
end

local function shortName(o)
    if not valid(o) then return nil end
    local ok, n = pcall(function() return o:GetFName():ToString() end)
    if ok and type(n) == "string" then return n end
    local f = fullName(o)
    return f and (f:match("([^/.]+)$") or f) or nil
end

local function toText(v)
    if v == nil then return nil end
    local t = type(v)
    if t == "string" then return v end
    if t == "number" or t == "boolean" then return tostring(v) end
    local ok, s = pcall(function() return v:ToString() end)
    if ok and s ~= nil then
        if type(s) == "string" then return s end
        local ok2, s2 = pcall(function() return s:ToString() end)
        if ok2 and type(s2) == "string" then return s2 end
    end
    return nil
end

local function toNumber(v)
    if type(v) == "number" then return v end
    if type(v) == "string" then return tonumber(v) end
    return nil
end

local function toBool(v)
    if type(v) == "boolean" then return v end
    if type(v) == "number" then return v ~= 0 end
    if type(v) == "string" then
        if v == "true" or v == "True" then return true end
        if v == "false" or v == "False" then return false end
    end
    return nil
end

-- Returns the first field among `names` that exists, plus its name.
local function fieldOf(obj, names)
    for _, n in ipairs(names) do
        local ok, v = pcall(function() return obj[n] end)
        if ok and v ~= nil then return v, n end
    end
    return nil, nil
end

local function fname(s)
    local f = rawget(_G, "FName")
    if type(f) == "function" then
        local ok, v = pcall(f, s)
        if ok and v ~= nil then return v end
    end
    return s
end

local function ftext(s)
    local f = rawget(_G, "FText")
    if type(f) == "function" then
        local ok, v = pcall(f, s)
        if ok and v ~= nil then return v end
    end
    return s
end

local function gameThread(fn)
    local e = rawget(_G, "ExecuteInGameThread")
    if type(e) == "function" then e(fn) else fn() end
end

local function progress()
    local f = rawget(_G, "FindFirstOf")
    if type(f) ~= "function" then return nil end
    local ok, o = pcall(f, PATHS.progressClass)
    return ok and valid(o) and o or nil
end

local function soulSubsystem()
    local f = rawget(_G, "FindFirstOf")
    if type(f) ~= "function" then return nil end
    local ok, o = pcall(f, PATHS.soulSubsystemClass)
    return ok and valid(o) and o or nil
end

local function findOf(cls)
    local f = rawget(_G, "FindFirstOf")
    if type(f) ~= "function" then return nil end
    local ok, o = pcall(f, cls)
    return ok and valid(o) and o or nil
end

local function call(o, method, ...)
    if not valid(o) then return false, "invalid object" end
    local fn = nil
    pcall(function() fn = o[method] end)
    if type(fn) ~= "function" then return false, "no " .. method end
    local ok, res = pcall(fn, o, ...)
    if not ok then return false, res end
    if res == false then return false, "returned false" end
    return true, res
end

local function warnOnce(key, fmt, ...)
    if S.warned[key] then return end
    S.warned[key] = true
    log.warn("[souls] " .. fmt, ...)
end

-----------------------------------------------------------------------------------------------
-- enum helpers (EBCS_SearchModeInteractPointID)
-----------------------------------------------------------------------------------------------
local FALLBACK_SLOTS = {
    WallMirror = 3,
    ToiletMirror = 6,
}

local function enumTable()
    local g = rawget(_G, "GetEnum")
    if type(g) == "function" then
        local info = debug and debug.getinfo and debug.getinfo(g, "S")
        if not info or info.what ~= "C" then
            local ok, t = pcall(g, PATHS.enumName)
            if ok and type(t) == "table" then return t end
        end
    end
    return FALLBACK_SLOTS
end

local function enumNameFor(value)
    local n = toNumber(value)
    if n == nil then return toText(value) end
    local e = enumTable()
    if type(e) == "table" then
        for k, v in pairs(e) do
            if type(k) == "string" and toNumber(v) == n then return k end
        end
    end
    return nil
end

local function enumValueFor(name)
    if type(name) == "number" then return name end
    if type(name) ~= "string" or name == "" then return nil end
    local num = tonumber(name)
    if num then return num end
    local e = enumTable()
    if type(e) == "table" then
        for k, v in pairs(e) do
            if type(k) == "string" and k:lower() == name:lower() then return toNumber(v) end
        end
    end
    return nil
end

-----------------------------------------------------------------------------------------------
-- souls: discovery and info
-----------------------------------------------------------------------------------------------
local function allSouls()
    local out = {}
    local fa = rawget(_G, "FindAllOf")
    if type(fa) ~= "function" then return out end
    for _, cls in ipairs(PATHS.soulClasses) do
        local ok, list = pcall(fa, cls)
        if ok and type(list) == "table" and #list > 0 then
            for _, o in ipairs(list) do if valid(o) then out[#out + 1] = o end end
            break
        end
    end
    if #out == 0 then return out end
    local filtered = {}
    for _, o in ipairs(out) do
        local n = fullName(o) or ""
        if n:find("DA_Soul_", 1, true) or n:find("PNDM_Soul_",1, true) then
            local enabled = true
            pcall(function() if o.bIsEnabled == false then enabled = false end end)
            if enabled or n:find("DA_Soul_", 1, true) then filtered[#filtered + 1] = o end
        end
    end
    return filtered
end

local function soulInfo(obj, textFn)
    local name = fullName(obj)
    if not name then return nil end
    if not (name:find("DA_Soul_", 1, true) or name:find("PNDM_Soul_", 1, true)) then return nil end
    local short = shortName(obj)
    local asset = M.parseAssetName(short or name)
    local read = {}
    local rawId = fieldOf(obj, F_ID)
    local soulIdStr = toText(rawId)
    local id = toNumber(rawId)
    if id == nil then
        local cloneId = (short or name):match("PNDM_Soul_(%d+)")
        if cloneId then id = tonumber(cloneId) end
    end
    if id == nil and soulIdStr then
        local cloneId = soulIdStr:match("PNDM_Soul_(%d+)")
        if cloneId then id = tonumber(cloneId) end
    end
    if id == nil then
        id = M.deriveId(asset.asset)
        read.derivedId = true
    end

    local nameVal, nameProp = fieldOf(obj, F_NAME)
    local display = toText(nameVal)
    if display == nil or display == "" then display = asset.base or asset.asset end
    local nameKey, nameKeyProp = fieldOf(obj, F_NAME_KEY)
    nameKey = toText(nameKey)
    local textKeys = {
        name = nameKey or M.textKeyFor(asset.asset, "NAME"),
        text = toText((fieldOf(obj, F_DESC_KEY))) or M.textKeyFor(asset.asset, "TEXT"),
        rank1 = M.textKeyFor(asset.asset, "010"),
        rank2 = M.textKeyFor(asset.asset, "020"),
    }

    local descVal = fieldOf(obj, F_DESC)
    local description = toText(descVal)
    local descKey = toText(select(1, fieldOf(obj, F_DESC_KEY)))
    if (description == nil or description == "") and descKey then description = descKey end

    local price = toNumber((fieldOf(obj, F_PRICE)))
    local spawnRaw, spawnProp = fieldOf(obj, F_SPAWN)
    local spawn, spawnValue, slots
    if spawnRaw ~= nil then
        local okArr, arrNum = pcall(function() return spawnRaw:GetArrayNum() end)
        if okArr and type(arrNum) == "number" then
            slots = {}
            for i = 1, arrNum do
                local okE, el = pcall(function() return spawnRaw[i] end)
                if okE and el ~= nil then
                    local n = toNumber(el)
                    local sname = n ~= nil and (enumNameFor(n) or n) or toText(el)
                    if sname ~= nil then slots[#slots + 1] = sname end
                    if i == 1 then
                        spawnValue = n
                        spawn = sname
                    end
                end
            end
        else
            local n = toNumber(spawnRaw)
            if n ~= nil then
                spawnValue = n
                spawn = enumNameFor(n) or n
            else
                spawn = toText(spawnRaw)
            end
            if spawn ~= nil then slots = { spawn } end
        end
    end

    local perm = toBool((fieldOf(obj, F_PERMANENT)))
    local nextOnly = toBool((fieldOf(obj, F_NEXT_ROUND)))
    local duration
    if perm ~= nil then duration = perm and "permanent" or "nextRound"
    elseif nextOnly ~= nil then duration = nextOnly and "nextRound" or "permanent"
    elseif S.souls[id] then duration = S.souls[id].def.duration
    else duration = "unknown" end

    local enabled = toBool((fieldOf(obj, F_ENABLED)))
    local custom = name:find("PNDM_Soul_", 1, true) ~= nil or S.souls[id] ~= nil

    -- Optional text-table lookup from api/text.lua ; harmless when absent.
    if type(textFn) == "function" then
        local function localize(v)
            if type(v) ~= "string" or not v:match("^[%u%d_]+$") then return v end
            local ok, t = pcall(textFn, v)
            if ok and type(t) == "string" and t ~= "" and t ~= v then return t end
            return v
        end
        if display and display:match("^[%u%d_]+$") then display = localize(display) end
        if description and description:match("^[%u%d_]+$") then description = localize(description) end
    end

    return {
        id = id,
        soulId = soulIdStr or (S.souls[id] and S.souls[id].soulId) or short or asset.asset,
        asset = asset.asset,
        kind = asset.kind,
        tier = asset.tier,
        name = display,
        description = description or "",
        price = price,
        spawn = spawn,
        spawnValue = spawnValue,
        spawnProp = spawnProp,
        slots = slots or (spawn and { spawn } or {}),
        duration = duration,
        enabled = enabled,
        path = name,
        custom = custom,
        loaded = true,
        textKeys = textKeys,
        nameProp = nameProp,
        nameKeyProp = nameKeyProp,
        derivedId = read.derivedId or nil,
        object = obj,
    }
end

local function entryMatches(entry, ref)
    if type(ref) == "number" then return entry.def.id == ref end
    if type(ref) ~= "string" then return false end
    local r = ref:lower()
    if tostring(entry.def.id) == r then return true end
    local path = "PNDM_Soul_" .. entry.def.id
    return r == entry.def.name:lower() or r == path:lower()
end

local function customEntryFor(ref)
    if type(ref) == "number" then return S.souls[ref] end
    if type(ref) == "string" then
        for _, entry in pairs(S.souls) do
            if entryMatches(entry, ref) then return entry end
        end
    end
    return nil
end

local function customInfo(entry)
    local d = entry.def
    return {
        id = d.id,
        soulId = entry.soulId or d.soulId or ("PNDM_Soul_" .. d.id),
        asset = "PNDM_Soul_" .. d.id,
        kind = "Custom",
        name = d.name,
        description = d.description or "",
        price = d.price,
        spawn = d.spawn,
        spawnValue = type(d.spawn) == "number" and d.spawn or enumValueFor(d.spawn),
        slots = d.slots or { d.spawn },
        duration = d.duration,
        enabled = d.enabled,
        path = valid(entry.obj) and fullName(entry.obj) or ("PNDM_Soul_" .. d.id),
        custom = true,
        loaded = valid(entry.obj),
        textKeys = {
            name = M.textKeyFor("DA_Soul_Special_" .. d.id, "NAME"),
            text = M.textKeyFor("DA_Soul_Special_" .. d.id, "TEXT"),
        },
        object = entry.obj,
    }
end

-- Object, custom definition or nil.
function M.resolveSoul(ref)
    if valid(ref) then
        local n = fullName(ref) or ""
        if n:find("DA_Soul_", 1, true) or n:find("PNDM_Soul_", 1, true) then return ref end
        return nil
    end
    local all = allSouls()
    if type(ref) == "number" then
        for _, o in ipairs(all) do
            local info = soulInfo(o)
            if info and info.id == ref then return o end
        end
        return nil
    end
    if type(ref) ~= "string" or ref == "" then return nil end

    local sf = rawget(_G, "StaticFindObject")
    if type(sf) == "function" then
        local ok, o = pcall(sf, ref)
        if ok and valid(o) then
            local n = fullName(o) or ""
            if n:find("DA_Soul_", 1, true) or n:find("PNDM_Soul_", 1, true) then return o end
        end
    end

    local want = ref:lower()
    local suffix
    for _, o in ipairs(all) do
        local info = soulInfo(o)
        if info then
            local n = info.path or ""
            local sn = shortName(o) or ""
            if n == ref or sn == ref or sn:lower() == want then return o end
            if info.soulId and tostring(info.soulId):lower() == want then return o end
            if info.asset and info.asset:lower() == want then return o end
            if info.name and tostring(info.name):lower() == want then return o end
            if sn ~= "" and sn:lower():sub(-#want) == want then suffix = suffix or o end
            if n ~= "" and n:lower():sub(-#want) == want then suffix = suffix or o end
        end
    end
    return suffix
end

-- Public info lookup (used by Mod.game.souls.get/list).
function M.soulInfo(obj, textFn) return soulInfo(obj, textFn) end
M.customInfo = customInfo
M.entryMatches = entryMatches

-----------------------------------------------------------------------------------------------
-- souls: field writing
-----------------------------------------------------------------------------------------------
local function applySoulFields(obj, fields, entry, write)
    write = write or function(field, value) obj[field] = value end
    local applied, errors = {}, {}
    local function setField(list, value, label)
        local existing, prop = fieldOf(obj, list)
        if existing == nil and prop == nil then
            errors[#errors + 1] = label .. ": no known field"
            return false
        end
        local ok = ownership.run(function() return write(prop, value) end)
        if not ok then errors[#errors + 1] = label .. ": could not write " .. tostring(prop) end
        if ok then applied[#applied + 1] = label end
        return ok
    end

    if fields.price ~= nil then setField(F_PRICE, fields.price, "price") end

    local textKeys = {}
    if fields.name ~= nil then
        local existing, prop = fieldOf(obj, F_NAME)
        if existing ~= nil or prop ~= nil then
            if ownership.run(function() return write(prop, ftext(fields.name)) end) then applied[#applied + 1] = "name"
            else errors[#errors + 1] = "name: could not write " .. tostring(prop) end
        else
            local key = M.textKeyFor("DA_Soul_Special_" .. tostring(entry and entry.def.id or "MOD"), "NAME")
            if setField(F_NAME_KEY, fname(key), "name") then textKeys.name = key end
        end
    end
    if fields.description ~= nil then
        local existing, prop = fieldOf(obj, F_DESC)
        if existing ~= nil or prop ~= nil then
            if ownership.run(function() return write(prop, ftext(fields.description)) end) then applied[#applied + 1] = "description"
            else errors[#errors + 1] = "description: could not write " .. tostring(prop) end
        else
            local key = M.textKeyFor("DA_Soul_Special_" .. tostring(entry and entry.def.id or "MOD"), "TEXT")
            if setField(F_DESC_KEY, fname(key), "description") then textKeys.description = key end
        end
    end

    if fields.spawn ~= nil or fields.slots ~= nil then
        local slotList = fields.slots or { fields.spawn }
        local resolved = {}
        local badSlot = nil
        for _, s in ipairs(slotList) do
            local val = type(s) == "number" and s or enumValueFor(s)
            if val == nil then badSlot = s; break end
            resolved[#resolved + 1] = val
        end
        if badSlot ~= nil then
            errors[#errors + 1] = "spawn: cannot resolve '" .. tostring(badSlot) .. "' to an enum value"
        elseif #resolved > 0 then
            local existing, prop = fieldOf(obj, F_SPAWN)
            if prop == "FixedSpotCandidates" and existing ~= nil then
                local okArr = pcall(function()
                    if type(existing.Empty) == "function" then existing:Empty() end
                    for _, val in ipairs(resolved) do existing:Add(val) end
                end)
                if okArr then applied[#applied + 1] = "spawn"
                else errors[#errors + 1] = "spawn: could not write FixedSpotCandidates" end
            else
                setField(F_SPAWN, resolved[1], "spawn")
            end
        end
    end

    if fields.duration ~= nil then
        local perm = fields.duration == "permanent"
        local function trySet(list, value)
            local existing, prop = fieldOf(obj, list)
            if prop == nil then return false end
            return ownership.run(function() return write(prop, value) end)
        end
        local okPerm = trySet(F_PERMANENT, perm)
        local okNext = trySet(F_NEXT_ROUND, not perm)
        if okPerm or okNext then applied[#applied + 1] = "duration"
        elseif entry == nil and not soulSubsystem() then
            errors[#errors + 1] = "duration: no bPermanent/bNextRoundOnly field"
        else
            applied[#applied + 1] = "duration"
        end
    end

    if fields.passiveEffect ~= nil then
        local pe = nil
        pcall(function() pe = obj.PassiveEffect end)
        if pe ~= nil then
            local map = {
                alcoholMaxBonus = "AlcoholMaxBonus",
                freeChangeCountBonus = "FreeChangeCountBonus",
                handLimitBonus = "HandLimitBonus",
            }
            for k, prop in pairs(map) do
                if fields.passiveEffect[k] ~= nil then pcall(function() pe[prop] = fields.passiveEffect[k] end) end
            end
            applied[#applied + 1] = "passiveEffect"
        end
    end

    if fields.nextRoundEffect ~= nil then
        local ne = nil
        pcall(function() ne = obj.NextRoundEffect end)
        if ne ~= nil then
            local map = {
                alcoholMaxBonus = "AlcoholMaxBonus",
                coinGainedMultiplier = "CoinGainedMultiplier",
                freeChangeCountBonus = "FreeChangeCountBonus",
                requiredAlcoholOffset = "RequiredAlcoholOffset",
            }
            for k, prop in pairs(map) do
                if fields.nextRoundEffect[k] ~= nil then pcall(function() ne[prop] = fields.nextRoundEffect[k] end) end
            end
            applied[#applied + 1] = "nextRoundEffect"
        end
    end

    if fields.enabled ~= nil then setField(F_ENABLED, fields.enabled, "enabled") end
    return applied, errors, textKeys
end

local function publishCustomText(entry, textKeys)
    local Mod = entry and entry.Mod
    local t = type(Mod) == "table" and Mod.text or nil
    if type(t) ~= "table" or type(t.add) ~= "function" then return false end
    local d = entry.def
    local ok = false
    if textKeys.name then ok = pcall(t.add, "Bar_Souls", textKeys.name, { en = d.name }) or ok end
    if textKeys.description then ok = pcall(t.add, "Bar_Souls", textKeys.description, { en = d.description }) or ok end
    return ok
end

local function registerSoulInProgress(entry, obj)
    local registered, addError = false, nil
    local ss = soulSubsystem()
    if ss then
        local okC, cache = pcall(function() return ss.SoulCache end)
        if okC and cache ~= nil then
            local key = fname(entry.soulId or ("PNDM_Soul_" .. entry.def.id))
            local okAdd, err = pcall(function() cache:Add(key, obj) end)
            if okAdd then
                local okFind, found = pcall(function() return cache:Find(key) end)
                if okFind and found ~= nil then registered = true else addError = "SoulCache did not keep the entry" end
            else
                addError = tostring(err)
            end
        end
    end
    local pp = progress()
    if not pp then return registered end
    if not registered then
        for _, prop in ipairs(F_SOUL_CACHES) do
            local okC, container = pcall(function() return pp[prop] end)
            if okC and container ~= nil then
                -- TMap has Find(id); TArray/TSet do not. That keeps Add(id, obj) and Add(obj) apart.
                local okFind = pcall(function() return container:Find(entry.def.id) end)
                local okAdd
                if okFind then okAdd = pcall(function() container:Add(entry.def.id, obj) end)
                else okAdd = pcall(function() container:Add(obj) end) end
                if okAdd then registered = true; break end
            end
        end
    end
    if not registered then
        for _, meth in ipairs({ "AddSoul", "UnlockSoul", "AddSoulData", "RegisterSoul" }) do
            local fn
            pcall(function() fn = pp[meth] end)
            if type(fn) == "function" then
                if pcall(fn, pp, obj) or pcall(fn, pp, entry.def.id, obj) then registered = true; break end
            end
        end
    end
    return registered, addError
end

local function realizeSoul(id, entry)
    if valid(entry.obj) then
        if not entry.registered then
                local okR, registered = pcall(registerSoulInProgress, entry, entry.obj)
            if okR and registered then entry.registered = true else entry.registerError = not okR and tostring(registered) or nil end
        end
        return true
    end
    local ss = soulSubsystem()
    local pp = progress()
    if not ss and not pp then return false, "game not ready" end
    local template
    if entry.def.template ~= nil then template = M.resolveSoul(entry.def.template) end
    if not template then template = allSouls()[1] end
    if not template then return false, "no soul asset to clone" end
    local sf = rawget(_G, "StaticFindObject")
    local sco = rawget(_G, "StaticConstructObject")
    if type(sf) ~= "function" or type(sco) ~= "function" then return false, "StaticConstructObject unavailable" end
    local cls = select(2, pcall(sf, PATHS.soulClassPath))
    if not valid(cls) then return false, "soul class not loaded" end
        local ok, err = pcall(function()
        local outer = template:GetOuter()
        local obj = sco(cls, outer, fname("PNDM_Soul_" .. id), RF_PUBLIC_STANDALONE, 0, false, false, template)
        if not valid(obj) then error("StaticConstructObject returned nothing") end
        local existingId, idProp = fieldOf(obj, F_ID)
        if idProp ~= nil then
            local useName = ss ~= nil or (existingId ~= nil and type(existingId) ~= "number")
            local idVal = useName and fname(entry.soulId or ("PNDM_Soul_" .. id)) or id
            pcall(function() obj[idProp] = idVal end)
        end
        local applied, errors, textKeys = applySoulFields(obj, entry.def, entry)
        entry.obj = obj
        entry.applied, entry.errors = applied, errors
        if #errors > 0 then
            for _, e in ipairs(errors) do log.warn("[souls] %s: %s", tostring(entry.def.name), e) end
        end
        publishCustomText(entry, textKeys)
        S.registeringSoul = true
        local okRegister, registered, addError = pcall(registerSoulInProgress, entry, obj)
        S.registeringSoul = false
        entry.registered = okRegister and registered or false
        if not okRegister or not registered then
            local detail = not okRegister and tostring(registered) or tostring(addError)
            if ss then
                local okC, cache = pcall(function() return ss.SoulCache end)
                if not okC or cache == nil then
                    warnOnce("soul-cache", "no soul cache found on %s; the custom soul exists but may not be offered", PATHS.soulSubsystemClass)
                else
                    warnOnce("soul-cache-add", "could not register custom soul in %s.SoulCache: %s", PATHS.soulSubsystemClass, detail ~= "nil" and detail or "unknown error")
                end
            end
        end
    end)
    if not ok then return false, tostring(err) end
    return true
end

local soulPatchSlots, soulDefinitionSlots = {}, {}
local function applySoulPatch(obj, entry)
    local ok, raw = pcall(function() return obj:GetAddress() end)
    local address = ok and raw or obj
    local slots = soulPatchSlots[address] or {}
    soulPatchSlots[address] = slots
    return applySoulFields(obj, entry.fields, nil, function(field, value)
        local function set(v)
            if not valid(obj) then return true end
            obj[field] = v
            if (type(v) == "number" or type(v) == "boolean") and obj[field] ~= v then
                return false, field .. " read-back differs"
            end
        end
        entry.applied[address] = entry.applied[address] or {}
        if entry.applied[address][field] then return set(value) end
        entry.applied[address][field] = true
        return ownership.patch(entry.undo, slots, field, function() return obj[field] end, set, value)
    end)
end

local function realizeAll()
    local anyFail = false
    for id, entry in pairs(S.souls) do
        local ok, err = realizeSoul(id, entry)
        if not ok then
            anyFail = true
            if not entry.warned then
                entry.warned = true
                log.warn("[souls] custom soul %s not ready: %s", tostring(id), tostring(err))
            end
        end
    end
    for path, patch in pairs(S.patches) do
        local obj = M.resolveSoul(path)
        if patch.retry ~= false and valid(obj) then
            local _, errors = applySoulPatch(obj, patch)
            if #errors > 0 then log.warn("[souls] patch %s: %s", path, table.concat(errors, "; ")) end
        end
    end
    return not anyFail
end

local function scheduleRealize()
    gameThread(function()
        local ok, err = pcall(realizeAll)
        if not ok then log.warn("[souls] realize failed: %s", tostring(err)) end
    end)
end

local function tryHook(path, pre, post)
    if S.hooked[path] then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return false end
    local ok = pcall(reg, path, pre or function() end, post)
    if ok then S.hooked[path] = true end
    return ok
end

local function eachDrinkLink(fn)
    for _, link in pairs(S.soulLinks) do fn(link) end
    for _, drink in pairs(S.drinks) do
        if drink.soulId then fn(drink) end
    end
end

local function flushDrinkLinks(checkReferences)
    local attempted = {}
    eachDrinkLink(function(link)
        if link.mod.enabled == false then return end
        local soulId, drinkId = link.soulId, link.drinkId
        local drink, soul = S.drinks[drinkId], S.souls[soulId]
        if S.retiredDrinks[drinkId] or (drink and drink.mod.enabled == false)
            or (soul and soul.mod.enabled == false) then return end
        local api = drink and drink.api or link.api
        if checkReferences then
            local ok, info = pcall(api.get, drinkId)
            if not drink and (not ok or not info) then
                warnOnce("missing-drink:" .. drinkId, "soul %d links to missing drink %d", soulId, drinkId)
            end
            if not S.souls[soulId] and not M.resolveSoul(soulId) then
                warnOnce("missing-soul:" .. soulId, "drink %d links to missing soul %d", drinkId, soulId)
            end
        end
        if not link.pending then return end
        if soul and (soul.def.enabled == false or soul.def.duration ~= "permanent") then
            link.pending = nil
            return
        end
        if attempted[drinkId] == nil then
            local ok, unlocked, err = pcall(api.unlock, drinkId)
            attempted[drinkId] = ok and unlocked == true
            if not attempted[drinkId] then
                warnOnce("drink-unlock:" .. drinkId, "drink %d unlock deferred: %s", drinkId,
                    tostring(ok and err or unlocked))
            end
        end
        if attempted[drinkId] then link.pending = nil end
    end)
end

local ensureSaveHooks -- assigned below
local function ensureStartHook()
    if ensureSaveHooks then ensureSaveHooks() end
    if S.startHooked then return end
    S.startHooked = true
    local ok = tryHook(PATHS.startHook, nil, function()
        gameThread(function()
            pcall(realizeAll)
            pcall(flushDrinkLinks, true)
            if pollSwallowed then pcall(pollSwallowed, "poll") end
        end)
    end)
    if not ok then S.startHooked = false end
end

-----------------------------------------------------------------------------------------------
-- swallow notifications
-----------------------------------------------------------------------------------------------
local pollSwallowed -- assigned below; ensureStartHook polls through it
local function containerEach(container, fn)
    if container == nil then return false end
    local okN, n = pcall(function() return container:GetArrayNum() end)
    if okN and type(n) == "number" and n > 0 then
        local got = false
        for i = 1, n do
            local okE, e = pcall(function() return container[i] end)
            if okE and e ~= nil then fn(e); got = true end
        end
        if got then return true end
    end
    local okF = pcall(function()
        container:ForEach(function(a, b)
            local v = b
            if v == nil then v = a end
            if not valid(v) then pcall(function() v = v:get() end) end
            fn(v)
        end)
    end)
    return okF
end

-- Returns (soul objects, readable?). readable is false when no known soul container exists.
local function ownedSouls()
    local out, seen, readable = {}, {}, false
    local ss = soulSubsystem()
    if ss then
        local okA, counts = pcall(function() return ss.AcquiredSoulCounts end)
        if okA and counts ~= nil then
            readable = true
            pcall(function()
                counts:ForEach(function(k, v)
                    local key = k
                    local val = v
                    pcall(function() key = k:get() end)
                    pcall(function() val = v:get() end)
                    local cnt = toNumber(val) or 0
                    if cnt > 0 then
                        local idStr = toText(key)
                        if idStr then
                            local o = M.resolveSoul(idStr)
                            if valid(o) then
                                local n = fullName(o)
                                if n and not seen[n] then seen[n] = true; out[#out + 1] = o end
                            end
                        end
                    end
                end)
            end)
        end
        local okP, pending = pcall(function() return ss.PendingNextRoundSoulIDs end)
        if okP and pending ~= nil then
            readable = true
            containerEach(pending, function(el)
                local idStr = toText(el)
                if idStr then
                    local o = M.resolveSoul(idStr)
                    if valid(o) then
                        local n = fullName(o)
                        if n and not seen[n] then seen[n] = true; out[#out + 1] = o end
                    end
                end
            end)
        end
    end
    local pp = progress()
    if not pp then return out, readable end
    for _, prop in ipairs(F_SOUL_CACHES) do
        local okC, container = pcall(function() return pp[prop] end)
        if okC and container ~= nil then
            readable = true
            containerEach(container, function(o)
                if valid(o) then
                    local n = fullName(o)
                    if n and not seen[n] then seen[n] = true; out[#out + 1] = o end
                end
            end)
        end
    end
    return out, readable
end

local function fireSwallow(info, source)
    if not info then return end
    local ctx = {
        soul = info, id = info.id, name = info.name, path = info.path,
        price = info.price, spawn = info.spawn, duration = info.duration,
        source = source or "unknown", object = info.object,
    }
    local snapshot = { table.unpack(swallowListeners) }
    for _, l in ipairs(snapshot) do
        if l.alive() and (l.match == nil or l.match == info.id or l.match == info.path) then
            local ok, err = pcall(l.fn, ctx)
            if not ok then
                l.errors = (l.errors or 0) + 1
                if l.errors <= MAX_ERRORS then
                    log.modError(l.modId, "souls onSwallow(%s) failed: %s", tostring(info.name), tostring(err))
                end
            end
        end
    end
end

pollSwallowed = function(source)
    local owned, readable = ownedSouls()
    if not readable then return end
    local present = {}
    for _, o in ipairs(owned) do
        local n = fullName(o)
        if n then present[n] = true end
        local info = soulInfo(o)
        if info and info.custom and not S.swallowed[info.path] then
            S.swallowed[info.path] = true
            fireSwallow(info, source or "poll")
        end
    end
    -- a soul that is no longer owned belongs to an earlier run: let it fire again next time
    for path in pairs(S.swallowed) do
        if not present[path] then S.swallowed[path] = nil end
    end
end

-- Internal (tests): run the poll once without a game event.
function M._pollSwallowed(source) return pollSwallowed(source) end

local function unlockOnSwallow(info)
    local entry = S.souls[info.id]
    if entry and (entry.def.enabled == false or entry.mod.enabled == false) then return end
    local matched = false
    eachDrinkLink(function(link)
        if link.soulId ~= info.id or link.mod.enabled == false then return end
        local drink = S.drinks[link.drinkId]
        if S.retiredDrinks[link.drinkId] or (drink and drink.mod.enabled == false) then return end
        if info.duration ~= "permanent" or (entry and entry.def.duration ~= "permanent") then
            warnOnce("drink-duration:" .. info.id,
                "soul %d drink unlock requires a permanent soul with a readable duration", info.id)
            return
        end
        link.pending = true
        matched = true
    end)
    if matched then flushDrinkLinks(false) end
end

local function persistModGrants(mod)
    local Mod = type(mod) == "table" and mod._Mod or nil
    if type(Mod) ~= "table" or type(Mod.data) ~= "table" or type(Mod.data.set) ~= "function" then return end
    local list = {}
    for _, g in pairs(S.activeGrants) do
        if g.modId == mod.id then
            list[#list + 1] = { id = g.id, soulId = g.soulId, duration = g.duration, count = g.count or 1 }
        end
    end
    pcall(Mod.data.set, "_pndm_souls_grants", #list > 0 and list or nil)
end

local function persistAllModGrants()
    local seen = {}
    for _, entry in pairs(S.souls) do
        if entry.mod and not seen[entry.mod.id] then
            seen[entry.mod.id] = true
            persistModGrants(entry.mod)
        end
    end
    for _, g in pairs(S.activeGrants) do
        if g.mod and not seen[g.mod.id] then
            seen[g.mod.id] = true
            persistModGrants(g.mod)
        end
    end
end

local function recordGrant(info, duration, mod)
    if not info then return end
    local soulKey = tostring(info.soulId or ("PNDM_Soul_" .. tostring(info.id)))
    S.expiredNextRound[soulKey] = nil
    local prev = S.activeGrants[soulKey]
    local count = (prev and prev.count or 0) + 1
    S.activeGrants[soulKey] = {
        soulId = soulKey,
        id = info.id,
        duration = duration or info.duration or "permanent",
        count = count,
        modId = mod and mod.id or (prev and prev.modId),
        mod = mod or (prev and prev.mod),
    }
    if mod then persistModGrants(mod) end
end

local function expireNextRoundGrants()
    local expired = {}
    local ss = soulSubsystem()
    for soulKey, g in pairs(S.activeGrants) do
        if g.duration == "nextRound" then
            expired[#expired + 1] = soulKey
            S.expiredNextRound[soulKey] = true
            local entry = S.souls[g.id]
            local path = entry and valid(entry.obj) and fullName(entry.obj) or ("PNDM_Soul_" .. tostring(g.id))
            S.swallowed[path] = nil
            if ss then
                pcall(function()
                    local pending = ss.PendingNextRoundSoulIDs
                    if pending and type(pending.GetArrayNum) == "function" then
                        for i = pending:GetArrayNum(), 1, -1 do
                            if toText(pending[i]) == soulKey then
                                if type(pending.RemoveAt) == "function" then
                                    pending:RemoveAt(i - 1)
                                else
                                    pending[i] = fname("None")
                                end
                            end
                        end
                    end
                end)
            end
        end
    end
    for _, k in ipairs(expired) do S.activeGrants[k] = nil end
    if #expired > 0 then persistAllModGrants() end
    return #expired
end

function M._expireNextRound()
    return expireNextRoundGrants()
end

local function clearAllGrants()
    S.activeGrants = {}
    S.swallowed = {}
    persistAllModGrants()
end

local function infoFromParam(v)
    if v == nil then return nil end
    local ok, got = pcall(function() return v:get() end)
    if ok and got ~= nil then v = got end
    if type(v) == "table" or type(v) == "userdata" then
        if not valid(v) then pcall(function() v = v:get() end) end
        local info = soulInfo(v)
        if info then return info end
    end
    local idStr = toText(v)
    if idStr and idStr ~= "" then
        for _, entry in pairs(S.souls) do
            local sid = entry.soulId or ("PNDM_Soul_" .. entry.def.id)
            if sid == idStr then
                return valid(entry.obj) and soulInfo(entry.obj) or customInfo(entry)
            end
        end
        local ss = soulSubsystem()
        if ss then
            local okF, obj = pcall(function() return ss:FindSoulByID(fname(idStr)) end)
            if okF and valid(obj) then return soulInfo(obj) end
        end
        local resolved = M.resolveSoul(idStr)
        if valid(resolved) then return soulInfo(resolved) end
    end
    return nil
end

local function syncGrantsFromSubsystem()
    local ss = soulSubsystem()
    if not ss then return end
    pcall(function()
        local counts = ss.AcquiredSoulCounts
        if counts ~= nil then
            counts:ForEach(function(k, v)
                local key, val = k, v
                pcall(function() key = k:get() end)
                pcall(function() val = v:get() end)
                local cnt = toNumber(val) or 0
                local idStr = toText(key)
                if cnt > 0 and idStr then
                    local info = infoFromParam(idStr)
                    if info then
                        S.swallowed[info.path] = true
                        local entry = S.souls[info.id]
                        S.activeGrants[idStr] = {
                            soulId = idStr,
                            id = info.id,
                            duration = "permanent",
                            count = cnt,
                            modId = entry and entry.modId,
                            mod = entry and entry.mod,
                        }
                    end
                end
            end)
        end
    end)
    pcall(function()
        local pending = ss.PendingNextRoundSoulIDs
        if pending ~= nil then
            containerEach(pending, function(el)
                local idStr = toText(el)
                if idStr and idStr ~= "None" and not S.expiredNextRound[idStr] then
                    local info = infoFromParam(idStr)
                    if info then
                        S.swallowed[info.path] = true
                        local entry = S.souls[info.id]
                        S.activeGrants[idStr] = {
                            soulId = idStr,
                            id = info.id,
                            duration = "nextRound",
                            count = 1,
                            modId = entry and entry.modId,
                            mod = entry and entry.mod,
                        }
                    end
                end
            end)
        end
    end)
end

local function applyGrantsToSubsystem()
    local ss = soulSubsystem()
    if not ss then return end
    for soulKey, g in pairs(S.activeGrants) do
        if g.duration == "permanent" then
            pcall(function()
                local cur = ss:GetSoulAcquiredCount(fname(soulKey))
                if (toNumber(cur) or 0) < (g.count or 1) then
                    if type(ss.DebugSetSoulAcquiredCount) == "function" then
                        ss:DebugSetSoulAcquiredCount(fname(soulKey), g.count or 1)
                    elseif ss.AcquiredSoulCounts and type(ss.AcquiredSoulCounts.Add) == "function" then
                        ss.AcquiredSoulCounts:Add(fname(soulKey), g.count or 1)
                    end
                end
            end)
        elseif g.duration == "nextRound" then
            pcall(function()
                local pending = ss.PendingNextRoundSoulIDs
                if pending ~= nil then
                    local found = false
                    containerEach(pending, function(el)
                        if toText(el) == soulKey then found = true end
                    end)
                    if not found and type(pending.Add) == "function" then
                        pending:Add(fname(soulKey))
                    end
                end
            end)
        end
    end
end

ensureSaveHooks = function()
    if S.saveHooked then return end
    S.saveHooked = true
    tryHook(PATHS.readSaveHook, function()
        pcall(realizeAll)
    end, function()
        gameThread(function()
            pcall(realizeAll)
            pcall(syncGrantsFromSubsystem)
            pcall(applyGrantsToSubsystem)
            pcall(flushDrinkLinks, false)
        end)
    end)
    tryHook(PATHS.writeSaveHook, function()
        pcall(applyGrantsToSubsystem)
    end, function()
        pcall(persistAllModGrants)
    end)
    tryHook(PATHS.resetRunHook, nil, function()
        pcall(clearAllGrants)
    end)
end

local function ensureSwallowWatch()
    ensureStartHook()
    ensureSaveHooks()
    if S.swallowHooked then return true end
    local any = false
    for _, path in ipairs(PATHS.swallowHooks) do
        local acquisitions = {}
        if tryHook(path, function(...)
            local capture = not S.registeringSoul
            if capture then
                local ctx = select(-1, nil, ...)
                local ok, isPre = pcall(function() return ctx:isPre() end)
                if ok and not isPre then capture = false end
            end
            -- Post callbacks may lack readable parameters, so retain the pre-call scalar values.
            if #acquisitions == MAX_PENDING_SWALLOWS then table.remove(acquisitions, 1) end
            acquisitions[#acquisitions + 1] = false
            for i = 1, select("#", ...) do
                local v = select(i, ...)
                local info = infoFromParam(v)
                if info then
                    if capture then
                        acquisitions[#acquisitions] = info
                    end
                    if not S.acquiringSoul then
                        S.swallowed[info.path] = true
                        fireSwallow(info, "hook")
                    end
                    break
                end
            end
        end, function(...)
            local info = table.remove(acquisitions)
            if not info then return end
            local ctx = select(-1, nil, ...)
            local ok, result = pcall(function() return ctx:getReturn() end)
            if not ok or result ~= false then
                local entry = S.souls[info.id]
                local dur = (entry and entry.def.duration) or info.duration or "permanent"
                recordGrant(info, dur, entry and entry.mod)
                if S.hasDrinkDeclarations then pcall(unlockOnSwallow, info) end
            end
        end) then any = true end
    end
    if not any then
        warnOnce("swallow-hook", "soul acquisition function not found; onSwallow uses polling (see the task report)")
    else
        S.swallowHooked = true
    end
    if not S.pollHooked then
        local polled = false
        for _, path in ipairs(PATHS.pollHooks) do
            if tryHook(path, nil, function()
                gameThread(function()
                    local pp = progress()
                    if pp then
                        local okR, r = pcall(function() return pp:GetCurrentRoundIndex() end)
                        local rNum = okR and toNumber(r) or nil
                        if rNum ~= nil then
                            if S.lastRoundIndex ~= nil and rNum ~= S.lastRoundIndex then
                                pcall(expireNextRoundGrants)
                            end
                            S.lastRoundIndex = rNum
                        end
                    end
                    pcall(pollSwallowed, "poll")
                end)
            end) then polled = true end
        end
        S.pollHooked = polled
    end
    return any
end

local function watchDrinkLinks()
    S.hasDrinkDeclarations = true
    ensureSwallowWatch()
    if not S.resetOff then
        local ok, off = pcall(function()
            return require("api.lifecycle").on("runReset", function()
                eachDrinkLink(function(link) link.pending = nil end)
                pcall(clearAllGrants)
            end)
        end)
        if ok then S.resetOff = off end
    end
end

local function hasSoulLink(drinkId)
    for _, link in pairs(S.soulLinks) do
        if link.drinkId == drinkId and link.mod.enabled ~= false then return true end
    end
    return false
end

function M._registerDrink(mod, api, drinkId, soulId)
    local drink = { mod = mod, api = api, drinkId = drinkId, soulId = soulId }
    S.retiredDrinks[drinkId] = nil
    S.drinks[drinkId] = drink
    if soulId then watchDrinkLinks() end
    if soulId or hasSoulLink(drinkId) then
        pcall(gameThread, function() pcall(flushDrinkLinks, false) end)
    end
    return function()
        if S.drinks[drinkId] ~= drink then return end
        S.drinks[drinkId] = nil
        if mod.enabled == false then S.retiredDrinks[drinkId] = true end
        drink.soulId, drink.pending = nil, nil
        for _, link in pairs(S.soulLinks) do
            if link.drinkId == drinkId then link.pending = nil end
        end
    end
end

local function addSwallowListener(m, alive, fn, match)
    swallowListeners[#swallowListeners + 1] = { modId = m.id, fn = fn, alive = alive, match = match }
    ensureSwallowWatch()
    local entry = swallowListeners[#swallowListeners]
    return ownership.subscription(m, "soul swallow event", function()
        for i, l in ipairs(swallowListeners) do
            if l == entry then table.remove(swallowListeners, i) return true end
        end
        return false
    end)
end

-----------------------------------------------------------------------------------------------
-- coins pre-hook: coinsChanging(delta, source) -> newDelta
-----------------------------------------------------------------------------------------------
local function emitCoinsChanging(delta, source)
    if S.coinsFiring then return delta end
    S.coinsFiring = true
    local current = delta
    local snapshot = { table.unpack(coinHandlers) }
    for _, h in ipairs(snapshot) do
        if h.alive() then
            local ok, res = pcall(h.fn, current, source)
            if not ok then
                h.errors = (h.errors or 0) + 1
                if h.errors <= MAX_ERRORS then
                    log.modError(h.modId, "coinsChanging handler failed: %s", tostring(res))
                end
            elseif type(res) == "number" and res == res then
                current = res
            end
        end
    end
    S.coinsFiring = false
    return current
end

local function ensureCoinHook()
    if S.coinsHooked then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return false end
    local ok = pcall(reg, PATHS.addCoinHook, function(_, deltaParam)
        local delta
        if deltaParam ~= nil then
            local okP, v = pcall(function() return deltaParam:get() end)
            if okP then delta = v end
        end
        if type(delta) ~= "number" then return end
        local newDelta = emitCoinsChanging(delta, "AddCoin")
        if newDelta ~= delta then
            pcall(function() deltaParam:set(math.floor(newDelta + 0.5)) end)
        end
    end)
    S.coinsHooked = ok
    if not ok then warnOnce("coin-hook", "could not hook %s; coinsChanging is inactive", PATHS.addCoinHook) end
    return ok
end

-----------------------------------------------------------------------------------------------
-- player stats
-----------------------------------------------------------------------------------------------
local function playerDrinker() return findOf(PATHS.playerDrinker) end
local function famDrinker() return findOf(PATHS.famDrinker) end

local function statusOf(drinker)
    if not valid(drinker) then return nil end
    local ok, st = pcall(function() return drinker.DrinkerStatus end)
    if ok and st ~= nil then return st end
    return nil
end

local function structField(st, name)
    if st == nil then return nil end
    local ok, v = pcall(function() return st[name] end)
    if ok then return v end
    return nil
end

local function structSet(st, name, value)
    if st == nil then return false end
    return pcall(function() st[name] = value end)
end

local function getLives(pp)
    local ok, v = call(pp, "GetLP")
    if ok then return toNumber(v) end
    return nil
end

local function getMaxLives(pp)
    local ok, v = call(pp, "GetMaxLP")
    if ok then return toNumber(v) end
    local okField, field = pcall(function() return pp.CurrentMaxLP end)
    if okField then return toNumber(field) end
    return nil
end

-- Report success only when the readable LP matches the requested value after
-- clamping to the current maximum.  A method that reports acceptance but
-- leaves lives partial/unchanged is a read-back mismatch, not full success.
local function setLivesRaw(pp, target)
    target = math.max(0, math.floor(target + 0.5))
    local goal = target
    local maxLives = getMaxLives(pp)
    if maxLives ~= nil and maxLives >= 0 then
        maxLives = math.max(0, math.floor(maxLives + 0.5))
        if goal > maxLives then goal = maxLives end
    end
    local start = getLives(pp)
    local moved = false
    local accepted = false
    local function note(now)
        if start ~= nil and now ~= nil and now ~= start then moved = true end
    end
    local function tryCall(meth, arg)
        local ok = call(pp, meth, arg)
        if not ok then return nil end
        accepted = true
        local now = getLives(pp)
        note(now)
        if now == nil then return true end
        if now == goal then return true end
        return false, "lives read-back mismatch"
    end
    for _, meth in ipairs({ "SetLP", "SetLives", "SetLifePoint", "SetLifePoints" }) do
        local ok, res = call(pp, meth, target)
        if ok then
            accepted = true
            local now = getLives(pp)
            note(now)
            if now == nil then return true end
            if now == goal then return true end
            return false, "lives read-back mismatch"
        end
    end
    if start == nil then return false end
    if start == goal then return true end
    local diff = target - start
    local r, why = tryCall("AddLP", diff)
    if r ~= nil then return r, why end
    if diff > 0 then
        for _, meth in ipairs({ "AddLives", "IncreaseLP" }) do
            r, why = tryCall(meth, diff)
            if r ~= nil then return r, why end
        end
    else
        r, why = tryCall("AddLives", diff)
        if r ~= nil then return r, why end
    end
    local step = diff > 0 and "IncreaseLP" or "DecreaseLP"
    local n = math.abs(diff)
    for _ = 1, math.min(n, 99) do
        local before = getLives(pp)
        if before == nil or before == goal then break end
        -- Confirmed native DecreaseLP has zero parameters; never pass an amount.
        local ok
        if step == "DecreaseLP" then
            ok = call(pp, step)
        else
            ok = call(pp, step, 1)
        end
        if ok then accepted = true end
        local after = getLives(pp)
        note(after)
        if after == goal then return true end
        if after == nil or after == before then break end
        if not ok then break end
    end
    local after = getLives(pp)
    if after == goal then return true end
    if moved or accepted then return false, "lives read-back mismatch" end
    return false
end

local function installPlayerApi(m, game)
    local player = {}
    local warned = {}

    local function warn(key, fmt, ...)
        if warned[key] then return end
        warned[key] = true
        log.modWarn(m.id, "[player] " .. fmt, ...)
    end

    -- Coins: getCoins() -> integer|nil, addCoins(n) / setCoins(n) -> ok, err.  Thin wrappers over
    -- BCS_PlayerProgressSubsystem GetCoin / AddCoin / SetCoin (the same calls the base game makes).
    local function progressObj()
        local f = rawget(_G, "FindFirstOf")
        if type(f) ~= "function" then return nil end
        local ok, o = pcall(f, "BCS_PlayerProgressSubsystem")
        if not ok or o == nil then return nil end
        local okV, v = pcall(function() return o:IsValid() end)
        return okV and v and o or nil
    end
    function player.getCoins()
        local pp = progressObj()
        if not pp then return nil end
        local ok, v = pcall(function() return pp:GetCoin() end)
        return ok and type(v) == "number" and v or nil
    end
    function player.addCoins(n)
        if type(n) ~= "number" or n ~= n then return false, "addCoins expects a number" end
        local pp = progressObj()
        if not pp then return false, "game not ready" end
        local ok, err = pcall(function() pp:AddCoin(math.floor(n)) end)
        return ok, (not ok) and tostring(err) or nil
    end
    function player.setCoins(n)
        if type(n) ~= "number" or n ~= n or n < 0 then return false, "setCoins expects a number >= 0" end
        local pp = progressObj()
        if not pp then return false, "game not ready" end
        -- SetCoin changes the value but does not refresh the HUD counter; AddCoin does.  So move by the
        -- difference (SetCoin is only the fallback when the current balance cannot be read).
        local ok, err = pcall(function()
            local cur = pp:GetCoin()
            if type(cur) == "number" then pp:AddCoin(math.floor(n) - cur) else pp:SetCoin(math.floor(n)) end
        end)
        return ok, (not ok) and tostring(err) or nil
    end

    function player.get()
        local pp = progress()
        if not pp then return nil end
        local st = statusOf(playerDrinker())
        local function getter(meth)
            local ok, v = call(pp, meth)
            if ok then return toNumber(v) end
            return nil
        end
        local alcoholMax = getter("GetAlcoholMax")
        if alcoholMax == nil then alcoholMax = toNumber(structField(st, "AlcoholMax")) end
        return {
            alcohol = toNumber(structField(st, "AlcoholCurrent")),
            alcoholMax = alcoholMax,
            lives = getter("GetLP"),
            coins = getter("GetCoin"),
            playerLevel = getter("GetPlayerLevel"),
            level = getter("GetCurrentGameLevel"),
            round = getter("GetCurrentRoundIndex"),
        }
    end

    function player.setAlcohol(value)
        value = tonumber(value)
        if value == nil or value ~= value then return false, "value must be a number" end
        if value < 0 then value = 0 end
        local pp = progress()
        local d = playerDrinker()
        local st = statusOf(d)
        local max = toNumber(structField(st, "AlcoholMax"))
        if max == nil and pp then local ok, v = call(pp, "GetAlcoholMax"); if ok then max = toNumber(v) end end
        if max ~= nil and value > max then value = max end
        value = math.floor(value + 0.5)
        if st ~= nil then
            pcall(function() st.AlcoholCurrent = value end)
            if toNumber(structField(st, "AlcoholCurrent")) == value then return true end
        end
        for _, meth in ipairs({ "SetAlcoholCurrent", "SetAlcohol", "SetCurrentAlcohol" }) do
            local fn
            pcall(function() fn = d[meth] end)
            if type(fn) == "function" and pcall(fn, d, value) then return true end
        end
        if call(pp, "SetAlcoholCurrent", value) or call(pp, "SetAlcohol", value) then return true end
        warn("setAlcohol", "could not write the player's alcohol (no DrinkerStatus.AlcoholCurrent or setter)")
        return false, "no writable player alcohol field"
    end

    function player.setAlcoholMax(value)
        value = tonumber(value)
        if value == nil or value ~= value or value < 1 then return false, "value must be a number >= 1" end
        value = math.floor(value + 0.5)
        local pp = progress()
        for _, meth in ipairs({ "SetAlcoholMax", "SetMaxAlcohol", "SetAlcoholMaxValue" }) do
            if call(pp, meth, value) then return true end
        end
        if pp then
            local okRead, cur = pcall(function() return pp.AlcoholMax end)
            if okRead and cur ~= nil then
                pcall(function() pp.AlcoholMax = value end)
                local okBack, back = pcall(function() return pp.AlcoholMax end)
                if okBack and toNumber(back) == value then return true end
            end
        end
        local st = statusOf(playerDrinker())
        if structSet(st, "AlcoholMax", value) and toNumber(structField(st, "AlcoholMax")) == value then return true end
        local fam = statusOf(famDrinker())
        if structSet(fam, "AlcoholMax", value) and toNumber(structField(fam, "AlcoholMax")) == value then return true end
        warn("setAlcoholMax", "could not write the alcohol maximum (no SetAlcoholMax / AlcoholMax field)")
        return false, "no writable alcohol maximum"
    end

    function player.addLives(n)
        n = tonumber(n)
        if n == nil or n ~= n then return false, "n must be a number" end
        local pp = progress()
        if not pp then return false, "game not ready" end
        local current = getLives(pp)
        if current == nil then return false, "cannot read lives" end
        local ok, err = setLivesRaw(pp, current + n)
        if ok then return true end
        warn("lives", "could not change lives (no SetLP / AddLP / IncreaseLP)")
        return false, err or "no writable lives field"
    end

    function player.setLives(n)
        n = tonumber(n)
        if n == nil or n ~= n then return false, "n must be a number" end
        local pp = progress()
        if not pp then return false, "game not ready" end
        local ok, err = setLivesRaw(pp, n)
        if ok then return true end
        warn("lives", "could not change lives (no SetLP / AddLP / IncreaseLP)")
        return false, err or "no writable lives field"
    end

    return player
end

-----------------------------------------------------------------------------------------------
-- key / inventory flags
-----------------------------------------------------------------------------------------------
local function containerHas(container, key)
    local function method(name)
        local fn
        pcall(function() fn = container[name] end)
        return type(fn) == "function" and fn or nil
    end
    local contains = method("Contains")
    if contains then
        for _, k in ipairs({ fname(key), key }) do
            local ok, v = pcall(contains, container, k)
            if ok then return v and true or false end
        end
    end
    local find = method("Find")
    if find then
        for _, k in ipairs({ fname(key), key }) do
            local ok, found = pcall(find, container, k)
            if ok and found ~= nil then
                if type(found) == "table" or type(found) == "userdata" then
                    local okG, v = pcall(function() return found:get() end)
                    if okG and v ~= nil then found = v end
                end
                return found ~= false
            end
        end
    end
    local matched = false
    containerEach(container, function(o)
        local t = toText(o)
        if t and t:lower() == tostring(key):lower() then matched = true end
    end)
    return matched
end

local function readKeyFlag(name)
    local pp = progress()
    if not pp then return nil end
    local props = F_KEY_FLAGS[name]
    if props then
        for _, prop in ipairs(props) do
            local ok, v = pcall(function() return pp[prop] end)
            if ok and v ~= nil then
                local b = toBool(v)
                if b ~= nil then return b end
            end
        end
    end
    local keys = { name, name .. "Key", "Key" .. name }
    for _, prop in ipairs(F_KEY_CONTAINERS) do
        local okC, c = pcall(function() return pp[prop] end)
        if okC and c ~= nil then
            for _, k in ipairs(keys) do
                local v = containerHas(c, k)
                if v ~= nil then return v end
            end
        end
    end
    for _, meth in ipairs({ "HasKey", "HasKeyItem", "HasItem", "IsItemOwned", "GetItemCount" }) do
        for _, k in ipairs(keys) do
            local ok, v = call(pp, meth, fname(k))
            if not ok then ok, v = call(pp, meth, k) end
            if ok and v ~= nil then
                local b = toBool(v)
                if b ~= nil then return b end
            end
        end
    end
    return nil
end

local function readKeyFromSouls(name)
    local owned, readable = ownedSouls()
    if not readable then return nil end
    local needle = name == "GoddessFragment" and "goddess" or name:lower()
    local matched = false
    for _, o in ipairs(owned) do
        local asset = M.parseAssetName(shortName(o) or fullName(o) or "")
        local text = (asset.upperBase or ""):lower()
        if (name == "GoddessFragment" and (text:find("goddess", 1, true) or text:find("fragment", 1, true)))
            or (name ~= "GoddessFragment" and text:find(needle, 1, true)) then
            matched = true
        end
    end
    return matched
end

local function installKeysApi(m, Mod)
    local keys = {}
    local warned = {}
    function keys.has(name)
        if type(name) ~= "string" or name == "" then return nil, "name must be a non-empty string" end
        local v = readKeyFlag(name)
        if v ~= nil then return v end
        if F_KEY_FLAGS[name] ~= nil then
            local fromSoul = readKeyFromSouls(name)
            if fromSoul ~= nil then return fromSoul end
        end
        local flag
        if type(Mod.run) == "table" and type(Mod.run.get) == "function" then
            local ok, r = pcall(Mod.run.get, "key:" .. name)
            if ok and r ~= nil then flag = r end
        end
        if flag == nil and type(Mod.data) == "table" and type(Mod.data.get) == "function" then
            local ok, r = pcall(Mod.data.get, "key:" .. name)
            if ok and r ~= nil then flag = r end
        end
        if flag ~= nil then return flag == true end
        if not warned[name] then
            warned[name] = true
            log.modWarn(m.id, "[keys] no readable flag for '%s' in player progress; returning false", name)
        end
        return false
    end
    keys.list = function() return { "Silver", "Gold", "GoddessFragment" } end
    return keys
end

-----------------------------------------------------------------------------------------------
-- per-mod facade
-----------------------------------------------------------------------------------------------
local function textGetter(Mod)
    return function(key)
        local t = type(Mod) == "table" and Mod.text or nil
        if type(t) == "table" and type(t.get) == "function" then
            local ok, v = pcall(t.get, key)
            if ok and type(v) == "string" and v ~= "" then return v end
        end
        return nil
    end
end

function M.forMod(m, api, Mod)
    local id = m.id
    m._Mod = Mod
    local alive = ownership.aliveFn(m)
    local getText = textGetter(Mod)
    local links = {}
    local function clearLinks()
        for soulId, link in pairs(links) do
            if S.soulLinks[soulId] == link then S.soulLinks[soulId] = nil end
        end
        for _, drink in pairs(S.drinks) do
            local entry = S.souls[drink.soulId]
            if entry and entry.mod == m then drink.pending = nil end
        end
        for soulKey, g in pairs(S.activeGrants) do
            if g.mod == m then S.activeGrants[soulKey] = nil end
        end
        links = {}
    end
    if type(m.cleanups) == "table" then m.cleanups[#m.cleanups + 1] = clearLinks end

    if type(Mod) == "table" and type(Mod.data) == "table" and type(Mod.data.get) == "function" then
        local okG, saved = pcall(Mod.data.get, "_pndm_souls_grants")
        if okG and type(saved) == "table" then
            for _, g in ipairs(saved) do
                if type(g) == "table" and type(g.soulId) == "string" then
                    S.activeGrants[g.soulId] = {
                        soulId = g.soulId,
                        id = g.id,
                        duration = g.duration or "permanent",
                        count = g.count or 1,
                        modId = id,
                        mod = m,
                    }
                end
            end
        end
    end

    local souls = {}
    function souls.list()
        local out, seenPath, seenId = {}, {}, {}
        for _, o in ipairs(allSouls()) do
            local info = soulInfo(o, getText)
            if info then
                info.custom = info.custom or S.souls[info.id] ~= nil
                local entry = S.souls[info.id]
                if entry then entry.obj = o end
                out[#out + 1] = info
                seenPath[info.path] = true
                seenId[info.id] = true
            end
        end
        for cid, entry in pairs(S.souls) do
            if not seenId[cid] and not seenPath[fullName(entry.obj) or ""] then
                out[#out + 1] = customInfo(entry)
            end
        end
        table.sort(out, function(a, b)
            if a.id == b.id then return tostring(a.path) < tostring(b.path) end
            return a.id < b.id
        end)
        return out
    end

    function souls.get(ref)
        local o = M.resolveSoul(ref)
        if valid(o) then
            local info = soulInfo(o, getText)
            if info then
                info.custom = info.custom or S.souls[info.id] ~= nil
                return info
            end
        end
        if type(ref) == "number" and S.souls[ref] then return customInfo(S.souls[ref]) end
        if type(ref) == "string" then
            for _, entry in pairs(S.souls) do
                if entryMatches(entry, ref) then return customInfo(entry) end
            end
        end
        return nil, "soul not found: " .. tostring(ref)
    end

    function souls.modify(ref, patch)
        if not alive() then return false, "mod is disabled" end
        local p, err = M.normalizeSoulPatch(patch)
        if not p then return false, "souls.modify: " .. tostring(err) end
        local o = M.resolveSoul(ref)
        local entry = customEntryFor(ref)
        if not valid(o) and entry then
            -- not realized yet (or the asset scan missed it): update the definition, which is used
            -- when the clone is created at battle start
            for k, v in pairs(p) do entry.def[k] = v end
            return true
        end
        if not valid(o) then return false, "souls.modify: soul not found: " .. tostring(ref) end
        local path = fullName(o)
        local record
        if entry then
            if entry.mod ~= m then return false, "soul is owned by " .. entry.modId end
            for k, v in pairs(p) do entry.def[k] = v end
        else
            record = { fields = p, undo = {}, applied = {}, mod = m }
            ownership.patch(record.undo, soulDefinitionSlots, path, function() return S.patches[path] end,
                function(v) S.patches[path] = v end, record)
            ownership.defer(m, "soul patch " .. path, function() return ownership.drain(record.undo) end)
        end
        ensureStartHook()
        local result, rerr
        gameThread(function()
            if not alive() or (record and S.patches[path] ~= record) then return end
            local ok, e = pcall(function()
                local applied, errors
                if record then applied, errors = applySoulPatch(o, record)
                else applied, errors = applySoulFields(o, p) end
                if #errors > 0 then error(table.concat(errors, "; ")) end
                return applied
            end)
            result, rerr = ok, e
        end)
        if result == nil then return true end -- applied asynchronously on the game thread
        if not result then
            if record then
                local ok, detail = ownership.drain(record.undo)
                if not ok then ownership.failed(m, "soul patch " .. path, detail) end
                local previous = S.patches[path]
                if previous and previous.mod == m then previous.retry = false end
            end
            return false, "souls.modify: " .. tostring(rerr)
        end
        return true
    end

    function souls.add(def)
        if not alive() then return false, "mod is disabled" end
        local d, err = M.normalizeSoulDef(def)
        if not d then return false, "souls.add: " .. tostring(err) end
        local conflicts = api and api.shared and api.shared.conflicts
        if conflicts then
            conflicts.claim("soul", d.id, id)
            ownership.defer(m, "soul claim " .. d.id, function() conflicts.release("soul", d.id, id) end)
        end
        if S.souls[d.id] and S.souls[d.id].modId ~= id then
            return false, string.format("souls.add: id %d is already used by mod %s", d.id, tostring(S.souls[d.id].modId))
        end
        local registered = { def = d, mod = m, modId = id, modDir = m.dir, Mod = Mod,
            soulId = d.soulId or ("PNDM_Soul_" .. d.id) }
        S.souls[d.id] = registered
        ownership.defer(m, "soul registration " .. d.id, function()
            if S.souls[d.id] == registered then S.souls[d.id] = nil end
            S.activeGrants[registered.soulId] = nil
            local ss = soulSubsystem()
            if ss then
                local cache = nil
                pcall(function() cache = ss.SoulCache end)
                if cache ~= nil then
                    local key = fname(registered.soulId)
                    local exists = false
                    pcall(function() exists = cache:Find(key) ~= nil end)
                    if exists and type(cache.Remove) == "function" then
                        local okRm, removed = pcall(function() return cache:Remove(key) end)
                        if not okRm or removed == false then error("could not remove custom soul from SoulCache") end
                        local still = false
                        pcall(function() still = cache:Find(key) ~= nil end)
                        if still then error("custom soul remains in SoulCache after removal") end
                    end
                end
                local counts = nil
                pcall(function() counts = ss.AcquiredSoulCounts end)
                if counts ~= nil then
                    local key = fname(registered.soulId)
                    local exists = false
                    pcall(function() exists = counts:Find(key) ~= nil end)
                    if exists and type(counts.Remove) == "function" then
                        local okRm, removed = pcall(function() return counts:Remove(key) end)
                        if not okRm or removed == false then error("could not remove custom soul from AcquiredSoulCounts") end
                        local still = false
                        pcall(function() still = counts:Find(key) ~= nil end)
                        if still then error("custom soul remains in AcquiredSoulCounts after removal") end
                    end
                end
            end
            if valid(registered.obj) then
                local _, field = fieldOf(registered.obj, F_ENABLED)
                if field then pcall(function() registered.obj[field] = false end) end
            end
            return true
        end)
        S.soulLinks[d.id], links[d.id] = nil, nil
        local drinks = Mod.game and Mod.game.drinks
        if d.unlocksDrink and drinks then
            local link = { mod = m, api = drinks, soulId = d.id, drinkId = d.unlocksDrink }
            S.soulLinks[d.id], links[d.id] = link, link
            watchDrinkLinks()
        end
        ensureStartHook()
        local okNow, realized = pcall(realizeSoul, d.id, registered)
        if not okNow or not realized then scheduleRealize() end
        if d.onSwallow then addSwallowListener(m, alive, d.onSwallow, d.id) end
        return true
    end

    -- souls.on("swallow", fn(ctx)) -> unsubscribe. Unknown names raise like Mod.game.on.
    function souls.on(event, fn)
        if event ~= "swallow" then
            error("Mod.game.souls.on: unknown event '" .. tostring(event) .. "' (known: swallow)", 2)
        end
        if type(fn) ~= "function" then error("Mod.game.souls.on: callback must be a function", 2) end
        return addSwallowListener(m, alive, fn, nil)
    end

    local function resolveSoulKey(ref)
        local entry = customEntryFor(ref)
        if entry then
            return entry.soulId or ("PNDM_Soul_" .. entry.def.id), customInfo(entry), entry
        end
        local info = souls.get(ref)
        if info then
            return tostring(info.soulId or info.asset or info.id), info, S.souls[info.id]
        end
        return nil, nil, nil
    end

    function souls.acquire(ref, opts)
        if not alive() then return false, "mod is disabled" end
        opts = type(opts) == "table" and opts or {}
        local soulKey, info, entry = resolveSoulKey(ref)
        if not soulKey or not info then return false, "souls.acquire: soul not found: " .. tostring(ref) end
        local duration
        if opts.duration ~= nil then
            duration = M.durationName(opts.duration)
            if duration == nil then return false, "souls.acquire: invalid duration" end
        else
            duration = info.duration
        end
        if duration == nil then return false, "souls.acquire: invalid duration" end
        if duration == "unknown" then duration = "permanent" end
        if entry and not valid(entry.obj) then realizeAll() end
        if entry and valid(entry.obj) then info = soulInfo(entry.obj, getText) or info end

        local ss = soulSubsystem()
        local usedHook = false
        if ss then
            if duration == "permanent" then
                S.acquiringSoul = true
                local okA, resA = pcall(function() return ss:AcquireSoul(fname(soulKey)) end)
                S.acquiringSoul = false
                if okA and resA then
                    usedHook = true
                elseif opts.force ~= false then
                    pcall(function()
                        local cur = toNumber(ss:GetSoulAcquiredCount(fname(soulKey))) or 0
                        if type(ss.DebugSetSoulAcquiredCount) == "function" then
                            ss:DebugSetSoulAcquiredCount(fname(soulKey), cur + 1)
                        elseif ss.AcquiredSoulCounts and type(ss.AcquiredSoulCounts.Add) == "function" then
                            ss.AcquiredSoulCounts:Add(fname(soulKey), cur + 1)
                        end
                    end)
                else
                    return false, "souls.acquire: AcquireSoul returned false"
                end
            else
                pcall(function()
                    local pending = ss.PendingNextRoundSoulIDs
                    if pending ~= nil and type(pending.Add) == "function" then
                        pending:Add(fname(soulKey))
                    end
                end)
            end
        end

        S.swallowed[info.path] = true
        recordGrant(info, duration, m)
        if not usedHook then fireSwallow(info, "api") end
        if duration == "permanent" then
            local unlockInfo = { id = info.id, duration = "permanent" }
            if S.hasDrinkDeclarations then pcall(unlockOnSwallow, unlockInfo) end
        end
        return true
    end

    function souls.grant(ref, duration)
        return souls.acquire(ref, { duration = duration, force = true })
    end

    function souls.isOwned(ref)
        local soulKey, info = resolveSoulKey(ref)
        if not soulKey then return false end
        if S.activeGrants[soulKey] ~= nil then return true end
        local ss = soulSubsystem()
        if ss then
            local okI, isAcq = pcall(function() return ss:IsSoulAcquired(fname(soulKey)) end)
            if okI and isAcq == true then return true end
            local foundPending = false
            pcall(function()
                local pending = ss.PendingNextRoundSoulIDs
                if pending ~= nil then
                    containerEach(pending, function(el)
                        local s = toText(el)
                        if s == soulKey and not S.expiredNextRound[s] then foundPending = true end
                    end)
                end
            end)
            if foundPending then return true end
        end
        return S.swallowed[info.path] == true
    end
    souls.isActive = souls.isOwned

    function souls.getAcquired()
        local out, seen = {}, {}
        for soulKey, g in pairs(S.activeGrants) do
            seen[soulKey] = true
            out[#out + 1] = {
                id = g.id,
                soulId = g.soulId,
                duration = g.duration,
                count = g.count or 1,
                soul = souls.get(g.id or g.soulId),
            }
        end
        local ss = soulSubsystem()
        if ss then
            pcall(function()
                local counts = ss.AcquiredSoulCounts
                if counts ~= nil then
                    counts:ForEach(function(k, v)
                        local key, val = k, v
                        pcall(function() key = k:get() end)
                        pcall(function() val = v:get() end)
                        local cnt = toNumber(val) or 0
                        local idStr = toText(key)
                        if cnt > 0 and idStr and not seen[idStr] then
                            seen[idStr] = true
                            local info = souls.get(idStr)
                            out[#out + 1] = {
                                id = info and info.id or M.deriveId(idStr),
                                soulId = idStr,
                                duration = "permanent",
                                count = cnt,
                                soul = info,
                            }
                        end
                    end)
                end
            end)
        end
        table.sort(out, function(a, b) return tostring(a.soulId) < tostring(b.soulId) end)
        return out
    end

    function souls.assignSlot(spot, soulRef)
        if not alive() then return false, "mod is disabled" end
        local spotName = M.spawnName(spot)
        if spotName == nil then return false, "souls.assignSlot: invalid slot" end
        local spotVal = type(spotName) == "number" and spotName or enumValueFor(spotName)
        if spotVal == nil then return false, "souls.assignSlot: cannot resolve slot '" .. tostring(spot) .. "'" end
        local soulKey, info, entry = resolveSoulKey(soulRef)
        if not soulKey or not info then return false, "souls.assignSlot: soul not found: " .. tostring(soulRef) end
        if entry and not valid(entry.obj) then realizeAll() end
        local ss = soulSubsystem()
        if not ss then return false, "souls.assignSlot: game not ready" end
        local okM, map = pcall(function() return ss.SearchAssignments end)
        if not okM or map == nil then return false, "souls.assignSlot: SearchAssignments unavailable" end
        local undo = {}
        local okP, errP = ownership.patch(undo, S.slotPatches, tostring(spotVal), function()
            local prev = nil
            pcall(function()
                local f = map:Find(spotVal)
                if f ~= nil then
                    local okG, gv = pcall(function() return f:get() end)
                    prev = okG and gv or f
                end
            end)
            return prev
        end, function(val)
            if val == nil then
                if type(map.Remove) == "function" then
                    pcall(function() map:Remove(spotVal) end)
                else
                    pcall(function() map:Add(spotVal, fname("None")) end)
                end
            else
                local v = type(val) == "string" and fname(val) or val
                local okAdd, errAdd = pcall(function() map:Add(spotVal, v) end)
                if not okAdd and tostring(errAdd):find("no hash table", 1, true) then
                    pcall(function() ss:BuildSearchAssignments(true) end)
                    map = ss.SearchAssignments
                    map:Add(spotVal, v)
                elseif not okAdd then
                    error(errAdd, 0)
                end
            end
        end, soulKey)
        if not okP then return false, "souls.assignSlot: " .. tostring(errP) end
        ownership.defer(m, "soul slot " .. tostring(spotName), function() return ownership.drain(undo) end)
        return true
    end

    function souls.getAssigned(spot)
        local spotName = M.spawnName(spot)
        if spotName == nil then return nil, "invalid slot" end
        local spotVal = type(spotName) == "number" and spotName or enumValueFor(spotName)
        if spotVal == nil then return nil, "cannot resolve slot" end
        local ss = soulSubsystem()
        if not ss then return nil, "game not ready" end
        local okG, obj = pcall(function() return ss:GetAssignedSoul(spotVal) end)
        if okG and valid(obj) then return soulInfo(obj, getText) end
        local foundId = nil
        pcall(function()
            local map = ss.SearchAssignments
            if map ~= nil then
                local f = map:Find(spotVal)
                if f ~= nil then
                    local okF, gv = pcall(function() return f:get() end)
                    foundId = toText(okF and gv or f)
                end
            end
        end)
        if foundId and foundId ~= "" and foundId ~= "None" then return souls.get(foundId) end
        return nil
    end

    local player = installPlayerApi(m, Mod.game)
    local keys = installKeysApi(m, Mod)

    local ext = {
        souls = souls,
        addSoul = souls.add,
        player = player,
        keys = keys,
        onCoinChange = function(fn) return M.onCoinChange(m, fn, alive) end,
    }

    if type(Mod.game) == "table" then
        Mod.game.souls, Mod.game.player, Mod.game.keys = souls, player, keys
        local ev = {}
        for _, n in ipairs(Mod.game.events or {}) do ev[#ev + 1] = n end
        local has = false
        for _, n in ipairs(ev) do if n == "coinsChanging" then has = true end end
        if not has then ev[#ev + 1] = "coinsChanging" end
        Mod.game.events = ev

        if type(Mod.game.on) == "function" and not Mod.game._pndmCoinsWrapped then
            local prev = Mod.game.on
            Mod.game.on = function(name, fn)
                if name == "coinsChanging" then return M.onCoinChange(m, fn, alive) end
                return prev(name, fn)
            end
            Mod.game._pndmCoinsWrapped = true
        end
    end
    return ext
end

-- Adds one coinsChanging handler. Used by the Mod.game.on wrapper.
function M.onCoinChange(m, fn, alive)
    if type(fn) ~= "function" then error("Mod.game.on(\"coinsChanging\"): callback must be a function", 3) end
    local handler = { modId = m.id, fn = fn, alive = alive or function() return true end }
    coinHandlers[#coinHandlers + 1] = handler
    if not ensureCoinHook() then
        for i, h in ipairs(coinHandlers) do if h == handler then table.remove(coinHandlers, i) break end end
        return function() return false end, "coin hook unavailable"
    end
    return ownership.subscription(m, "coinsChanging event", function()
        for i, h in ipairs(coinHandlers) do
            if h == handler then table.remove(coinHandlers, i) return true end
        end
        return false
    end)
end

M.PATHS = PATHS
return M
