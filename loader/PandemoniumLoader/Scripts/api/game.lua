local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game: the Mod.game / Mod.assets API. Wraps the fragile engine details of the game's data-asset driven
-- systems (see docs/GAME_SYSTEMS.md). Every UObject access is IsValid-checked and pcall-protected; failures
-- are logged and returned as `false, err`, never thrown into the mod.
-- Pure parts live in api.game_defs / api.game_events (unit tested); everything below needs the running game.
local log = require("core.log")
local defs = require("api.game_defs")
local events = require("api.game_events")
local phasesMod = require("api.game_phases")

local M = {}
M.apiVersion = require("core.version") -- the loader/mod API semver (kept identical to Mod.apiVersion)

local DRINK_CLASS = "/Script/Bacchus.BCS_DrinkDataAsset"
local TRICK_CLASS = "/Script/Bacchus.BCS_SkillItemDataAsset"
local RF_PUBLIC_STANDALONE = 3 -- keeps created assets from being garbage collected
local MAX_PENDING_DRINK_CALLS = 16

local ensureCardHeaderHook
local ensureMenuHook

local S = {
    drinks = {},   -- id -> { def, obj }   (custom drinks)
    tricks = {},   -- id -> { def, obj }
    drinkPatches = {}, trickPatches = {},
    rules = {},    -- name -> value
    hooked = {},   -- hook path -> true|false
    tex = {},      -- absolute path -> texture
    realized = false,
}

---------------------------------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------------------------------
local function valid(o)
    if o == nil or (type(o) ~= "userdata" and not (type(o) == "table" and type(o.IsValid) == "function")) then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function fullName(o)
    if not valid(o) then return nil end
    local ok, n = pcall(function() return o:GetFullName() end)
    return ok and n or nil
end

local function text(ft)
    if ft == nil then return "" end
    local ok, s = pcall(function() return ft:ToString() end)
    return ok and s or ""
end

local function warn(fmt, ...) log.warn("[game] " .. fmt, ...) end

local function gameThread(fn)
    if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(fn) else fn() end
end

local function isCDO(o)
    local fn = fullName(o)
    return type(fn) == "string" and fn:find("Default__", 1, true) ~= nil
end

local function findLive(className, pred)
    if type(FindAllOf) == "function" then
        local ok, list = pcall(FindAllOf, className)
        if ok and type(list) == "table" then
            local fallback
            for _, o in ipairs(list) do
                if valid(o) and not isCDO(o) then
                    if not pred or pred(o) then return o end
                    if not fallback then fallback = o end
                end
            end
            if fallback then return fallback end
        end
    end
    if type(FindFirstOf) == "function" then
        local ok, o = pcall(FindFirstOf, className)
        if ok and valid(o) and not isCDO(o) then return o end
    end
    return nil
end

local function progress() return findLive("BCS_PlayerProgressSubsystem") end
local function captureMainGame(ctx)
    local obj = ctx
    pcall(function()
        if type(ctx) == "userdata" and type(ctx.get) == "function" then obj = ctx:get() end
    end)
    if valid(obj) and not isCDO(obj) then S.liveMainGame = obj end
end

local function mainGame()
    if valid(S.liveMainGame) and not isCDO(S.liveMainGame) then
        local ok, active = pcall(function()
            return valid(S.liveMainGame.MainGameRule) or valid(S.liveMainGame.Player) or valid(S.liveMainGame.Bartender)
        end)
        if ok and active then return S.liveMainGame end
    end
    local mg = findLive("BCS_MainGameSubsystem", function(o)
        local ok, active = pcall(function()
            return valid(o.MainGameRule) or valid(o.Player) or valid(o.Bartender)
        end)
        return ok and active
    end)
    if mg then S.liveMainGame = mg end
    return mg
end

local function mapHas(map, key)
    local ok, v = pcall(function() return map:Find(key) end)
    return ok and v ~= nil
end

local function arrayContains(arr, obj)
    local ok, found = pcall(function()
        local addr = obj:GetAddress()
        for i = 1, arr:GetArrayNum() do
            local e = arr[i]
            if valid(e) and e:GetAddress() == addr then return true end
        end
        return false
    end)
    return ok and found
end

---------------------------------------------------------------------------------------------------
-- assets: PNG import with caching
---------------------------------------------------------------------------------------------------
M.assets = {}

-- Imports a PNG (absolute, or relative to the game's working directory) as a Texture2D. Cached; the returned
-- texture is also kept referenced from Lua. Assign it to a property of a standalone asset to keep it alive.
function M.assets.texture(path)
    if type(path) ~= "string" or path == "" then return nil, "no path" end
    local cached = S.tex[path]
    if cached and valid(cached) then return cached end
    local tex, err
    local ok, e = pcall(function()
        local BPL = StaticFindObject("/Script/Engine.Default__BlueprintPathsLibrary")
        local full = BPL:ConvertRelativePathToFull(path, "")
        if type(full) ~= "string" then full = full:ToString() end
        local KRL = StaticFindObject("/Script/Engine.Default__KismetRenderingLibrary")
        local world = FindFirstOf("World")
        tex = KRL:ImportFileAsTexture2D(world, full)
        if not valid(tex) then tex = nil; err = "could not import " .. full end
    end)
    if not ok then return nil, tostring(e) end
    if not tex then return nil, err end
    S.tex[path] = tex
    return tex
end

---------------------------------------------------------------------------------------------------
-- drinks
---------------------------------------------------------------------------------------------------
local function allDrinks()
    local out = {}
    local list = FindAllOf("BCS_DrinkDataAsset") or {}
    for _, d in ipairs(list) do
        if valid(d) then
            local enabled = true
            pcall(function() if d.bIsEnabled == false then enabled = false end end)
            if enabled then out[#out + 1] = d end
        end
    end
    return out
end

-- The game's own drink asset for an id (not the per-battle duplicates).
local function findDrink(id)
    local c = S.drinks[id]
    if c and valid(c.obj) then return c.obj end
    for _, d in ipairs(allDrinks()) do
        local okId, did = pcall(function() return d.DrinkID end)
        if okId and did == id then
            local n = fullName(d) or ""
            if n:find("/Gameplay/MainGame/Drink/", 1, true) then return d end
        end
    end
    return nil
end

local function assign(obj, field, value) obj[field] = value end

local function applyDrinkFields(obj, f, modDir, set)
    set = set or assign
    if f.name then set(obj, "DrinkName", FText(f.name)) end
    if f.description then set(obj, "Description", FText(f.description)) end
    if f.alcohol then set(obj, "Alcohol", f.alcohol); set(obj, "DefaultAlcohol", f.alcohol) end
    if f.tp then set(obj, "TP", f.tp) end
    if f.special ~= nil then set(obj, "bIsSpecial", f.special) end
    if f.onlyByTransform ~= nil then set(obj, "bDrawOnlyByTransform", f.onlyByTransform) end
    if f.followsBartender ~= nil then set(obj, "bAlcoholFollowsBartender", f.followsBartender) end
    if f.ignorePerGlassEffects ~= nil then set(obj, "bIgnorePerGlassAlcoholEffects", f.ignorePerGlassEffects) end
    if f.icon then
        local path = f.icon
        if modDir and not path:match("^[A-Za-z]:") and not path:match("^/") then path = modDir .. path end
        local tex, err = M.assets.texture(path)
        if tex then set(obj, "Icon", tex) else warn("drink icon: %s", tostring(err)) end
    end
end

local function realizeDrink(id, entry)
    local pp = progress()
    if not pp then return false, "game not ready" end
    -- Two steps, each retried on the next realize: the asset is built once; adding it to the
    -- progress cache can fail while the game has not filled DrinkCache yet (empty map, no hash
    -- table), and must be redone when the progress object is replaced (new game / load).
    if not (entry.initialized and valid(entry.obj)) then
        local tmpl = findDrink(entry.def.template)
        if not tmpl then return false, "template drink " .. tostring(entry.def.template) .. " not found" end
        local ok, err = pcall(function()
            local cls = StaticFindObject(DRINK_CLASS)
            local obj = valid(entry.obj) and entry.obj or StaticConstructObject(cls, tmpl:GetOuter(), FName("PNDM_Drink_" .. id), RF_PUBLIC_STANDALONE, 0, false, false, tmpl)
            if not valid(obj) then error("StaticConstructObject returned nothing") end
            entry.obj = obj
            obj.DrinkID = id
            obj.bIsEnabled = true
            applyDrinkFields(obj, entry.def, entry.modDir)
            -- A duplicated asset starts with an empty card pool (AdditionalSkills); an empty pool makes
            -- the game draw a blank card on drinking.  Copy the template's entries one by one (whole
            -- array writes are not supported).
            pcall(function()
                local from, to = tmpl.AdditionalSkills, obj.AdditionalSkills
                if to:GetArrayNum() == 0 then
                    for i = 1, from:GetArrayNum() do to:Add(from[i]) end
                end
            end)
            entry.initialized = true
        end)
        if not ok then return false, tostring(err) end
    end
    local ok, err = pcall(function()
        if not mapHas(pp.DrinkCache, id) then pp.DrinkCache:Add(id, entry.obj) end
        if not mapHas(pp.DrinkCache, id) then error("custom drink is missing from DrinkCache") end
    end)
    if not ok then return false, tostring(err) end
    return true
end

local function unlockDrink(entry)
    local pp = progress()
    if not pp or not valid(entry.obj) then return false end
    if not entry.def.unlock then return true end
    local ok = pcall(function()
        if not pp:IsDrinkUnlocked(entry.obj) then pp:UnlockDrink(entry.obj) end
    end)
    return ok
end

---------------------------------------------------------------------------------------------------
-- tricks (the game calls them "skill items"; the player-facing name is "trick"/"card")
---------------------------------------------------------------------------------------------------
local function findTrick(id)
    local c = S.tricks[id]
    if c and valid(c.obj) then return c.obj end
    for _, d in ipairs(FindAllOf("BCS_SkillItemDataAsset") or {}) do
        if valid(d) then
            local okId, sid = pcall(function() return d.SkillItemID end)
            if okId and sid == id then
                local n = fullName(d) or ""
                local pkg, nm = n:match("/(DA_SkillItem%w*_%d+)%.(DA_SkillItem%w*_%d+)$")
                if pkg and pkg == nm then return d end
            end
        end
    end
    return nil
end

-- Walks SkillDataMap -> RankDataMap and calls fn(rankNumber(1-based), rankData, skillData).
local function eachRank(obj, fn)
    obj.SkillDataMap:ForEach(function(k, v)
        local sd = v:get()
        sd.RankDataMap:ForEach(function(rk, rv)
            fn(rk:get() + 1, rv:get(), sd, tostring(k:get()))
        end)
    end)
end

local function resolveModPath(modDir, path)
    if modDir and not path:match("^[A-Za-z]:") and not path:match("^/") then return modDir .. path end
    return path
end

local function loadTrickTexture(path, fallback, modDir)
    local cache = {}
    local function tryLoad(p)
        if type(p) ~= "string" or p == "" then return nil end
        local full = resolveModPath(modDir, p)
        if cache[full] ~= nil then return cache[full] or nil end
        local tex, err = M.assets.texture(full)
        cache[full] = tex or false
        if not tex then warn("trick art (%s): %s", tostring(p), tostring(err)) end
        return tex
    end
    return tryLoad(path) or tryLoad(fallback)
end

local function setRankIconArray(sd, rankTextures, set)
    local arr = sd.Icons
    if arr == nil then return end
    local n = arr:GetArrayNum()
    local fallbackTex = rankTextures[1] or rankTextures[2] or rankTextures[3] or rankTextures[4]
    for r = 1, 4 do
        local tex = rankTextures[r] or fallbackTex
        if tex then
            if r <= n then
                set(arr, r, tex, "rank icon " .. r)
            else
                while arr:GetArrayNum() < r - 1 do
                    arr[arr:GetArrayNum() + 1] = fallbackTex or tex
                end
                arr[arr:GetArrayNum() + 1] = tex
                n = arr:GetArrayNum()
            end
        end
    end
end

local NEUTRAL_EFFECT_CLASSES = {
    -- An active trick effect whose only parameter is a signed alcohol delta; Value=0 is a no-op.
    "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/BP_SkillEffect_AddAlcoholToPlayer.BP_SkillEffect_AddAlcoholToPlayer_C",
    -- Fallback active effect: an empty card-draw list draws nothing.
    "/Game/Bacchus/Gameplay/MainGame/SkillItem/Skill/BP_SkillEffect_AddDrawCard.BP_SkillEffect_AddDrawCard_C",
}
local function findNeutralSourceEffect()
    local source, sourceClass
    for _, card in ipairs(FindAllOf("BCS_SkillItemDataAsset") or {}) do
        if valid(card) then
            local fn = fullName(card) or ""
            if not fn:find("Default__", 1, true) and fn:find("DA_SkillItemV2_", 1, true) then
                pcall(function()
                    card.SkillDataMap:ForEach(function(_, v)
                        if source then return end
                        local sd = v:get()
                        sd.RankDataMap:ForEach(function(_, rv)
                            if source then return end
                            local arr = rv:get().SkillEffects
                            for i = 1, arr:GetArrayNum() do
                                local e = arr[i]
                                if valid(e) then
                                    local cn = e:GetClass():GetFName():ToString()
                                    if cn == "BP_SkillEffect_AddAlcoholToPlayer_C" then
                                        source = e
                                        pcall(function() sourceClass = e:GetClass() end)
                                        return
                                    end
                                end
                            end
                        end)
                    end)
                end)
            end
            if source then break end
        end
    end
    return source, sourceClass
end
local function neutralEffectObject(obj, rank)
    local source, sourceClass = findNeutralSourceEffect()
    local cls = sourceClass
    if not valid(cls) then
        for _, classPath in ipairs(NEUTRAL_EFFECT_CLASSES) do
            local found = StaticFindObject(classPath)
            if not valid(found) then
                local loader = rawget(_G, "LoadAsset")
                if type(loader) == "function" then
                    local okLoad, loaded = pcall(loader, classPath)
                    if okLoad and valid(loaded) then found = loaded end
                end
            end
            if valid(found) then cls = found; break end
        end
    end
    if not valid(cls) then return nil end
    local outer = nil
    pcall(function() outer = obj:GetOuter() end)
    local template = valid(source) and source or nil
    local ok, eff = pcall(StaticConstructObject, cls, outer,
        FName("PNDM_NeutralEffect_" .. tostring(obj.SkillItemID or "x") .. "_" .. tostring(rank)),
        RF_PUBLIC_STANDALONE, 0, false, false, template)
    if not ok or not valid(eff) then return nil end
    pcall(function() eff.Value = 0 end)
    pcall(function() eff.RandomPercent = 0 end)
    pcall(function() eff.OwnerSkillItem = obj end)
    return eff
end

local function clearSkillEffects(arr)
    local guard = 0
    while guard < 256 do
        local n = 0
        pcall(function() n = arr:GetArrayNum() end)
        if type(n) ~= "number" or n <= 0 then break end
        local ok = pcall(function()
            if type(arr.RemoveAt) == "function" then arr:RemoveAt(0)
            else arr[1] = nil end
        end)
        if not ok then break end
        local n2 = 0
        pcall(function() n2 = arr:GetArrayNum() end)
        if type(n2) ~= "number" or n2 >= n then break end
        guard = guard + 1
    end
end

local function applyTrickFields(obj, f, modDir, set)
    set = set or assign
    if f.name then
        set(obj, "ItemName", FText(f.name))
        obj.SkillDataMap:ForEach(function(k, v) set(v:get(), "SkillName", FText(f.name), "skill:" .. tostring(k:get())) end)
    end
    if f.drawRate then set(obj, "RandomDrawRate", f.drawRate) end
    if f.special ~= nil then set(obj, "bIsSpecial", f.special) end
    if f.requiredAlcohol ~= nil then
        local base = defs.requiredAlcoholForRank(f.requiredAlcohol, 1)
        if base then set(obj, "RequiredAlcohol", base) end
        local arr = obj.RankRequiredAlcohol
        local n = arr:GetArrayNum()
        local targetCount = type(f.requiredAlcohol) == "table" and math.max(n, 4) or n
        for i = 1, targetCount do
            local v = defs.requiredAlcoholForRank(f.requiredAlcohol, i)
            if v then
                if i <= n then
                    set(arr, i, v, "rank alcohol")
                else
                    arr[arr:GetArrayNum() + 1] = v
                    n = arr:GetArrayNum()
                end
            end
        end
    end
    if f.rankArt or f.icon or f.fallback then
        local rankTextures = {}
        if type(f.rankArt) == "table" then
            for r = 1, 4 do
                local p = f.rankArt[r] or f.rankArt[tostring(r)] or f.icon
                if p or f.fallback then
                    rankTextures[r] = loadTrickTexture(p, f.fallback, modDir)
                end
            end
        elseif f.icon or f.fallback then
            local tex = loadTrickTexture(f.icon, f.fallback, modDir)
            if tex then
                for r = 1, 4 do rankTextures[r] = tex end
            end
        end
        local primary = rankTextures[1] or rankTextures[2] or rankTextures[3] or rankTextures[4]
        if primary then
            set(obj, "Icon", primary)
            obj.SkillDataMap:ForEach(function(_, v)
                setRankIconArray(v:get(), rankTextures, set)
            end)
        end
    end
    if f.background then
        local bgTex = loadTrickTexture(f.background, nil, modDir)
        if bgTex then pcall(function() obj.DescriptionImage = bgTex end) end
    end
    if f.description or f.params or f.rankParams or f.neutralize then
        eachRank(obj, function(rank, rd, sd, skill)
            if f.description then
                local d = defs.descriptionForRank(f.description, rank)
                if d then set(rd, "SkillDescriptionMain", FText(d), skill .. ":rank:" .. rank) end
            end
            if f.neutralize then
                pcall(function() sd.bForceMoveToSelectGlass = false end)
                pcall(function() sd.SkillScript = nil end)
                pcall(function() sd.ReactionScript = nil end)
                pcall(function() sd.AfterCheerScript = nil end)
                local arr = rd.SkillEffects
                if arr then
                    local harm = neutralEffectObject(obj, rank)
                    if harm then
                        clearSkillEffects(arr)
                        local okAdd = pcall(function() arr:Add(harm) end)
                        if not okAdd then
                            pcall(function() arr[arr:GetArrayNum() + 1] = harm end)
                        end
                    else
                        clearSkillEffects(arr)
                    end
                end
            else
                local n = rd.SkillEffects:GetArrayNum()
                for i = 1, n do
                    local e = rd.SkillEffects[i]
                    if valid(e) then
                        for k, v in pairs(f.params or {}) do pcall(function() set(e, k, v, skill .. ":rank:" .. rank .. ":effect:" .. i) end) end
                        local rp = f.rankParams and (f.rankParams[rank] or f.rankParams[tostring(rank)])
                        for k, v in pairs(rp or {}) do pcall(function() set(e, k, v, skill .. ":rank:" .. rank .. ":effect:" .. i) end) end
                    end
                end
            end
        end)
    end
end

local function realizeTrick(id, entry)
    local pp = progress()
    if not pp then return false, "game not ready" end
    -- Same two retried steps as realizeDrink: build once, (re)add to SkillItemCache when possible.
    if not (entry.initialized and valid(entry.obj)) then
        local tmpl = findTrick(entry.def.template)
        if not tmpl then return false, "template trick " .. tostring(entry.def.template) .. " not found" end
        local ok, err = pcall(function()
            local cls = StaticFindObject(TRICK_CLASS)
            -- constructing from a template deep-copies the instanced effect objects, so edits never touch the original
            local obj = valid(entry.obj) and entry.obj or StaticConstructObject(cls, tmpl:GetOuter(), FName("PNDM_Trick_" .. id), RF_PUBLIC_STANDALONE, 0, false, false, tmpl)
            if not valid(obj) then error("StaticConstructObject returned nothing") end
            entry.obj = obj
            obj.SkillItemID = id
            obj.bIsEnabled = true
            applyTrickFields(obj, entry.def, entry.modDir)
            entry.initialized = true
        end)
        if not ok then return false, tostring(err) end
    end
    local ok, err = pcall(function()
        if not mapHas(pp.SkillItemCache, id) then pp.SkillItemCache:Add(id, entry.obj) end
        if not mapHas(pp.SkillItemCache, id) then error("custom card is missing from SkillItemCache") end
    end)
    if not ok then return false, tostring(err) end
    ensureCardHeaderHook()
    ensureMenuHook()
    return true
end

local function unlockTrick(entry)
    local pp = progress()
    if not pp or not valid(entry.obj) then return false end
    if not entry.def.unlock then return true end
    local ok = pcall(function()
        if not arrayContains(pp.UnlockedSkillItems, entry.obj) then
            pp.UnlockedSkillItems[pp.UnlockedSkillItems:GetArrayNum() + 1] = entry.obj
        end
    end)
    return ok
end

---------------------------------------------------------------------------------------------------
-- rules
---------------------------------------------------------------------------------------------------
-- Pin engine writes to the patch that applied them. Struct views can be
-- transient, so rollback resolves the owning object before using a view.
local patchSlots, patchDefinitions = {}, {}
local function patchField(patch, owner, target, field, value, identity)
    local address = owner:GetAddress()
    local targets = patchSlots[address] or {}
    patchSlots[address] = targets
    local slots = targets[identity] or {}
    targets[identity] = slots
    return ownership.patch(patch.undo, slots, field,
        function() return target[field] end,
        function(previous)
            if valid(owner) then
                target[field] = previous
                local kind = type(previous)
                if (kind == "boolean" or kind == "number" or kind == "string") and target[field] ~= previous then
                    return false, tostring(field) .. " read-back differs"
                end
            end
        end, value)
end

local function applyRules()
    local assets = FindAllOf("BCS_MainGameRuleDataAsset") or {}
    local mg = mainGame()
    for name, patch in pairs(S.rules) do
        local r = defs.RULES[name]
        local function apply(a)
            if not valid(a) then return end
            local ok, err = pcall(function()
                local target = r.kind == "hard" and a.HardModifiers or a
                local address = a:GetAddress()
                if not patch.applied[address] then
                    patch.applied[address] = true
                    patchField(patch, a, target, r.prop, patch.value, r.kind)
                else
                    target[r.prop] = patch.value
                end
            end)
            if not ok then warn("rule %s: %s", name, tostring(err)) end
        end
        if r.kind == "state" then apply(mg)
        else for _, a in ipairs(assets) do apply(a) end end
    end
end

local function applyPatch(entry, obj, apply)
    if entry.done or not obj then return end
    entry.done = true
    local ok, err = pcall(apply, obj, entry.fields, entry.modDir, function(target, field, value, identity)
        local ok, err = patchField(entry, obj, target, field, value, identity or "object")
        if ok == false then error(err, 0) end
    end)
    if not ok then warn("asset patch: %s", tostring(err)) end
end

---------------------------------------------------------------------------------------------------
-- realisation of everything registered so far (idempotent)
---------------------------------------------------------------------------------------------------
local function realizeAll()
    local anyFail = false
    for id, e in pairs(S.drinks) do
        local ok, err = realizeDrink(id, e)
        if ok then unlockDrink(e) else anyFail = true; if not e.warned then e.warned = true; warn("drink %d not ready: %s", id, tostring(err)) end end
    end
    for id, e in pairs(S.tricks) do
        local ok, err = realizeTrick(id, e)
        if ok then unlockTrick(e) else anyFail = true; if not e.warned then e.warned = true; warn("trick %d not ready: %s", id, tostring(err)) end end
    end
    for id, p in pairs(S.drinkPatches) do
        local d = findDrink(id)
        applyPatch(p, d, applyDrinkFields)
    end
    for id, p in pairs(S.trickPatches) do
        local t = findTrick(id)
        applyPatch(p, t, applyTrickFields)
    end
    applyRules()
    return not anyFail
end

local RETRY_MS, RETRY_MAX = 5000, 120 -- up to 10 minutes of retries while the game has not filled its caches

local scheduleRealize
local function retryRealize()
    if S.retrying then return end
    if (S.retries or 0) >= RETRY_MAX or type(ExecuteWithDelay) ~= "function" then return end
    S.retrying = true
    S.retries = (S.retries or 0) + 1
    ExecuteWithDelay(RETRY_MS, function() S.retrying = false scheduleRealize() end)
end

scheduleRealize = function()
    gameThread(function()
        local ok, all = pcall(realizeAll)
        if not ok then warn("realize failed: %s", tostring(all)) return end
        if all then S.retries = 0 else retryRealize() end
    end)
end

---------------------------------------------------------------------------------------------------
-- central hooks -> events
---------------------------------------------------------------------------------------------------
local bus
local HOOKS -- defined below
local phases -- api.game_phases tracker, created on the first phase/status subscription

local function ensurePhases()
    if phases then return phases end
    if type(RegisterHook) ~= "function" then return nil end
    phases = phasesMod.new({
        registerHook = RegisterHook,
        bus = bus,
        getState = M.state,
        warn = warn,
    })
    phases:install()
    return phases
end

function M.phase()
    return phases and phases:phase() or nil
end

local function hookOnce(path, pre, post)
    if S.hooked[path] ~= nil then return S.hooked[path] end
    if type(RegisterHook) ~= "function" then S.hooked[path] = false return false end
    local ok, err = pcall(RegisterHook, path, pre or function() end, post)
    S.hooked[path] = ok and true or false
    if not ok then warn("cannot hook %s: %s", path, tostring(err):match("[^\n]*")) end
    return ok
end

local function param(p)
    if p == nil then return nil end
    local ok, v = pcall(function() return p:get() end)
    return ok and v or nil
end

-- object parameters: RemoteUnrealParam:get() may return another wrapper that needs a second get()
local function objParam(p)
    local v = param(p)
    if v ~= nil and not valid(v) then pcall(function() v = v:get() end) end
    return v
end

local function drinkInfo(d)
    if not valid(d) then return nil end
    local ok, info = pcall(function()
        return { id = d.DrinkID, name = text(d.DrinkName), alcohol = d.Alcohol, tp = d.TP, special = d.bIsSpecial }
    end)
    return ok and info or nil
end

local function drinkHookObject(value)
    if valid(value) then return value end
    return objParam(value)
end

local function drinkHookList(arg)
    local value = valid(arg) and arg or param(arg) or arg
    local single = drinkInfo(valid(value) and value or param(value))
    if single and type(single.id) == "number" then return { single } end

    local list = {}
    local ok, count = pcall(function() return value:GetArrayNum() end)
    if not ok or type(count) ~= "number" or not math.tointeger(count) or count <= 0 then return list end
    for i = 1, count do
        local read, item = pcall(function() return value[i] end)
        local info = read and drinkInfo(drinkHookObject(item))
        if info and type(info.id) == "number" then list[#list + 1] = info end
    end
    return list
end

local function drinkerAddress(comp)
    if not valid(comp) then return nil end
    local ok, addr = pcall(function() return comp:GetAddress() end)
    return ok and addr or nil
end

local function isDrinker(address, class)
    if not address then return false end
    local ok, matches = pcall(function()
        local actor = FindFirstOf(class)
        return valid(actor) and drinkerAddress(actor.DrinkerStatus) == address
    end)
    return ok and matches
end

local function drinkerAlcohol(comp)
    if not valid(comp) then return nil end
    local ok, value = pcall(function() return comp.AlcoholCurrent end)
    if ok and type(value) == "number" then return value end
end

local function trickInfo(t)
    if not valid(t) then return nil end
    local ok, info = pcall(function() return { id = t.SkillItemID, name = text(t.ItemName) } end)
    return ok and info or nil
end

function M.state()
    local st = { inGame = false }
    local pp = progress()
    if not pp then return st end
    local function try(f) local ok, v = pcall(f) if ok then return v end return nil end
    st.coins = try(function() return pp:GetCoin() end)
    st.level = try(function() return pp:GetCurrentGameLevel() end)
    st.round = try(function() return pp:GetCurrentRoundIndex() end)
    st.lifePoints = try(function() return pp:GetLP() end)
    st.alcoholMax = try(function() return pp:GetAlcoholMax() end)
    st.handLimit = try(function() return pp:GetHandLimit() end)
    st.playerLevel = try(function() return pp:GetPlayerLevel() end)
    st.difficulty = try(function() local d = pp:GetDifficulty() return d == 1 and "hard" or "normal" end)
    st.challenge = try(function() return pp:IsInChallengeMode() end)
    st.tricks = {}
    pcall(function()
        local arr = pp.CurrentSkillItems
        for i = 1, arr:GetArrayNum() do
            local ti = trickInfo(arr[i])
            if ti then st.tricks[#st.tricks + 1] = ti end
        end
    end)
    local mg = mainGame()
    if mg then
        st.turn = try(function() return mg.CurrentTurn end)
        st.inGame = try(function() return valid(mg.MainGameRule) or valid(mg.Player) or valid(mg.Bartender) end) or false
    end
    local pl = (mg and try(function() return valid(mg.Player) and mg.Player or nil end))
        or findLive("BCS_Drinker_Player", function(o) return try(function() return valid(o.DrinkerStatus) end) == true end)
    local fam = (mg and try(function() return valid(mg.Bartender) and mg.Bartender or nil end))
        or findLive("BCS_Drinker_Bartender", function(o) return try(function() return valid(o.DrinkerStatus) end) == true end)
    if valid(pl) then st.player = try(function() local s = pl.DrinkerStatus return valid(s) and { alcohol = s.AlcoholCurrent, max = s.AlcoholMax } or nil end) end
    if valid(fam) then st.fam = try(function() local s = fam.DrinkerStatus return valid(s) and { alcohol = s.AlcoholCurrent, max = s.AlcoholMax } or nil end) end
    if not st.inGame and st.player ~= nil and st.fam ~= nil then
        st.inGame = true
    end
    return st
end

-- Display-side replacement: the dialogue widget (WB_MainGame_DialogueText_C) shows a line when its
-- OnChangedCurrentDialogueText_Event runs; we run it again with the replacement shortly after the game did.
function M.showDialogueText(str)
    local function apply()
        for _, w in ipairs(FindAllOf("WB_MainGame_DialogueText_C") or {}) do
            pcall(function()
                -- only the live instance has its TextBlocks bound (others are templates inside other widgets)
                if valid(w) and valid(w.TextBlock_1Line) then w:OnChangedCurrentDialogueText_Event(FText(str)) end
            end)
        end
    end
    if type(ExecuteWithDelay) == "function" then
        ExecuteWithDelay(150, function() ExecuteInGameThread(apply) end)
    else
        apply()
    end
end

-- Custom card header: the shared dialogue widget keeps its category label in Text_Type;
-- for a registered custom card that header should show the card's own name instead.
local cardHeaderFallbacks = {}
local function readBlockText(block)
    if not valid(block) then return nil end
    local ok, t = pcall(function() return block:GetText() end)
    if ok and t ~= nil then
        local ok2, s = pcall(function() return t:ToString() end)
        if ok2 and type(s) == "string" then return s end
    end
    local ok3, s3 = pcall(function() return text(block.Text) end)
    if ok3 and type(s3) == "string" and s3 ~= "" then return s3 end
    return nil
end
local function writeBlockText(block, value)
    if not valid(block) then return false end
    local ok = pcall(function() block:SetText(FText(value)) end)
    if ok then return true end
    return pcall(function() block.Text = FText(value) end)
end
local function cardHeaderName(obj)
    if not valid(obj) then return nil end
    local id
    pcall(function() id = obj.SkillItemID end)
    local entry = id and S.tricks[id]
    if not entry then return nil end
    -- A custom card may be an instance rebuilt from the registration; accept any live object
    -- carrying the registered id rather than requiring identity with entry.obj.
    local fn = fullName(obj) or ""
    if entry.obj ~= nil and valid(entry.obj) and obj:GetAddress() ~= entry.obj:GetAddress() then
        if not fn:find("PNDM_Trick_" .. tostring(id), 1, true) then return nil end
    end
    local name = text(obj.ItemName)
    if name == nil or name == "" then name = entry.def.name end
    return name, id
end
local function syncCardHeader(selfParam, obj)
    local self = selfParam
    if not valid(self) then self = objParam(selfParam) end
    if not valid(self) then return end
    local block
    pcall(function() block = self.Text_Type end)
    if not valid(block) then return end
    local addr
    pcall(function() addr = self:GetAddress() end)
    local key = tostring(addr or self)
    local name = cardHeaderName(obj)
    local orig = readBlockText(block)
    if cardHeaderFallbacks[key] == nil then
        local original = orig
        if original ~= nil then cardHeaderFallbacks[key] = original end
    end
    local target = name or cardHeaderFallbacks[key]
    if target == nil then return end
    writeBlockText(block, target)
end

local headerPollPending = false
local headerPollActive = false
ensureCardHeaderHook = function()
    -- Install once a battle phase exists; installing on the title screen binds a UFunction on a
    -- pre-level instance and becomes stale when the level loads.
    local ph
    if type(M.phase) == "function" then
        local ok, value = pcall(M.phase)
        if ok then ph = value end
    end
    if not ph then
        if headerPollActive then return false end
        if not headerPollPending and type(ExecuteWithDelay) == "function" then
            headerPollPending = true
            ExecuteWithDelay(500, function()
                headerPollPending = false
                headerPollActive = true
                local ok = pcall(function()
                    if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(ensureCardHeaderHook) else ensureCardHeaderHook() end
                end)
                headerPollActive = false
                if not ok then warn("card header poll failed") end
            end)
        end
        return false
    end
    return hookOnce("/Game/Bacchus/Art/UI/Common/WB_CommonDialogue.WB_CommonDialogue_C:Change By SkillItem",
        function(self, item)
            syncCardHeader(self, objParam(item))
        end,
        function(self, item)
            syncCardHeader(self, objParam(item))
        end)
end

local menuHookInstalled = false
local menuPatchScheduled = false
local function patchTrickListWidgets()
    for _, lw in ipairs(FindAllOf("BCS_TrickListWidget") or {}) do
        if valid(lw) and not isCDO(lw) then
            local cards
            pcall(function() cards = lw.Cards end)
            if cards ~= nil then
                local seen, existing = {}, {}
                local n = 0
                pcall(function() n = cards:GetArrayNum() end)
                for i = 1, n do
                    local cw, cwRaw
                    pcall(function() cwRaw = cards[i]; cw = cwRaw end)
                    if cwRaw ~= nil then
                        pcall(function() if type(cwRaw.get) == "function" then cw = cwRaw:get() end end)
                        if not valid(cw) then cw = cwRaw end
                    end
                    local item = nil
                    if valid(cw) then
                        pcall(function() item = cw.SkillItem end)
                        if not valid(item) then pcall(function() item = cw:GetSkillItem() end) end
                        local cf = fullName(cw) or ""
                        local cid = cf:match("PNDM_MenuCard_(%d+)")
                        if cid then existing[tonumber(cid)] = true end
                    end
                    if valid(item) then
                        local sid
                        pcall(function() sid = item.SkillItemID end)
                        if sid then existing[sid] = true end
                    end
                end
                local cardClass
                pcall(function() cardClass = lw.CardClass end)
                if not valid(cardClass) then
                    local sf = rawget(_G, "StaticFindObject")
                    if type(sf) == "function" then pcall(function() cardClass = sf("/Game/Bacchus/Art/UI/GameMenu/WB_TrickList_Card.WB_TrickList_Card_C") end) end
                end
                if valid(cardClass) then
                    local tree
                    pcall(function() tree = lw.WidgetTree end)
                    local row
                    pcall(function() row = lw.BottomRow end)
                    if not valid(row) then pcall(function() row = lw.TopRow end) end
                    for id, entry in pairs(S.tricks) do
                        if valid(entry.obj) and not existing[id] then
                            local card
                            if valid(tree) and type(tree.ConstructWidget) == "function" then
                                local ok, res = pcall(function()
                                    return tree:ConstructWidget(cardClass, "PNDM_MenuCard_" .. tostring(id))
                                end)
                                if ok and valid(res) then card = res end
                            end
                            if not valid(card) then
                                local ok, res = pcall(StaticConstructObject, cardClass, lw)
                                if ok and valid(res) then card = res end
                            end
                            if valid(card) then
                                local back
                                pcall(function() back = lw.CardBackTexture end)
                                if type(back) == "string" then
                                    local sf = rawget(_G, "StaticFindObject")
                                    if type(sf) == "function" then
                                        local okb, objb = pcall(sf, back)
                                        if okb and valid(objb) then back = objb end
                                    end
                                elseif back ~= nil and not valid(back) then
                                    local getter
                                    pcall(function() getter = back.Get end)
                                    if type(getter) == "function" then pcall(function() back = back:Get() end) end
                                end
                                local okTrick = pcall(function() card:SetTrick(entry.obj, false, valid(back) and back or nil) end)
                                if not okTrick then
                                    pcall(function() card:SetTrick(entry.obj, false) end)
                                end
                                if valid(row) then
                                    local rowClass = fullName(row) or ""
                                    local added = false
                                    if rowClass:find("HorizontalBox", 1, true) then
                                        added = pcall(function() row:AddChildToHorizontalBox(card) end)
                                    elseif rowClass:find("VerticalBox", 1, true) then
                                        added = pcall(function() row:AddChildToVerticalBox(card) end)
                                    end
                                    if not added then pcall(function() row:AddChild(card) end) end
                                end
                                local addedArr = pcall(function() cards:Add(card) end)
                                if not addedArr then
                                    pcall(function() cards[cards:GetArrayNum() + 1] = card end)
                                end
                                existing[id] = true
                            end
                        end
                    end
                end
            end
        end
    end
end
local function scheduleMenuPatch()
    if menuPatchScheduled then return end
    menuPatchScheduled = true
    local function run()
        menuPatchScheduled = false
        local ok, err = pcall(patchTrickListWidgets)
        if not ok then warn("menu patch failed: %s", tostring(err)) end
    end
    if type(ExecuteWithDelay) == "function" then
        ExecuteWithDelay(50, function()
            if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(run) else run() end
        end)
    else run() end
end
ensureMenuHook = function()
    if menuHookInstalled then return end
    local ok = hookOnce("/Script/Bacchus.BCS_GameMenuWidget:OpenTrickList", nil, function()
        scheduleMenuPatch()
    end)
    if ok then menuHookInstalled = true end
end

HOOKS = {
    gameStart = function()
        hookOnce("/Script/Bacchus.BCS_MainGameSubsystem:Start", function(self)
            captureMainGame(self)
            scheduleRealize()
        end, function(self)
            captureMainGame(self)
            applyRules()
            bus.emit("gameStart", M.state())
        end)
    end,
    roundChange = function()
        hookOnce("/Script/Bacchus.BCS_PlayerProgressSubsystem:SetCurrentRoundIndex", nil, function(_, idx)
            bus.emit("roundChange", param(idx))
        end)
    end,
    turnStart = function()
        hookOnce("/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck", nil, function(self)
            captureMainGame(self)
            bus.emit("turnStart", M.state())
        end)
    end,
    drink = function()
        -- `BCS_DrinkerStatusComponent:Drink` is called natively by the game (never through the event
        -- path), so it cannot be hooked.  The main-game subsystem announces every drink with
        -- On{Player,Bartender}DrinkedForAchievement(LastDrink: TArray<DrinkData>) instead.
        local function emitter(who)
            return function(self, lastDrink)
                captureMainGame(self)
                local list = {}
                pcall(function()
                    local arr = param(lastDrink)
                    for i = 1, arr:GetArrayNum() do
                        local di = drinkInfo(arr[i])
                        if di then list[#list + 1] = di end
                    end
                end)
                bus.emit("drink", { who = who, drinks = list })
            end
        end
        hookOnce("/Script/Bacchus.BCS_MainGameSubsystem:OnPlayerDrinkedForAchievement", emitter("player"))
        hookOnce("/Script/Bacchus.BCS_MainGameSubsystem:OnBartenderDrinkedForAchievement", emitter("fam"))
    end,
    reroll = function()
        -- the bar's reroll button (Blueprint function; the class loads with the run, so retry until it hooks)
        local path = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_PlayDrinkToBoard.GA_MainGameState_PlayDrinkToBoard_C:Reroll"
        local attempts = 0
        local function try()
            if hookOnce(path, nil, function() bus.emit("reroll", M.state()) end) then return end
            S.hooked[path] = nil
            attempts = attempts + 1
            if attempts < 60 and type(ExecuteWithDelay) == "function" then
                ExecuteWithDelay(3000, function() gameThread(try) end)
            end
        end
        try()
    end,
    coinsChanged = function()
        hookOnce("/Script/Bacchus.BCS_PlayerProgressSubsystem:AddCoin", nil, function(_, delta)
            local pp = progress()
            local total = pp and select(2, pcall(function() return pp:GetCoin() end))
            local d = param(delta)
            local source = phases and phases:coinSource(d) or phasesMod.coinSource(d, {})
            bus.emit("coinsChanged", d, total, source)
        end)
    end,
    dialogue = function()
        local lastReqId, lastText, lastSpeaker, lastSource, lastAt = nil, nil, nil, nil, -1
        local function emitLine(source, t, speaker, reqId)
            if type(t) ~= "string" or t == "" then return end
            local now = os.clock()
            if source ~= lastSource then
                if reqId and reqId ~= 0 and reqId == lastReqId and t == lastText and (now - lastAt) < 0.25 then
                    return
                end
                if not reqId and t == lastText and (speaker == "" or speaker == lastSpeaker or lastSpeaker == "") and (now - lastAt) < 0.25 then
                    return
                end
            end
            lastReqId, lastText, lastSpeaker, lastSource, lastAt = reqId, t, speaker, source, now
            local _, replacement = bus.emit("dialogue", t, speaker)
            if replacement then M.showDialogueText(replacement) end
        end
        local function makeHandler(source)
            return function(_, req)
                local r = param(req)
                if not r then return end
                local ok, t, speaker = pcall(function() return text(r.Text), r.Speaker:ToString() end)
                if not ok then return end
                local okId, reqId = pcall(function() return r.RequestID end)
                if not okId or type(reqId) ~= "number" then reqId = nil end
                emitLine(source, t, speaker, reqId)
            end
        end
        local function makeTextHandler(source)
            return function(_, textParam, reqIdParam)
                local raw = param(textParam)
                if raw == nil then return end
                local ok, t = pcall(text, raw)
                if not ok then return end
                local reqId = nil
                if reqIdParam ~= nil then
                    local okId, v = pcall(param, reqIdParam)
                    if okId and type(v) == "number" then reqId = v end
                end
                emitLine(source, t, "", reqId)
            end
        end
        hookOnce("/Script/Bacchus.BCS_MainGameSubsystem:RelayDialogueRequestChanged", makeHandler("relay"))
        hookOnce("/Script/Bacchus.BCS_DialogueSubsystem:ChangeCurrentDialogueForRequest", makeHandler("subsystem"))
        hookOnce("/Script/Bacchus.BCS_DialogueSubsystem:ChangeCurrentDialogueText", makeTextHandler("subsystemText"))
        hookOnce("/Script/Bacchus.BCS_DialogueSubsystem:ChangeCurrentDialogueTextForRequest", makeTextHandler("subsystemTextReq"))
    end,
    trickUsed = function()
        -- object parameters are only readable in the PRE callback (post callbacks get nil)
        local lastEmit = {}
        local function emitTrick(item, source)
            local v = param(item)
            if v ~= nil and not valid(v) then pcall(function() v = v:get() end) end
            local info = trickInfo(v)
            if not info then log.warn("[game] trickUsed: unreadable param (%s)", type(v)) return end
            local now = os.clock()
            local prev = lastEmit[info.id]
            if prev and (now - prev) < 0.25 then return end
            lastEmit[info.id] = now
            bus.emit("trickUsed", info)
        end
        hookOnce("/Script/Bacchus.BCS_MainGameSubsystem:NotifyTrickUsed", function(_, item)
            emitTrick(item, "notify")
        end)
        -- Blueprint card selection path: GA_MainGameState_SelectTrickCard.OnSelected_Card(SkillItemData)
        -- fires when the player actually plays a card in battle.
        hookOnce("/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:OnSelected_Card",
            function(_, item)
                emitTrick(item, "selected")
            end)
    end,
    lifeLost = function()
        hookOnce("/Script/Bacchus.BCS_PlayerProgressSubsystem:DecreaseLP", nil, function()
            bus.emit("lifeLost", M.state())
        end)
    end,
    levelChange = function()
        hookOnce("/Script/Bacchus.BCS_PlayerProgressSubsystem:SetCurrentGameLevel", nil, function(_, lv)
            bus.emit("levelChange", param(lv))
        end)
    end,
    -- phase/status tracker: one shared installer feeds phase, alcoholChanged, cardTierChanged,
    -- ruleChanged and battleEnd (logic in api.game_phases).
    phase = function() ensurePhases() end,
    alcoholChanged = function() ensurePhases() end,
    cardTierChanged = function() ensurePhases() end,
    ruleChanged = function() ensurePhases() end,
    battleEnd = function() ensurePhases() end,
}

-- [drinks-ext] "lineup" is emitted by api/game_drinks_ext.lua from a SetupDrinkDeck hook (best effort).
M.EVENTS = { "gameStart", "roundChange", "turnStart", "drink", "coinsChanged", "dialogue", "trickUsed", "lifeLost", "levelChange",
    "phase", "alcoholChanged", "cardTierChanged", "ruleChanged", "battleEnd", "lineup", "reroll" }
-- events whose underlying hook has been exercised in a real game session
M.VERIFIED_EVENTS = { drink = true, gameStart = true, roundChange = true, turnStart = true, coinsChanged = true, dialogue = true, trickUsed = true, lifeLost = true, levelChange = true, reroll = true }

bus = events.new({
    onError = function(owner, name, err) log.error("[%s] error in game event '%s': %s", tostring(owner), name, tostring(err)) end,
    onFirst = function(name) if HOOKS[name] then HOOKS[name]() end end,
})
M.bus = bus

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
function M.forMod(modInfo, api)
    local id, dir = modInfo.id, modInfo.dir
    local alive = ownership.aliveFn(modInfo)
    local g = { apiVersion = M.apiVersion, events = M.EVENTS, ruleNames = defs.ruleNames }
    -- Data-conflict registry (core.conflicts): claims are recorded even when the registration is rejected.
    local conflicts = api and api.shared and api.shared.conflicts
    local function claim(kind, key)
        if conflicts then
            conflicts.claim(kind, key, id)
            ownership.defer(modInfo, "release " .. kind .. " claim", function()
                conflicts.release(kind, key, id)
            end)
        end
    end


    local function removeArrayIdentity(arr, obj)
        if not arr or not valid(obj) then return true end
        local target
        pcall(function() target = obj:GetAddress() end)
        if target == nil then return true end
        local n = 0
        pcall(function() n = arr:GetArrayNum() end)
        for i = n, 1, -1 do
            local item
            local same = false
            pcall(function() item = arr[i] end)
            pcall(function() same = valid(item) and item:GetAddress() == target end)
            if same then
                local removed = false
                pcall(function()
                    if type(arr.RemoveAt) == "function" then
                        removed = arr:RemoveAt(i - 1) == true
                    end
                end)
                if not removed then
                    pcall(function() arr[i] = nil end)
                end
            end
        end
        local left = 0
        pcall(function() left = arr:GetArrayNum() end)
        for i = 1, left do
            local item, same = nil, false
            pcall(function() item = arr[i] end)
            pcall(function() same = valid(item) and item:GetAddress() == target end)
            if same then return false end
        end
        return true
    end

    local function ownRegistration(kind, records, key, entry)
        records[key] = entry
        ownership.defer(modInfo, kind .. " " .. tostring(key), function()
            if records[key] == entry then records[key] = nil end
            local ok, err = pcall(function()
                local obj = entry.obj
                if not valid(obj) then return end
                local disabled = pcall(function() obj.bIsEnabled = false end)
                if not disabled then error("could not disable custom asset") end
                local pp = progress()
                if not pp then return end
                local cache
                if kind == "drink registration" then
                    pcall(function() cache = pp.DrinkCache end)
                else
                    pcall(function() cache = pp.SkillItemCache end)
                end
                if cache ~= nil then
                    local exists = false
                    pcall(function() exists = cache:Find(key) ~= nil end)
                    if exists then
                        local rok, removed = pcall(function() return cache:Remove(key) end)
                        if not rok or removed == false then error("could not remove asset from cache") end
                        local still = false
                        pcall(function() still = cache:Find(key) ~= nil end)
                        if still then error("custom asset remains in cache after removal") end
                    end
                end
                local arr
                if kind == "drink registration" then
                    pcall(function() arr = pp.UnlockedDrinks end)
                else
                    pcall(function() arr = pp.UnlockedSkillItems end)
                end
                if not removeArrayIdentity(arr, obj) then
                    error("custom asset remains in unlocked list after removal")
                end
            end)
            if not ok then return false, tostring(err) end
            return true
        end)
    end

    local function ownPatch(records, key, entry)
        local slots = patchDefinitions[records] or {}
        patchDefinitions[records] = slots
        entry.undo = {}
        ownership.patch(entry.undo, slots, key, function() return records[key] end,
            function(value) records[key] = value end, entry)
        ownership.defer(modInfo, "game patch " .. tostring(key), function() return ownership.drain(entry.undo) end)
        return entry
    end

    local function fail(fmt, ...)
        local msg = string.format(fmt, ...)
        log.mod(id, "[game] %s", msg)
        return false, msg
    end

    -- Loads and decodes a JSON data file from the mod folder.
    function g.loadData(rel)
        local json = require("core.json")
        local src, err = api.fs.read(dir .. rel)
        if not src then return nil, "cannot read " .. dir .. rel .. " (" .. tostring(err) .. ")" end
        local v, jerr = json.decode(src)
        if v == nil then return nil, rel .. ": " .. tostring(jerr) end
        return v
    end

    local function loadList(rel, key)
        local data, err = g.loadData(rel)
        if not data then return nil, err end
        return defs.entriesFromJson(data, key)
    end

    ---------------- rules
    g.rules = {}
    function g.rules.set(name, value)
        if not alive() then return false, "mod is disabled" end
        local v, err = defs.checkRule(name, value)
        if v == nil then return fail("rules.set: %s", err) end
        claim("rule", name)
        ownPatch(S.rules, name, { value = v, applied = {}, mod = modInfo })
        gameThread(function() pcall(applyRules) end)
        return true
    end
    function g.rules.get(name)
        if not defs.RULES[name] then return nil, "unknown rule" end
        if S.rules[name] ~= nil then return S.rules[name].value end
        local a = (FindAllOf("BCS_MainGameRuleDataAsset") or {})[1]
        if not valid(a) then return nil, "game not ready" end
        local r = defs.RULES[name]
        local ok, v = pcall(function()
            if r.kind == "hard" then return a.HardModifiers[r.prop] end
            if r.kind == "state" then return 1.0 end
            return a[r.prop]
        end)
        if ok then return v end
        return nil, tostring(v)
    end
    function g.rules.clear(name)
        local patch = S.rules[name]
        if patch and patch.mod == modInfo then
            local ok, err = ownership.drain(patch.undo)
            if not ok then ownership.failed(modInfo, "rule " .. name, err) end
        end
    end
    g.rules.names = defs.ruleNames

    ---------------- drinks
    g.drinks = {}
    function g.drinks.add(def)
        if not alive() then return false, "mod is disabled" end
        local d, err = defs.normalizeDrink(def)
        if not d then return fail("drinks.add: %s", err) end
        claim("drink", d.id)
        if S.drinks[d.id] and S.drinks[d.id].modId ~= id then return fail("drinks.add: id %d is already used by mod %s", d.id, tostring(S.drinks[d.id].modId)) end
        local entry = { def = d, modId = id, modDir = dir, mod = modInfo, consumedToken = d.onConsumed and {} }
        ownRegistration("drink registration", S.drinks, d.id, entry)
        if d.onConsumed then HOOKS.drink() end
        local okNow, realized = pcall(realizeDrink, d.id, entry)
        if okNow and realized then pcall(unlockDrink, entry) end
        scheduleRealize()
        if bus.count("gameStart") == 0 then HOOKS.gameStart() end
        return true
    end
    function g.drinks.addFromFile(rel)
        local list, err = loadList(rel or "drinks.json", "drinks")
        if not list then return fail("drinks.addFromFile: %s", err) end
        local n = 0
        for i, def in ipairs(list) do
            local ok, e = g.drinks.add(def)
            if ok then n = n + 1 else log.mod(id, "drinks entry #%d skipped", i) end
        end
        return n
    end
    function g.drinks.modify(drinkId, patch)
        if not alive() then return false, "mod is disabled" end
        local p, err = defs.normalizeDrinkPatch(patch)
        if not p then return fail("drinks.modify: %s", err) end
        ownPatch(S.drinkPatches, drinkId, { fields = p, modDir = dir })
        scheduleRealize()
        if bus.count("gameStart") == 0 then HOOKS.gameStart() end
        return true
    end
    function g.drinks.list()
        local out = {}
        local seen = {}
        for _, d in ipairs(allDrinks()) do
            local n = fullName(d) or ""
            if n:find("/Gameplay/MainGame/Drink/", 1, true) then
                local info = drinkInfo(d)
                if info and not seen[info.id] then
                    seen[info.id] = true
                    info.custom = S.drinks[info.id] ~= nil
                    out[#out + 1] = info
                end
            end
        end
        for id2, c in pairs(S.drinks) do
            if not seen[id2] and valid(c.obj) then
                local info = drinkInfo(c.obj)
                if info then info.custom = true; seen[id2] = true; out[#out + 1] = info end
            end
        end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end
    function g.drinks.get(drinkId) local d = findDrink(drinkId); return d and drinkInfo(d) or nil end
    function g.drinks.unlock(drinkId)
        local d = findDrink(drinkId)
        local pp = progress()
        if not d or not pp then return false, "not found / game not ready" end
        local ok, err = pcall(function() pp:UnlockDrink(d) end)
        return ok, err and tostring(err) or nil
    end

    ---------------- tricks
    g.tricks = {}
    function g.tricks.add(def)
        if not alive() then return false, "mod is disabled" end
        local t, err = defs.normalizeTrick(def)
        if not t then return fail("tricks.add: %s", err) end
        claim("card", t.id)
        if S.tricks[t.id] and S.tricks[t.id].modId ~= id then return fail("tricks.add: id %d is already used by mod %s", t.id, tostring(S.tricks[t.id].modId)) end
        local entry = { def = t, modId = id, modDir = dir }
        ownRegistration("card registration", S.tricks, t.id, entry)
        local okNow, realized = pcall(realizeTrick, t.id, entry)
        if okNow and realized then pcall(unlockTrick, entry) end
        ensureCardHeaderHook()
        ensureMenuHook()
        scheduleRealize()
        if bus.count("gameStart") == 0 then HOOKS.gameStart() end
        return true
    end
    function g.tricks.addFromFile(rel)
        local list, err = loadList(rel or "cards.json", "cards")
        if not list then return fail("tricks.addFromFile: %s", err) end
        local n = 0
        for i, def in ipairs(list) do
            local ok = g.tricks.add(def)
            if ok then n = n + 1 else log.mod(id, "cards entry #%d skipped", i) end
        end
        return n
    end
    function g.tricks.modify(trickId, patch)
        if not alive() then return false, "mod is disabled" end
        local p, err = defs.normalizeTrickPatch(patch)
        if not p then return fail("tricks.modify: %s", err) end
        ownPatch(S.trickPatches, trickId, { fields = p, modDir = dir })
        scheduleRealize()
        if bus.count("gameStart") == 0 then HOOKS.gameStart() end
        return true
    end
    function g.tricks.list()
        local out = {}
        local seen = {}
        for _, tObject in ipairs(FindAllOf("BCS_SkillItemDataAsset") or {}) do
            if valid(tObject) then
                local enabled = true
                pcall(function() if tObject.bIsEnabled == false then enabled = false end end)
                if enabled then
                    local n = fullName(tObject) or ""
                    local pkg, nm = n:match("/(DA_SkillItem%w*_%d+)%.(DA_SkillItem%w*_%d+)$")
                    local custom = n:find("PNDM_Trick_", 1, true) ~= nil
                    if (pkg and pkg == nm) or custom then
                        local info = trickInfo(tObject)
                        if info and not seen[info.id] then
                            seen[info.id] = true
                            info.custom = custom
                            out[#out + 1] = info
                        end
                    end
                end
            end
        end
        for id2, c in pairs(S.tricks) do
            if not seen[id2] and valid(c.obj) then
                local info = trickInfo(c.obj)
                if info then
                    info.custom = true
                    seen[id2] = true
                    out[#out + 1] = info
                end
            end
        end
        table.sort(out, function(a, b) return a.id < b.id end)
        return out
    end
    -- Puts a trick (id or custom id) into the player's current hand. Returns ok, err.
    function g.tricks.give(trickId)
        local t = findTrick(trickId)
        local pp = progress()
        if not t or not pp then return false, "not found / game not ready" end
        local ok, err = pcall(function() pp:AddCurrentSkillItem(t) end)
        return ok, err and tostring(err) or nil
    end

    ---------------- actions
    function g.addCoins(n)
        local pp = progress()
        if not pp then return false, "game not ready" end
        local ok, err = pcall(function() pp:AddCoin(math.floor(n)) end)
        return ok, err and tostring(err) or nil
    end
    function g.setCoins(n)
        local pp = progress()
        if not pp then return false, "game not ready" end
        local ok, err = pcall(function() pp:SetCoin(math.floor(n)) end)
        return ok, err and tostring(err) or nil
    end
    g.state = M.state
    -- Name of the battle state ability currently active (nil before the first phase or when the
    -- GA_MainGameState_* hooks are unavailable).
    g.phase = M.phase

    ---------------- events
    function g.on(name, fn)
        if not alive() then return function() return false end end
        local known = false
        for _, e in ipairs(M.EVENTS) do if e == name then known = true end end
        if not known then error("Mod.game.on: unknown event '" .. tostring(name) .. "' (known: " .. table.concat(M.EVENTS, ", ") .. ")", 2) end
        if type(fn) ~= "function" then error("Mod.game.on: callback must be a function", 2) end
        local off = bus.on(name, function(...)
            if alive() then return fn(...) end
        end, id, alive)
        return ownership.subscription(modInfo, "game event " .. name, off)
    end

    return g
end

function M.assetsFor() return M.assets end

return M
