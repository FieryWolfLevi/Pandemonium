-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.battle: Mod.battle. Battle phase/cadence hooks (D2) and turn/glass/card-phase
-- control APIs, with reverse-order cleanup on mod disable/reload.
local log = require("core.log")
local ownership = require("core.ownership")
local battleSpeed = require("api.battle_speed")
local worldApi = require("api.world")

local M = {}
M.apiVersion = require("core.version")

local PATHS = {
    notifyTrickUsed = "/Script/Bacchus.BCS_MainGameSubsystem:NotifyTrickUsed",
    runSkillItemV2 = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:Run Skill Item V2",
    selectGlassPlayer = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassPlayer.GA_MainGameState_SelectGlassPlayer_C:K2_ActivateAbility",
    selectGlassBartender = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectGlassBartender.GA_MainGameState_SelectGlassBartender_C:K2_ActivateAbility",
    selectedGlassBoth = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectedGlassBoth.GA_MainGameState_SelectedGlassBoth_C:K2_ActivateAbility",
    drink = "/Script/Bacchus.BCS_DrinkerStatusComponent:Drink",
    changeAllRandom = "/Script/Bacchus.BCS_PlayerProgressSubsystem:ChangeAllCurrentSkillItemsByRandom",
    applyFamSkill = "/Script/Bacchus.BCS_MainGameSubsystem:ApplyFamSkill",
    applyFamSkillCombo = "/Script/Bacchus.BCS_MainGameSubsystem:ApplyFamSkillCombo",
    getHandLimit = "/Script/Bacchus.BCS_PlayerProgressSubsystem:GetHandLimit",
    getBaseHandLimit = "/Script/Bacchus.BCS_PlayerProgressSubsystem:GetBaseHandLimit",
    getRemainingHandCapacity = "/Script/Bacchus.BCS_PlayerProgressSubsystem:GetRemainingHandCapacity",
    getHandOverflowCount = "/Script/Bacchus.BCS_PlayerProgressSubsystem:GetHandOverflowCount",
    addCurrentSkillItem = "/Script/Bacchus.BCS_PlayerProgressSubsystem:AddCurrentSkillItem",
    addCurrentSkillItemOverLimit = "/Script/Bacchus.BCS_PlayerProgressSubsystem:AddCurrentSkillItemAllowOverLimit",
    removeCurrentSkillItem = "/Script/Bacchus.BCS_PlayerProgressSubsystem:RemoveCurrentSkillItem",
    clearCurrentSkillItems = "/Script/Bacchus.BCS_PlayerProgressSubsystem:ClearCurrentSkillItems",
    replaceCurrentSkillItem = "/Script/Bacchus.BCS_PlayerProgressSubsystem:ReplaceCurrentSkillItem",
    resetCurrentSkillItemsToInitial = "/Script/Bacchus.BCS_PlayerProgressSubsystem:ResetCurrentSkillItemsToInitial",
    restoreCurrentSkillItemsFromSave = "/Script/Bacchus.BCS_PlayerProgressSubsystem:RestoreCurrentSkillItemsFromSaveData",
    syncHandCards = "/Script/Bacchus.BCS_HandCardsWidget:SyncHandCards",
    syncHandCardsBp = "/Game/Bacchus/Art/UI/MainGame/BeforeStart/WB_MainGame_BeforeStart_V2.WB_MainGame_BeforeStart_V2_C:SyncHandCards",
    suggestActivate = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SuggestChangeRules.GA_MainGameState_SuggestChangeRules_C:K2_ActivateAbility",
    suggestAccept = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SuggestChangeRules.GA_MainGameState_SuggestChangeRules_C:Accept",
    selectTrickActivate = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_SelectTrickCard.GA_MainGameState_SelectTrickCard_C:K2_ActivateAbility",
}
M.PATHS = PATHS

-- Practical "no cap" sentinel.  The native getters are 32-bit integers and the
-- game only ever compares them with the current hand size.
local UNLIMITED_HAND_LIMIT = 9999
local MAX_HAND_LIMIT = 2147483647

local function validHandLimitValue(value)
    if value == nil then return true, nil end
    if type(value) ~= "number" or value ~= value
        or value == math.huge or value == -math.huge then
        return false, "setHandLimit expects nil or a finite non-negative integer"
    end
    if value < 0 or value > MAX_HAND_LIMIT or value ~= math.floor(value) then
        return false, "setHandLimit expects nil or a non-negative integer within the native int32 range"
    end
    return true, nil
end

---------------------------------------------------------------------------------------------------
-- low-level engine helpers (injectable for unit tests)
---------------------------------------------------------------------------------------------------

local function defaultValid(o)
    if o == nil or (type(o) ~= "userdata" and not (type(o) == "table" and type(o.IsValid) == "function")) then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function makeRuntime(opts)
    opts = opts or {}
    local valid = opts.isValid or defaultValid

    local function fullName(o)
        if not valid(o) then return nil end
        local ok, n = pcall(function() return o:GetFullName() end)
        return ok and n or nil
    end

    local function isCDO(o)
        local fn = fullName(o)
        return type(fn) == "string" and fn:find("Default__", 1, true) ~= nil
    end

    local function findAll(className)
        if type(opts.findAll) == "function" then
            local ok, v = pcall(opts.findAll, className)
            return ok and type(v) == "table" and v or {}
        end
        if type(_G.FindAllOf) == "function" then
            local ok, v = pcall(_G.FindAllOf, className)
            return ok and type(v) == "table" and v or {}
        end
        return {}
    end

    local function findFirst(className)
        if type(opts.findFirst) == "function" then
            local ok, v = pcall(opts.findFirst, className)
            return ok and v or nil
        end
        if type(_G.FindFirstOf) == "function" then
            local ok, v = pcall(_G.FindFirstOf, className)
            return ok and v or nil
        end
        return nil
    end

    local function findLive(className, pred)
        local list = findAll(className)
        local fallback
        for _, o in ipairs(list) do
            if valid(o) and not isCDO(o) then
                if not pred or pred(o) then return o end
                if not fallback then fallback = o end
            end
        end
        if fallback then return fallback end
        local o = findFirst(className)
        if valid(o) and not isCDO(o) then return o end
        return nil
    end

    local cachedMainGame
    local function mainGame()
        if valid(cachedMainGame) then return cachedMainGame end
        local found = findLive("BCS_MainGameSubsystem", function(o)
            local ok, active = pcall(function()
                return valid(o.MainGameRule) or valid(o.Player) or valid(o.Bartender)
            end)
            return ok and active
        end)
        if valid(found) then cachedMainGame = found end
        return found
    end

    local function cacheMainGame(o)
        if valid(o) then cachedMainGame = o end
        return cachedMainGame
    end

    local function progress()
        return findLive("BCS_PlayerProgressSubsystem")
    end

    local function phaseSubsystem()
        return findLive("BCS_GamePhaseSubsystem")
    end

    -- World subsystems are not enumerated by FindAllOf/FindFirstOf (measured
    -- live), so resolve them through the reflected subsystem library.  The
    -- context object selects the correct world; fall back to class search only
    -- for test doubles.
    local function worldSubsystem(classPath, context)
        if type(opts.worldSubsystem) == "function" then
            local ok, sub = pcall(opts.worldSubsystem, classPath, context)
            if ok and valid(sub) then return sub end
            return nil
        end
        local staticFind = rawget(_G, "StaticFindObject")
        if type(staticFind) ~= "function" then return nil end
        local okLib, library = pcall(staticFind, "/Script/Engine.Default__SubsystemBlueprintLibrary")
        if not okLib or not valid(library) then return nil end
        local ctx = context
        if not valid(ctx) then ctx = findFirst("World") end
        if not valid(ctx) then return nil end
        local okClass, class = pcall(staticFind, classPath)
        if not okClass or not valid(class) then return nil end
        local ok, sub = pcall(function() return library:GetWorldSubsystem(ctx, class) end)
        if ok and valid(sub) then return sub end
        return nil
    end

    local function actorSelectionSubsystem(context)
        local sub = worldSubsystem("/Script/Bacchus.BCS_ActorSelectionSubsystem", context)
        if valid(sub) then return sub end
        return findLive("BCS_ActorSelectionSubsystem")
    end

    local function playerDrinker(mg)
        mg = mg or mainGame()
        if mg then
            local ok, p = pcall(function() return mg.Player end)
            if ok and valid(p) and not isCDO(p) then return p end
        end
        return findLive("BCS_Drinker_Player", function(o)
            local ok, s = pcall(function() return valid(o.DrinkerStatus) end)
            return ok and s
        end)
    end

    local function famDrinker(mg)
        mg = mg or mainGame()
        if mg then
            local ok, f = pcall(function() return mg.Bartender end)
            if ok and valid(f) and not isCDO(f) then return f end
        end
        return findLive("BCS_Drinker_Bartender", function(o)
            local ok, s = pcall(function() return valid(o.DrinkerStatus) end)
            return ok and s
        end)
    end

    local function textStr(ft)
        if ft == nil then return "" end
        if type(ft) == "string" then return ft end
        local ok, s = pcall(function() return ft:ToString() end)
        return ok and s or ""
    end

    local function toFText(str)
        if type(opts.FText) == "function" then return opts.FText(str) end
        if type(_G.FText) == "function" then return _G.FText(str) end
        return str
    end

    local function toArray(arr)
        if type(arr) ~= "table" and type(arr) ~= "userdata" then return {}, false end
        if type(arr) == "table" then
            -- Reject a metatable before any method/key lookup on a plain
            -- table.  __index could otherwise throw or synthesize fake
            -- GetArrayNum/ForEach or numeric elements before rejection.
            if getmetatable(arr) ~= nil then return {}, false end
            if rawget(arr, "GetArrayNum") == nil and rawget(arr, "ForEach") == nil then
                -- Compatibility path for plain Lua lists.  A truly empty
                -- plain table is a complete zero-card hand.  Any other table
                -- must be a complete raw 1..n sequence of numeric keys;
                -- metadata-only/string-key tables, a nil hole (even when the
                -- Lua length operator is ambiguous) or a malformed numeric
                -- key fails the read instead of silently treating it as an
                -- empty sequence and listing every card.
                local count, maxKey, anyKey = 0, 0, false
                for key in next, arr do
                    anyKey = true
                    if type(key) == "number" then
                        if key < 1 or key ~= key or key == math.huge or key ~= math.floor(key) then
                            return {}, false
                        end
                        count = count + 1
                        if key > maxKey then maxKey = key end
                    end
                end
                if not anyKey then return arr, true end
                if count == 0 or count ~= maxKey then return {}, false end
                return arr, true
            end
        end
        -- A ForEach that errors may have delivered only a prefix.  Keep it in
        -- a scratch list and never reuse it for the count fallback: a failed
        -- read returns an empty array with complete=false so callers that
        -- ignore the completeness flag still fail closed instead of seeing
        -- partial (or duplicated) entries.
        local eachOut = {}
        local okEach = pcall(function()
            arr:ForEach(function(_, elem)
                local v = elem
                if type(elem) == "userdata" and type(elem.get) == "function" then
                    local okG, g = pcall(function() return elem:get() end)
                    if okG then v = g end
                end
                eachOut[#eachOut + 1] = v
            end)
        end)
        if okEach and #eachOut > 0 then return eachOut, true end
        local hasCount = arr.GetArrayNum ~= nil
        local ok, n = pcall(function() return arr:GetArrayNum() end)
        if ok and type(n) == "number" and n == n and n ~= math.huge and n >= 0
            and n == math.floor(n) then
            -- Count fallback always starts from a fresh list, discarding any
            -- prefix collected by a failed ForEach.
            local out = {}
            for i = 1, n do
                local okE, e = pcall(function() return arr[i] end)
                if not okE or e == nil then return {}, false end
                out[#out + 1] = e
            end
            return out, true
        end
        if okEach and not hasCount then return eachOut, true end
        return {}, false
    end

    local function registerHook(path, pre, post)
        local fn = opts.registerHook or _G.RegisterHook
        if type(fn) ~= "function" then return false end
        local ok, err = pcall(fn, path, pre, post)
        if not ok then
            log.warn("[battle] hook %s failed: %s", tostring(path), tostring(err))
            return false
        end
        return true
    end

    local function sameObj(a, b)
        if not valid(a) or not valid(b) then return false end
        if a == b then return true end
        local okA, addrA = pcall(function() return a:GetAddress() end)
        local okB, addrB = pcall(function() return b:GetAddress() end)
        if okA and okB and addrA ~= nil then return addrA == addrB end
        return false
    end

    local function whoForDrinker(drinker, mg)
        if not valid(drinker) then return nil end
        if sameObj(drinker, playerDrinker(mg)) then return "player" end
        if sameObj(drinker, famDrinker(mg)) then return "fam" end
        return nil
    end

    local function findDrinkById(id)
        for _, d in ipairs(findAll("BCS_DrinkDataAsset")) do
            if valid(d) and not isCDO(d) then
                local okId, did = pcall(function() return d.DrinkID end)
                if okId and did == id then
                    local fn = fullName(d) or ""
                    if fn == "" or fn:find("/Gameplay/MainGame/Drink/", 1, true) then return d end
                end
            end
        end
        for _, d in ipairs(findAll("BCS_DrinkDataAsset")) do
            if valid(d) and not isCDO(d) then
                local okId, did = pcall(function() return d.DrinkID end)
                if okId and did == id then return d end
            end
        end
        return nil
    end

    local function findSkillItemById(id)
        for _, item in ipairs(findAll("BCS_SkillItemDataAsset")) do
            if valid(item) and not isCDO(item) then
                local okId, sid = pcall(function() return item.SkillItemID end)
                if okId and sid == id then
                    local fn = fullName(item) or ""
                    if fn:find("DA_SkillItemV2_", 1, true) then return item end
                end
            end
        end
        for _, item in ipairs(findAll("BCS_SkillItemDataAsset")) do
            if valid(item) and not isCDO(item) then
                local okId, sid = pcall(function() return item.SkillItemID end)
                if okId and sid == id then return item end
            end
        end
        return nil
    end

    local function playerController()
        if type(opts.playerController) == "function" then
            local ok, pc = pcall(opts.playerController)
            if ok and valid(pc) then return pc end
            return nil
        end
        local gs
        local find = rawget(_G, "StaticFindObject")
        if type(find) == "function" then
            local ok, value = pcall(find, "/Script/Engine.Default__GameplayStatics")
            if ok and valid(value) then gs = value end
        end
        local w = findFirst("World")
        if valid(gs) and valid(w) then
            local ok, pc = pcall(function() return gs:GetPlayerController(w, 0) end)
            if ok and valid(pc) then return pc end
        end
        return findFirst("PlayerController") or findFirst("BCS_PlayerController")
    end

    return {
        valid = valid,
        isCDO = isCDO,
        fullName = fullName,
        findAll = findAll,
        findFirst = findFirst,
        findLive = findLive,
        mainGame = mainGame,
        cacheMainGame = cacheMainGame,
        progress = progress,
        phaseSubsystem = phaseSubsystem,
        actorSelectionSubsystem = actorSelectionSubsystem,
        worldSubsystem = worldSubsystem,
        playerDrinker = playerDrinker,
        famDrinker = famDrinker,
        textStr = textStr,
        toFText = toFText,
        toArray = toArray,
        registerHook = registerHook,
        sameObj = sameObj,
        whoForDrinker = whoForDrinker,
        findDrinkById = findDrinkById,
        findSkillItemById = findSkillItemById,
        playerController = playerController,
    }
end

---------------------------------------------------------------------------------------------------
-- controller factory (shared per runtime, or isolated in unit tests)
---------------------------------------------------------------------------------------------------

function M.new(opts)
    opts = opts or {}
    local rt = makeRuntime(opts)
    local ctrl = {}

    local state = {
        turnCount = 0,
        glassCount = { both = 0, player = 0, fam = 0 },
        currentPhase = nil,
        skipRules = {},        -- list of { id, mode, who, remaining, fn, active }
        cardPhaseGuards = {},  -- list of { id, fn, active }
        tempTokens = {},       -- list of token records
        chaosExclusions = {},  -- list of { id, allCustom, ids, active }
        pendingChaosRestore = nil,
        maxIntoxRules = {},    -- list of { id, value, who, mode, round, active }
        origMaxIntox = { player = nil, fam = nil },
        opponentTrickListeners = {}, -- list of { id, fn, modId, active }
        handLimitRules = {},   -- list of { id, value, unlimited, active, ui, nativeCap }
        handLimitBaseline = nil, -- { limit, base, prop } captured before the first override
        handLimitWritten = nil, -- last BaseHandLimit value written by this controller
        handLimitPpAddress = nil, -- object identity the baseline belongs to
        pendingAbilityApply = nil, -- decision already handled at activation, awaiting ApplyFamSkill
        handLimitPanel = nil,
        handLimitPanelSig = nil,
        handLimitPanelUi = nil,
        -- Native glass command ownership stacks.  Each layer stores the exact
        -- value this controller wrote so cleanup never overwrites a later
        -- independent change.
        glassLabelSlots = {},
        glassTransformSlots = {},
        famCapSlots = {},
        glassCommandSeq = 0,
        lastOpponentTrick = nil,
        opponentAbilityDecisions = {},
        handLimitPanelPage = 1,
        lastOverflowSelect = nil,
        selectTrickAbility = nil,
        nextId = 0,
        hooks = {
            trick = false,
            selectPlayer = false,
            selectBartender = false,
            selectedBoth = false,
            drink = false,
            gameEvents = false,
            chaos = false,
            maxIntox = false,
            opponentTrick = false,
            handLimit = false,
            handChanges = false,
            handLimitObserver = false,
        },
        duplicatedDrinks = setmetatable({}, { __mode = "k" }),
    }

    local function nextId()
        state.nextId = state.nextId + 1
        return state.nextId
    end

    local function gameOn(event, fn)
        local g = opts.game
        if g and type(g.on) == "function" then
            return g.on(event, fn)
        end
        return function() end
    end

    local function gameState()
        local g = opts.game
        if g and type(g.state) == "function" then
            local ok, st = pcall(g.state)
            if ok and type(st) == "table" then return st end
        end
        return { inGame = false }
    end

    -- Reads GlassesOnBoard from one placement handler.  The live main-game
    -- subsystem class can be absent from FindAllOf/FindFirstOf during a battle,
    -- so the handler is resolved independently as well.
    local function readBoard(handler, mg)
        if not rt.valid(handler) then return nil end
        local okG, arr = pcall(function() return handler.GlassesOnBoard end)
        if not okG or arr == nil then return nil end
        local list = rt.toArray(arr)
        local out = {}
        for _, g in ipairs(list) do
            if rt.valid(g) and not rt.isCDO(g) then out[#out + 1] = g end
        end
        return out, handler, mg
    end

    -- Resolves glass list from GlassPlacementHandler or FindAllOf fallback.
    local function rawGlasses()
        local mg = rt.mainGame()
        local handler
        if rt.valid(mg) then
            local okH, value = pcall(function() return mg.GlassPlacementHandler end)
            if okH then handler = value end
        end
        local board, resolved, resolvedMg = readBoard(handler, mg)
        if board then return board, resolved, resolvedMg end
        for _, candidate in ipairs(rt.findAll("BCS_GlassPlacementHandler")) do
            board, resolved, resolvedMg = readBoard(candidate, mg)
            if board then return board, resolved, resolvedMg end
        end
        local first = rt.findFirst("BCS_GlassPlacementHandler")
        if rt.valid(first) then
            board, resolved, resolvedMg = readBoard(first, mg)
            if board then return board, resolved, resolvedMg end
        end
        local out = {}
        for _, g in ipairs(rt.findAll("BP_Glass_C")) do
            local name = rt.fullName(g) or ""
            if rt.valid(g) and not rt.isCDO(g) and not name:find("/LevelSequence/", 1, true) then
                out[#out + 1] = g
            end
        end
        if #out == 0 then
            for _, g in ipairs(rt.findAll("BCS_Glass")) do
                local name = rt.fullName(g) or ""
                if rt.valid(g) and not rt.isCDO(g) and not name:find("/LevelSequence/", 1, true) then
                    out[#out + 1] = g
                end
            end
        end
        return out, nil, mg
    end

    local function objectAddress(o)
        if not rt.valid(o) then return nil end
        local ok, value = pcall(function() return o:GetAddress() end)
        return ok and value or nil
    end

    local function vectorValue(v)
        if v == nil then return nil end
        local function component(name, fallback)
            local ok, value = pcall(function() return v[name] end)
            if ok and type(value) == "number" then return value end
            ok, value = pcall(function() return v[fallback] end)
            return ok and type(value) == "number" and value or nil
        end
        local x, y, z = component("X", "x"), component("Y", "y"), component("Z", "z")
        if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return nil end
        return { x = x, y = y, z = z }
    end

    local function worldLocation(g)
        if not rt.valid(g) then return nil end
        local ok, value = pcall(function() return g:K2_GetActorLocation() end)
        if ok then
            local vector = vectorValue(value)
            if vector then return vector end
        end
        ok, value = pcall(function() return g.ActorLocation end)
        if ok then return vectorValue(value) end
        return nil
    end

    local function screenPosition(world)
        if not world then return nil end
        local pc = rt.playerController()
        if not rt.valid(pc) then return nil end
        local ok, result = pcall(worldApi.projectWorldPoint, pc, world.x, world.y, world.z)
        if ok and type(result) == "table" then return result end
        return nil
    end

    local function glassPositionInfo(g, index)
        local world = worldLocation(g)
        return {
            index = index,
            glass = g,
            address = objectAddress(g),
            worldPos = world,
            screenPos = screenPosition(world),
        }
    end

    local function glassInfo(g, index, mg)
        local info = { index = index, glass = g }
        local world = worldLocation(g)
        if world then info.worldPos = world end
        local screen = screenPosition(world)
        if screen then info.screenPos = screen end
        pcall(function()
            local dd = g.DrinkData
            if rt.valid(dd) then
                info.drinkId = dd.DrinkID
                info.drinkName = rt.textStr(dd.DrinkName)
                info.alcohol = dd.Alcohol
                info.defaultAlcohol = dd.DefaultAlcohol
                info.tp = dd.TP
                info.isSpecial = dd.bIsSpecial == true
            end
        end)
        pcall(function()
            local eff = g.EffectToDrink
            if eff ~= nil then info.multiplier = eff.Multiplier end
        end)
        pcall(function() info.opened = g.bIsOpenedToPlayer == true end)
        pcall(function() info.knownToPlayer = g.bIsKnownToPlayer == true end)
        pcall(function() info.knownToBartender = g.bIsKnownToBartender == true end)
        pcall(function() info.selectedBy = rt.whoForDrinker(g.SelectedBy, mg) end)
        pcall(function() info.placedBy = rt.whoForDrinker(g.PlacedBy, mg) end)
        pcall(function() info.label = rt.textStr(g.GlassLabel) end)
        return info
    end

    function ctrl.getGlasses()
        local list, _, mg = rawGlasses()
        local out = {}
        for i, g in ipairs(list) do
            out[i] = glassInfo(g, i, mg)
        end
        return out
    end

    -- One entry per board index with the physical actor location and, when a
    -- live controller/viewport can project it, viewport coordinates.
    function ctrl.getGlassPositions()
        local list = rawGlasses()
        local out = {}
        for i, g in ipairs(list) do
            out[i] = glassPositionInfo(g, i)
        end
        return out
    end

    local function resolveGlass(target)
        local list, handler, mg = rawGlasses()
        if type(target) == "number" then
            local g = list[target]
            if not g then return nil, "glass index " .. tostring(target) .. " out of range" end
            return g, nil, mg
        end
        if type(target) == "string" then
            local slot = target:lower()
            if handler then
                local fnName = slot == "left" and "GetGlassLeft"
                    or slot == "center" and "GetGlassCenter"
                    or slot == "right" and "GetGlassRight"
                if fnName then
                    local ok, g = pcall(function() return handler[fnName](handler) end)
                    if ok and rt.valid(g) then return g, nil, mg end
                end
            end
            local idxMap = { left = 1, center = 2, right = #list }
            local idx = idxMap[slot]
            if idx and list[idx] then return list[idx], nil, mg end
            return nil, "glass slot '" .. target .. "' not found"
        end
        if type(target) == "table" then
            if rt.valid(target.glass) then return target.glass, nil, mg end
            if type(target.index) == "number" then return resolveGlass(target.index) end
            return nil, "invalid glass target table"
        end
        if rt.valid(target) then return target, nil, mg end
        return nil, "invalid glass target"
    end

    function ctrl.modifyGlass(target, patch)
        if type(patch) ~= "table" then return false, "patch must be a table" end
        local g, err, mg = resolveGlass(target)
        if not g then return false, err end

        if patch.drink ~= nil or patch.drinkId ~= nil then
            local asset = patch.drink
            if type(asset) == "number" or (asset == nil and type(patch.drinkId) == "number") then
                local id = type(asset) == "number" and asset or patch.drinkId
                asset = rt.findDrinkById(id)
                if not rt.valid(asset) then return false, "drink id " .. tostring(id) .. " not found" end
            end
            if not rt.valid(asset) then return false, "invalid drink asset" end
            local ok, e = pcall(function() g.DrinkData = asset end)
            if not ok then return false, tostring(e) end
        end

        if patch.alcohol ~= nil then
            local alc = tonumber(patch.alcohol)
            if alc == nil then return false, "alcohol must be a number" end
            local ok, e = pcall(function()
                local dd = g.DrinkData
                if not rt.valid(dd) then error("glass has no DrinkData") end
                if not state.duplicatedDrinks[dd] and mg and type(mg.MakeDuplicatedDrinkDataAsset) == "function" then
                    local okDup, dup = pcall(function() return mg:MakeDuplicatedDrinkDataAsset(dd) end)
                    if okDup and rt.valid(dup) then
                        dd = dup
                        g.DrinkData = dup
                        state.duplicatedDrinks[dup] = true
                    end
                end
                dd.Alcohol = alc
                if patch.updateDefault ~= false then dd.DefaultAlcohol = alc end
            end)
            if not ok then return false, tostring(e) end
        end

        if patch.multiplier ~= nil then
            local mult = tonumber(patch.multiplier)
            if mult == nil then return false, "multiplier must be a number" end
            local ok, e = pcall(function() g.EffectToDrink.Multiplier = mult end)
            if not ok then return false, tostring(e) end
        end

        if patch.opened ~= nil then
            local open = patch.opened == true
            local ok, e = pcall(function()
                if open and type(g.OpenToPlayer) == "function" then
                    g:OpenToPlayer(false, nil)
                elseif not open and type(g.CloseFromPlayer) == "function" then
                    g:CloseFromPlayer()
                else
                    g.bIsOpenedToPlayer = open
                end
            end)
            if not ok then return false, tostring(e) end
        end

        if patch.knownToPlayer ~= nil then
            local ok, e = pcall(function() g.bIsKnownToPlayer = patch.knownToPlayer == true end)
            if not ok then return false, tostring(e) end
        end

        if patch.knownToBartender ~= nil then
            local ok, e = pcall(function() g.bIsKnownToBartender = patch.knownToBartender == true end)
            if not ok then return false, tostring(e) end
        end

        if patch.label ~= nil then
            local ok, e = pcall(function()
                local ft = rt.toFText(tostring(patch.label))
                if type(g.SetGlassLabel) == "function" then
                    g:SetGlassLabel(ft)
                else
                    g.GlassLabel = ft
                end
            end)
            if not ok then return false, tostring(e) end
        end

        return true
    end

    function ctrl.forceGlassPick(whoOrTarget, target)
        local who, resolvedTarget
        if target ~= nil then
            who = whoOrTarget
            resolvedTarget = target
        elseif whoOrTarget == "player" or whoOrTarget == "fam" or whoOrTarget == "bartender" then
            return false, "missing glass target"
        else
            who = "player"
            resolvedTarget = whoOrTarget
        end

        if who == "bartender" then who = "fam" end
        if who ~= "player" and who ~= "fam" then
            return false, "who must be 'player' or 'fam'"
        end

        local g, err, mg = resolveGlass(resolvedTarget)
        if not g then return false, err end

        local drinker = who == "player" and rt.playerDrinker(mg) or rt.famDrinker(mg)
        if not rt.valid(drinker) then return false, who .. " drinker not available" end

        local ok, e = pcall(function()
            if type(g.Select) == "function" then
                g:Select(drinker)
            else
                g.SelectedBy = drinker
            end
        end)
        if not ok then return false, tostring(e) end
        return true
    end


    -----------------------------------------------------------------------------------------------
    -- Native glass commands, world/screen positions and independent Femme cap
    -----------------------------------------------------------------------------------------------

    local function objectKey(o)
        local address = objectAddress(o)
        return address ~= nil and tostring(address) or tostring(o)
    end

    local function textValue(v)
        if v == nil then return nil end
        if type(v) == "string" then return v end
        local ok, value = pcall(function() return v:ToString() end)
        if ok and type(value) == "string" then return value end
        return nil
    end

    local function readLabel(g)
        if not rt.valid(g) then return nil end
        local ok, value = pcall(function() return g.GlassLabel end)
        if not ok then return nil end
        return textValue(value) or ""
    end

    local function writeLabel(g, label)
        if not rt.valid(g) then return true end
        local ok, err = pcall(function()
            local text = rt.toFText(tostring(label))
            if type(g.SetGlassLabel) == "function" then
                g:SetGlassLabel(text)
            else
                g.GlassLabel = text
            end
        end)
        if not ok then return false, tostring(err) end
        if readLabel(g) ~= tostring(label) then
            return false, "SetGlassLabel did not apply the requested label"
        end
        return true
    end

    local function readFamCap(status)
        if not rt.valid(status) then return nil end
        local ok, value = pcall(function() return status.AlcoholMax end)
        if ok and type(value) == "number" then return value end
        return nil
    end

    local function writeFamCap(status, value)
        if not rt.valid(status) then return true end
        local ok, err = pcall(function() status:SetAlcoholMax(value) end)
        if not ok then
            ok, err = pcall(function() status.AlcoholMax = value end)
        end
        if not ok then return false, tostring(err) end
        if readFamCap(status) ~= value then
            return false, "SetAlcoholMax did not apply the requested cap"
        end
        return true
    end

    local function readHidden(g)
        if not rt.valid(g) then return nil end
        local ok, value = pcall(function() return g.bHidden end)
        if ok and type(value) == "boolean" then return value end
        return false
    end

    local function writeHidden(g, hidden)
        if not rt.valid(g) then return true end
        local ok, err = pcall(function() g:SetActorHiddenInGame(hidden == true) end)
        if not ok then return false, tostring(err) end
        local current = readHidden(g)
        if current ~= nil and current ~= (hidden == true) then
            return false, "SetActorHiddenInGame did not apply the requested state"
        end
        return true
    end

    local function readTransform(g)
        if not rt.valid(g) then return nil end
        local ok, raw = pcall(function() return g:K2_GetActorLocation() end)
        if not ok or raw == nil then return nil end
        local function component(name)
            local rok, value = pcall(function() return raw[name] end)
            return rok and type(value) == "number" and value or nil
        end
        local x, y, z = component("X"), component("Y"), component("Z")
        local rok, rraw = pcall(function() return g:K2_GetActorRotation() end)
        local pitch, yaw, roll = nil, nil, nil
        if rok and rraw ~= nil then
            local function rot(name)
                local gok, value = pcall(function() return rraw[name] end)
                return gok and type(value) == "number" and value or nil
            end
            pitch, yaw, roll = rot("Pitch"), rot("Yaw"), rot("Roll")
        end
        if type(x) ~= "number" or type(y) ~= "number" or type(z) ~= "number" then return nil end
        return { x = x, y = y, z = z,
            pitch = type(pitch) == "number" and pitch or 0,
            yaw = type(yaw) == "number" and yaw or 0,
            roll = type(roll) == "number" and roll or 0 }
    end

    local function nearly(a, b)
        return type(a) == "number" and type(b) == "number" and math.abs(a - b) <= 0.01
    end

    local function transformEqual(a, b)
        if type(a) ~= "table" or type(b) ~= "table" then return a == b end
        return nearly(a.x, b.x) and nearly(a.y, b.y) and nearly(a.z, b.z)
            and nearly(a.pitch, b.pitch) and nearly(a.yaw, b.yaw) and nearly(a.roll, b.roll)
    end

    local function writeTransform(g, transform)
        if not rt.valid(g) or transform == nil then return true end
        local ok, err = pcall(function()
            return g:K2_SetActorLocation(
                { X = transform.x, Y = transform.y, Z = transform.z }, false, {}, true)
        end)
        if not ok then return false, tostring(err) end
        if ok and err == false then return false, "K2_SetActorLocation was rejected" end
        local rok, rerr = pcall(function()
            return g:K2_SetActorRotation(
                { Pitch = transform.pitch, Yaw = transform.yaw, Roll = transform.roll }, true)
        end)
        if not rok then return false, tostring(rerr) end
        if rok and rerr == false then return false, "K2_SetActorRotation was rejected" end
        local current = readTransform(g)
        if current == nil or not transformEqual(current, transform) then
            return false, "actor transform did not return to the requested value"
        end
        return true
    end

    local function scalarEqual(a, b) return a == b end
    local function labelEqual(a, b) return tostring(a or "") == tostring(b or "") end

    local function getSlotStore(name)
        local store = state[name]
        if type(store) ~= "table" then store = {}; state[name] = store end
        return store
    end

    local function makeSlot(store, key, read, write, equal)
        local ok, original = pcall(read)
        if not ok then return nil, tostring(original) end
        local slot = { original = original, layers = {}, read = read, write = write,
            equal = equal or scalarEqual, store = store, key = key }
        store[key] = slot
        return slot
    end

    local function dropLayer(slot, layer)
        for i = #slot.layers, 1, -1 do
            if slot.layers[i] == layer then table.remove(slot.layers, i); return true end
        end
        return false
    end

    local function releaseLowerLayers(slot, baseline, count)
        for i = 1, count or #slot.layers do
            slot.layers[i].released = true
        end
        slot.original = baseline
    end

    local function clearLayer(name, layer)
        local store = getSlotStore(name)
        local slot = layer and layer.slot or nil
        if not layer or not slot then return true end
        local position, wasTop
        for i, candidate in ipairs(slot.layers) do
            if candidate == layer then
                position = i
                wasTop = i == #slot.layers
                break
            end
        end
        if not position then return true end
        -- Keep the layer while the restore is still pending so a caller can
        -- retry a failed write instead of silently dropping ownership.
        local ok, err = true, nil
        if wasTop and not layer.released then
            local rok, current = pcall(slot.read)
            if rok and slot.equal(current, layer.after) then
                local previous
                for i = position - 1, 1, -1 do
                    if not slot.layers[i].released then previous = slot.layers[i]; break end
                end
                local target = previous and previous.after or slot.original
                ok, err = slot.write(target)
            end
        end
        if ok ~= true then return false, tostring(err or "restore was rejected") end
        table.remove(slot.layers, position)
        if #slot.layers == 0 then store[slot.key] = nil end
        return true
    end

    local function pushLayer(name, key, read, write, equal, value)
        local store = getSlotStore(name)
        local slot = store[key]
        local externalBaseline
        if not slot then
            local err
            slot, err = makeSlot(store, key, read, write, equal)
            if not slot then return nil, err end
        elseif #slot.layers == 0 then
            local rok, current = pcall(slot.read)
            if rok then slot.original = current end
        else
            local rok, current = pcall(slot.read)
            if rok and not slot.equal(current, slot.layers[#slot.layers].after) then
                externalBaseline = current
            end
        end
        local layer = { value = value, after = value, slot = slot }
        slot.layers[#slot.layers + 1] = layer
        local ok, err = write(value)
        if ok ~= true then
            dropLayer(slot, layer)
            if #slot.layers == 0 then store[key] = nil end
            return nil, tostring(err or "write was rejected")
        end
        local rok, current = pcall(read)
        if rok then layer.after = current end
        if externalBaseline ~= nil then releaseLowerLayers(slot, externalBaseline, #slot.layers - 1) end
        return layer, nil
    end

    local function recordLayer(name, key, read, write, equal, original, after)
        local store = getSlotStore(name)
        local slot = store[key]
        if not slot then
            slot = { original = original, layers = {}, read = read, write = write,
                equal = equal or scalarEqual, store = store, key = key }
            store[key] = slot
        elseif #slot.layers == 0 then
            slot.original = original
        elseif not slot.equal(original, slot.layers[#slot.layers].after) then
            releaseLowerLayers(slot, original)
        end
        local layer = { value = after, after = after, slot = slot }
        slot.layers[#slot.layers + 1] = layer
        return layer
    end

    local function commandToken(kind, restore, meta)
        local token = { kind = kind, _active = true, _restore = restore }
        for key, value in pairs(meta or {}) do token[key] = value end
        function token:active() return self._active == true end
        function token:clear()
            if not self._active then return true end
            local ok, err = self._restore()
            if ok ~= true then return false, tostring(err or "restore failed") end
            self._active = false
            return true
        end
        token.restore = token.clear
        return token
    end

    local function insertArrayAt(arr, index, value)
        if arr == nil then return false, "glass board array is unavailable" end
        local n = 0
        local ok = pcall(function() n = arr:GetArrayNum() end)
        if not ok or type(n) ~= "number" then
            if type(arr) == "table" then
                table.insert(arr, math.max(1, math.min(index, #arr + 1)), value)
                return true
            end
            return false, "glass board array is not writable"
        end
        index = math.max(1, math.min(index, n + 1))
        local set = pcall(function() arr[n + 1] = value end)
        if not set then return false, "cannot append a glass to the board" end
        for i = n, index, -1 do
            local moved = pcall(function() arr[i + 1] = arr[i] end)
            if not moved then return false, "cannot shift the glass board array" end
        end
        local placed = pcall(function() arr[index] = value end)
        if not placed then return false, "cannot insert the glass at its former index" end
        return true
    end

    local function boardArray(handler)
        if not rt.valid(handler) then return nil end
        local ok, arr = pcall(function() return handler.GlassesOnBoard end)
        if ok then return arr end
        return nil
    end

    local arrayLength

    local function removeArrayAt(arr, index)
        if arr == nil then return false end
        local before = arrayLength(arr)
        local ok = pcall(function() arr:RemoveAt(index - 1) end)
        local after = arrayLength(arr)
        if before ~= nil and after == before - 1 then return true end
        if ok then return false end
        if type(arr) == "table" and (before == nil or after == before) then
            table.remove(arr, index)
            after = arrayLength(arr)
            return before == nil or after == before - 1
        end
        return false
    end

    arrayLength = function(arr)
        if arr == nil then return nil end
        local ok, value = pcall(function() return arr:GetArrayNum() end)
        if ok and type(value) == "number" then return value end
        if type(arr) == "table" then return #arr end
        return nil
    end

    local function removeArrayAddress(arr, address)
        local n = arrayLength(arr)
        if n == nil then return nil, "selection array is unavailable" end
        for i = 1, n do
            local ok, value = pcall(function() return arr[i] end)
            if not ok then return nil, "cannot read selection array" end
            if objectAddress(value) == address then
                if not removeArrayAt(arr, i) then return nil, "cannot remove glass from selection array" end
                return i
            end
        end
        return false
    end

    local function removeAllArrayAddresses(arr, address)
        local indices = {}
        while true do
            local index, err = removeArrayAddress(arr, address)
            if index == nil then return nil, err, indices end
            if index == false then break end
            indices[#indices + 1] = index
        end
        return indices
    end

    local function selectionRegistration(glass, context)
        local subsystem = rt.actorSelectionSubsystem(context or glass)
        if not rt.valid(subsystem) then return nil, "actor selection subsystem is unavailable" end
        local ok, registered = pcall(function() return subsystem.RegisteredActors end)
        if not ok or registered == nil then return nil, "actor selection registration map is unavailable" end
        local foundOk, found = pcall(function() return registered:Find(glass) end)
        if not foundOk then return nil, "cannot inspect actor selection registration" end
        if found == nil then
            return { subsystem = subsystem, map = registered, registered = false }
        end
        local entry = found
        if type(found) == "userdata" or type(found) == "table" then
            local getOk, value = pcall(function() return found:get() end)
            if getOk and value ~= nil then entry = value end
        end
        -- Snapshot the neighbour *objects* (identity handles) instead of holding
        -- a live struct reference into the map slot: unregistering can free or
        -- reuse that slot before the token is restored.  A plain table is
        -- written back field-by-field, leaving absent neighbours zeroed.
        local neighbors = {}
        for _, field in ipairs({ "Up", "Down", "Left", "Right" }) do
            local fieldOk, value = pcall(function() return entry.Neighbors[field] end)
            if not fieldOk then return nil, "cannot read actor selection neighbors" end
            if rt.valid(value) then neighbors[field] = value end
        end
        local defaultOk, isDefault = pcall(function() return entry.bIsDefault end)
        if not defaultOk then return nil, "cannot read actor selection default flag" end
        return { subsystem = subsystem, map = registered, registered = true,
            neighbors = neighbors, isDefault = isDefault == true }
    end

    local function registrationPresent(registration, glass)
        if not registration or not rt.valid(registration.subsystem) then return nil end
        local ok, value = pcall(function() return registration.map:Find(glass) end)
        if not ok then return nil end
        return value ~= nil
    end

    local function unregisterSelectionActor(registration, glass)
        if not registration or not registration.registered then return true end
        if not rt.valid(registration.subsystem) then return false, "actor selection subsystem is unavailable" end
        local ok, err = pcall(function() registration.subsystem:UnregisterSelectableActor(glass) end)
        if not ok then return false, tostring(err) end
        if registrationPresent(registration, glass) ~= false then
            return false, "glass remains registered with the actor selection subsystem"
        end
        return true
    end

    local function restoreSelectionActor(registration, glass)
        if not registration or not registration.registered then return true end
        if not rt.valid(registration.subsystem) then return false, "actor selection subsystem is unavailable" end
        local present = registrationPresent(registration, glass)
        if present == true then return true end -- preserve an independent registration owner
        if present == nil then return false, "cannot inspect actor selection registration" end
        local ok, err = pcall(function()
            registration.subsystem:RegisterSelectableActor(
                glass, registration.neighbors, registration.isDefault)
        end)
        if not ok then return false, tostring(err) end
        if registrationPresent(registration, glass) ~= true then
            return false, "glass registration was not restored to actor selection subsystem"
        end
        return true
    end

    local function arrayIndexByAddress(arr, address)
        local n = arrayLength(arr)
        if n == nil then return nil, "selection array is unavailable" end
        for i = 1, n do
            local ok, value = pcall(function() return arr[i] end)
            if not ok then return nil, "cannot read selection array" end
            if objectAddress(value) == address then return i end
        end
        return false
    end

    local function restoreSelectionCandidates(snapshots, glass, address)
        for i = #snapshots, 1, -1 do
            local snapshot = snapshots[i]
            if rt.valid(snapshot.command) and rt.valid(glass) then
                local ok, candidates = pcall(function() return snapshot.command.CandidateGlasses end)
                if ok and candidates == snapshot.candidates then
                    local present, inspectErr = arrayIndexByAddress(candidates, address)
                    if present == nil then return false, inspectErr or "cannot inspect selection candidates during restore" end
                    local n = arrayLength(candidates)
                    if n == nil then return false, "cannot count selection candidates during restore" end
                    local count = 0
                    for index = 1, n do
                        local candidateOk, candidate = pcall(function() return candidates[index] end)
                        if not candidateOk then return false, "cannot read selection candidates during restore" end
                        if objectAddress(candidate) == address then count = count + 1 end
                    end
                    for _, index in ipairs(snapshot.indices) do
                        if count >= #snapshot.indices then break end
                        local inserted, err = insertArrayAt(candidates, index, glass)
                        if not inserted then return false, err end
                        count = count + 1
                    end
                end
            end
        end
        return true
    end

    local function selectionCandidates(glass, address)
        local snapshots = {}
        for _, command in ipairs(rt.findAll("BCS_ChobiCommand_WaitSelectGlass")) do
            if rt.valid(command) and not rt.isCDO(command) then
                local ok, candidates = pcall(function() return command.CandidateGlasses end)
                if ok and candidates ~= nil then
                    local indices, err, partial = removeAllArrayAddresses(candidates, address)
                    if partial and #partial > 0 then
                        snapshots[#snapshots + 1] = {
                            command = command, candidates = candidates, indices = partial,
                        }
                    end
                    if indices == nil then
                        local restored, restoreErr = restoreSelectionCandidates(snapshots, glass, address)
                        if not restored then
                            return nil, tostring(err) .. "; candidate rollback failed: " .. tostring(restoreErr)
                        end
                        return nil, err
                    elseif #indices > 0 then
                        snapshots[#snapshots + 1] = {
                            command = command, candidates = candidates, indices = indices,
                        }
                    end
                end
            end
        end
        return snapshots
    end

    local function boardIndexByAddress(list, address)
        if address == nil then return nil end
        for i, glass in ipairs(list or {}) do
            if objectAddress(glass) == address then return i end
        end
        return nil
    end

    local GLOBAL_MAX_INT32 = 2147483647

    local function positiveInt(value, field)
        if type(value) ~= "number" or value ~= value or value == math.huge
            or value == -math.huge or value ~= math.floor(value)
            or value <= 0 or value > GLOBAL_MAX_INT32 then
            return nil, (field or "value") .. " must be a positive integer within the int32 range"
        end
        return value, nil
    end

    function ctrl.setGlassLabel(target, label)
        if type(label) ~= "string" then return nil, "label must be a string" end
        local g, err = resolveGlass(target)
        if not g then return nil, err end
        local key = objectKey(g) .. ":label"
        local layer, layerErr = pushLayer("glassLabelSlots", key,
            function() return readLabel(g) end,
            function(value) return writeLabel(g, value) end,
            labelEqual, label)
        if not layer then return nil, layerErr end
        return commandToken("setGlassLabel", function()
            return clearLayer("glassLabelSlots", layer)
        end, { target = g, address = objectAddress(g), label = label })
    end

    function ctrl.addGlass(drinkOrId, opts)
        opts = opts or {}
        if type(opts) ~= "table" then return nil, "addGlass options must be a table" end
        local drink = drinkOrId
        if type(drink) == "number" then drink = rt.findDrinkById(drink) end
        if type(drink) == "table" and type(drink.drinkId) == "number" then
            drink = rt.findDrinkById(drink.drinkId)
        end
        if not rt.valid(drink) then return nil, "drink asset not found" end
        local list, handler, mg = rawGlasses()
        if not rt.valid(handler) then return nil, "glass placement handler is unavailable" end
        local placer = opts.placer
        if not rt.valid(placer) and rt.valid(mg) then placer = mg.Player end
        if not rt.valid(placer) then placer = rt.playerDrinker(mg) end
        if not rt.valid(placer) and rt.valid(mg) then placer = mg.Bartender end
        if not rt.valid(placer) then placer = rt.famDrinker(mg) end

        local before = {}
        for _, glass in ipairs(list) do
            local address = objectAddress(glass)
            if address ~= nil then before[address] = true end
        end
        local ok, added
        if rt.valid(mg) and type(mg.AddGlassToBoard) == "function" then
            ok, added = pcall(function() return mg:AddGlassToBoard(drink, placer) end)
            if not ok then return nil, tostring(added) end
        else
            ok, added = pcall(function() return handler:AddGlassToBoard(drink, placer) end)
            if not ok then return nil, tostring(added) end
        end
        added = rt.valid(added) and added or nil
        local after = rawGlasses()
        if not added then
            for _, glass in ipairs(after) do
                local address = objectAddress(glass)
                if address ~= nil and not before[address] then added = glass; break end
            end
        end
        if not added then return nil, "AddGlassToBoard did not add a glass" end
        local addedAddress = objectAddress(added)
        if addedAddress == nil then return nil, "added glass has no identity" end

        return commandToken("addGlass", function()
            if not rt.valid(added) then return true end
            local now, h = rawGlasses()
            local index = boardIndexByAddress(now, addedAddress)
            if index == nil then return true end
            if not rt.valid(h) then return false, "glass placement handler is unavailable" end
            local rok, result = pcall(function() return h:RemoveGlassFromBoard(added) end)
            if not rok then return false, tostring(result) end
            local check = rawGlasses()
            if boardIndexByAddress(check, addedAddress) ~= nil then
                return false, "added glass is still on the board after cleanup"
            end
            return true
        end, { target = added, address = addedAddress, drinkId = drink.DrinkID })
    end

    function ctrl.removeRandomGlass(opts)
        opts = opts or {}
        if type(opts) ~= "table" then
            if type(opts) == "string" then opts = { target = opts }
            else opts = { index = opts } end
        end
        local list, handler = rawGlasses()
        if #list == 0 then return nil, "there are no glasses on the board" end
        local index
        if opts.target ~= nil or opts.glass ~= nil then
            local target, err = resolveGlass(opts.target or opts.glass)
            if not target then return nil, err end
            index = boardIndexByAddress(list, objectAddress(target))
            if index == nil then return nil, "selected glass is not on the board" end
        else
            index = tonumber(opts.index) or math.random(#list)
            if index < 1 or index > #list or index ~= math.floor(index) then
                return nil, "glass index is out of range"
            end
        end
        if not rt.valid(handler) then return nil, "glass placement handler is unavailable" end
        local target = list[index]
        local targetAddress = objectAddress(target)
        if targetAddress == nil then return nil, "glass has no identity" end
        local previousAddress = index > 1 and objectAddress(list[index - 1]) or nil
        local nextAddress = index < #list and objectAddress(list[index + 1]) or nil
        local originalHidden = readHidden(target)
        local selectionRegistration, selectionRegistrationErr = selectionRegistration(target, handler)
        if not selectionRegistration then
            return nil, selectionRegistrationErr or "actor selection registration is unavailable"
        end
        local selectionSnapshots, selectionErr = selectionCandidates(target, targetAddress)
        if not selectionSnapshots then return nil, selectionErr end
        local function rollbackRemoval(reason, restoreVisibility)
            local rollbackErrors = {}
            if restoreVisibility then
                local hiddenOk, hiddenErr = writeHidden(target, originalHidden)
                if not hiddenOk then rollbackErrors[#rollbackErrors + 1] = "visibility: " .. tostring(hiddenErr) end
            end
            local candidateOk, candidateErr = restoreSelectionCandidates(selectionSnapshots, target, targetAddress)
            if not candidateOk then rollbackErrors[#rollbackErrors + 1] = "candidates: " .. tostring(candidateErr) end
            local registrationOk, registrationErr = restoreSelectionActor(selectionRegistration, target)
            if not registrationOk then rollbackErrors[#rollbackErrors + 1] = "registration: " .. tostring(registrationErr) end
            if #rollbackErrors > 0 then reason = reason .. "; rollback failed: " .. table.concat(rollbackErrors, "; ") end
            return nil, reason
        end
        local unregistered, unregisterErr = unregisterSelectionActor(selectionRegistration, target)
        if not unregistered then
            return rollbackRemoval("cannot remove glass from actor selection subsystem: " .. tostring(unregisterErr), false)
        end
        local arr = boardArray(handler)
        if arr == nil then
            return rollbackRemoval("glass board array is unavailable", false)
        end
        local hok, herr = writeHidden(target, true)
        if not hok then
            return rollbackRemoval("cannot hide the removed glass: " .. tostring(herr), false)
        end
        local removed = removeArrayAt(arr, index)
        if not removed then
            return rollbackRemoval("cannot remove the glass from the board", true)
        end
        local check = rawGlasses()
        if boardIndexByAddress(check, targetAddress) ~= nil then
            local reason = "glass is still on the board after removal"
            local rollbackIndex = math.min(index, #check + 1)
            local restored, restoreErr = insertArrayAt(arr, rollbackIndex, target)
            if not restored then reason = reason .. "; board rollback failed: " .. tostring(restoreErr) end
            return rollbackRemoval(reason, true)
        end
        return commandToken("removeRandomGlass", function()
            local now, h = rawGlasses()
            if not rt.valid(target) then return true end
            local present = boardIndexByAddress(now, targetAddress)
            local currentHidden = readHidden(target)
            if present == nil then
                local insertIndex = 1
                for i, glass in ipairs(now) do
                    if objectAddress(glass) == nextAddress then insertIndex = i; break end
                end
                if insertIndex == 1 and previousAddress ~= nil then
                    for i, glass in ipairs(now) do
                        if objectAddress(glass) == previousAddress then insertIndex = i + 1; break end
                    end
                end
                if insertIndex == 1 and previousAddress == nil and nextAddress == nil then
                    insertIndex = math.min(index, #now + 1)
                end
                local array = boardArray(h)
                if array == nil then return false, "glass board array is unavailable" end
                local ok, err = insertArrayAt(array, insertIndex, target)
                if not ok then return false, err end
                local checkNow = rawGlasses()
                if boardIndexByAddress(checkNow, targetAddress) == nil then
                    return false, "removed glass was not restored to the board"
                end
            end
            local selectionRestored, selectionRestoreErr = restoreSelectionActor(selectionRegistration, target)
            if not selectionRestored then return false, selectionRestoreErr end
            local restoredCandidates, candidateRestoreErr = restoreSelectionCandidates(
                selectionSnapshots, target, targetAddress)
            if not restoredCandidates then return false, candidateRestoreErr end
            if currentHidden == true then
                local hok2, herr2 = writeHidden(target, originalHidden == true)
                if not hok2 then return false, tostring(herr2) end
            end
            return true
        end, { target = target, address = targetAddress, index = index,
            selectionCount = #selectionSnapshots })
    end

    function ctrl.breakAllGlasses(opts)
        opts = opts or {}
        if type(opts) ~= "table" then opts = {} end
        -- No reflected BreakAllGlasses UFunction exists. The script command is
        -- data consumed by the Chobi runner and is destructive/non-reversible.
        -- Provide a reversible board-removal operation instead of pretending
        -- visibility alone represents broken gameplay state.
        local initial = rawGlasses()
        local tokens = {}
        for i = #initial, 1, -1 do
            local token, err = ctrl.removeRandomGlass({ index = i })
            if not token then
                local rollbackErrors = {}
                for j = #tokens, 1, -1 do
                    local ok, restoreErr = tokens[j]:clear()
                    if ok ~= true then rollbackErrors[#rollbackErrors + 1] = tostring(restoreErr) end
                end
                local suffix = #rollbackErrors > 0 and ("; rollback failed: " .. table.concat(rollbackErrors, "; ")) or ""
                return nil, "cannot reversibly remove all glasses: " .. tostring(err) .. suffix
            end
            tokens[#tokens + 1] = token
        end
        return commandToken("breakAllGlasses", function()
            for i = #tokens, 1, -1 do
                local ok, err = tokens[i]:clear()
                if not ok then return false, err end
            end
            return true
        end, { actors = #initial, behavior = "reversible-board-removal" })
    end

    function ctrl.arrangeGlassesSymmetric(spacingScale)
        local scale = spacingScale == nil and 1.0 or tonumber(spacingScale)
        if type(scale) ~= "number" or scale ~= scale or scale == math.huge
            or scale == -math.huge or scale <= 0 then
            return nil, "spacingScale must be a finite positive number"
        end
        local list, handler = rawGlasses()
        if not rt.valid(handler) then return nil, "glass placement handler is unavailable" end
        local before = {}
        for i, glass in ipairs(list) do
            before[i] = { glass = glass, address = objectAddress(glass), transform = readTransform(glass) }
        end
        local ok, err = pcall(function() return handler:ArrangeGlassesSymmetric(scale) end)
        if not ok then return nil, tostring(err) end
        local layers = {}
        for _, item in ipairs(before) do
            if rt.valid(item.glass) and item.transform ~= nil then
                local after = readTransform(item.glass)
                if after ~= nil and not transformEqual(item.transform, after) then
                    local layer = recordLayer("glassTransformSlots",
                        tostring(item.address or objectKey(item.glass)) .. ":transform",
                        function() return readTransform(item.glass) end,
                        function(value) return writeTransform(item.glass, value) end,
                        transformEqual, item.transform, after)
                    layers[#layers + 1] = layer
                end
            end
        end
        return commandToken("arrangeGlassesSymmetric", function()
            for i = #layers, 1, -1 do
                local rok, rerr = clearLayer("glassTransformSlots", layers[i])
                if not rok then return false, rerr end
            end
            return true
        end, { scale = scale, changed = #layers })
    end

    function ctrl.setFamAlcoholMax(value, opts)
        local cap, verr = positiveInt(value, "fam alcohol max")
        if not cap then return nil, verr end
        opts = opts or {}
        if type(opts) ~= "table" then return nil, "setFamAlcoholMax options must be a table" end
        local fam = rt.famDrinker()
        if not rt.valid(fam) then return nil, "Femme drinker is not available" end
        local status = fam.DrinkerStatus
        if not rt.valid(status) then return nil, "Femme drinker status is not available" end
        local original = readFamCap(status)
        if original == nil then return nil, "Femme alcohol cap is not readable" end
        local key = objectKey(status) .. ":max"
        local layer, lerr = pushLayer("famCapSlots", key,
            function() return readFamCap(status) end,
            function(v) return writeFamCap(status, v) end,
            scalarEqual, cap)
        if not layer then return nil, lerr end
        return commandToken("setFamAlcoholMax", function()
            return clearLayer("famCapSlots", layer)
        end, { value = cap, previous = original, fam = fam, status = status })
    end

    function ctrl.countUpFamAlcoholMax(delta, opts)
        local amount, verr = positiveInt(delta == nil and 1 or delta, "delta")
        if not amount then return nil, verr end
        local fam = rt.famDrinker()
        if not rt.valid(fam) then return nil, "Femme drinker is not available" end
        local status = fam.DrinkerStatus
        if not rt.valid(status) then return nil, "Femme drinker status is not available" end
        local current = readFamCap(status)
        if current == nil then return nil, "Femme alcohol cap is not readable" end
        local target = current + amount
        if target > GLOBAL_MAX_INT32 then target = GLOBAL_MAX_INT32 end
        local token, err = ctrl.setFamAlcoholMax(target, opts)
        if not token then return nil, err end
        token.kind = "countUpFamAlcoholMax"
        token.delta = amount
        return token
    end

    -----------------------------------------------------------------------------------------------
    -- skipTurn / skipSelection / skipConsumption
    -----------------------------------------------------------------------------------------------

    local function matchesWho(ruleWho, targetWho)
        return ruleWho == "both" or ruleWho == targetWho
    end

    local function evaluateSkip(kind, targetWho)
        local ctx = {
            kind = kind,
            who = targetWho,
            phase = state.currentPhase,
            turn = state.turnCount,
        }
        for i = #state.skipRules, 1, -1 do
            local r = state.skipRules[i]
            if r.active then
                local modeMatch = r.mode == kind or r.mode == "turn"
                if r.fn then
                    local ok, res = pcall(r.fn, ctx)
                    if ok and (res == true or res == kind or res == "turn") then
                        if r.remaining ~= nil then
                            r.remaining = r.remaining - 1
                            if r.remaining <= 0 then r.active = false end
                        end
                        return true
                    end
                elseif modeMatch and matchesWho(r.who, targetWho) then
                    if r.remaining ~= nil then
                        r.remaining = r.remaining - 1
                        if r.remaining <= 0 then r.active = false end
                    end
                    return true
                end
            end
        end
        return false
    end

    local function endCurrentSelectionPhase(ability)
        local ps = rt.phaseSubsystem()
        if ps and type(ps.EndGamePhase) == "function" then
            local ok, res = pcall(function() return ps:EndGamePhase() end)
            if ok and res ~= false then return true end
        end
        if rt.valid(ability) and type(ability.K2_EndAbility) == "function" then
            local ok = pcall(function() ability:K2_EndAbility() end)
            if ok then return true end
        end
        return false
    end

    local function ensureSkipHooks()
        if not state.hooks.selectPlayer then
            state.hooks.selectPlayer = true
            rt.registerHook(PATHS.selectGlassPlayer, nil, function(ability)
                if evaluateSkip("selection", "player") then
                    endCurrentSelectionPhase(ability)
                end
            end)
        end
        if not state.hooks.selectBartender then
            state.hooks.selectBartender = true
            rt.registerHook(PATHS.selectGlassBartender, nil, function(ability)
                if evaluateSkip("selection", "fam") then
                    endCurrentSelectionPhase(ability)
                end
            end)
        end
        if not state.hooks.selectedBoth then
            state.hooks.selectedBoth = true
            rt.registerHook(PATHS.selectedGlassBoth, function()
                local list, _, mg = rawGlasses()
                for _, targetWho in ipairs({ "player", "fam" }) do
                    local anySelected = false
                    for _, g in ipairs(list) do
                        local okSel, sel = pcall(function() return rt.whoForDrinker(g.SelectedBy, mg) end)
                        if okSel and sel == targetWho then
                            anySelected = true
                            break
                        end
                    end
                    if anySelected and evaluateSkip("consumption", targetWho) then
                        for _, g in ipairs(list) do
                            local okSel, sel = pcall(function() return rt.whoForDrinker(g.SelectedBy, mg) end)
                            if okSel and sel == targetWho then
                                pcall(function() g.EffectToDrink.Multiplier = 0 end)
                            end
                        end
                    end
                end
            end)
        end
        if not state.hooks.drink then
            state.hooks.drink = true
            rt.registerHook(PATHS.drink, function(comp, drinkData)
                local targetWho = "player"
                pcall(function()
                    local owner = comp.OwnerDrinker
                    local w = rt.whoForDrinker(owner)
                    if w then targetWho = w end
                end)
                if evaluateSkip("consumption", targetWho) then
                    pcall(function()
                        if drinkData ~= nil and type(drinkData.Empty) == "function" then
                            drinkData:Empty()
                        end
                    end)
                end
            end)
        end
    end

    function ctrl.skipTurn(optsOrMode)
        ensureSkipHooks()
        local rule = { id = nextId(), mode = "turn", who = "both", remaining = 1, active = true }
        if type(optsOrMode) == "function" then
            rule.fn = optsOrMode
            rule.remaining = nil
        elseif type(optsOrMode) == "string" then
            if optsOrMode ~= "turn" and optsOrMode ~= "selection" and optsOrMode ~= "consumption" then
                error("skipTurn mode must be 'turn', 'selection', or 'consumption'", 2)
            end
            rule.mode = optsOrMode
        elseif type(optsOrMode) == "table" then
            local mode = optsOrMode.mode or "turn"
            if mode ~= "turn" and mode ~= "selection" and mode ~= "consumption" then
                error("skipTurn mode must be 'turn', 'selection', or 'consumption'", 2)
            end
            rule.mode = mode
            local who = optsOrMode.who or "both"
            if who == "bartender" then who = "fam" end
            if who ~= "player" and who ~= "fam" and who ~= "both" then
                error("skipTurn who must be 'player', 'fam', or 'both'", 2)
            end
            rule.who = who
            if optsOrMode.count ~= nil then
                rule.remaining = tonumber(optsOrMode.count)
            elseif optsOrMode.persist then
                rule.remaining = nil
            end
            if type(optsOrMode.when) == "function" then rule.fn = optsOrMode.when end
        elseif optsOrMode ~= nil then
            error("skipTurn expects nil, mode string, options table, or predicate function", 2)
        end

        state.skipRules[#state.skipRules + 1] = rule
        return function()
            rule.active = false
        end
    end

    function ctrl.skipSelection(optsOrWho)
        local o = { mode = "selection" }
        if type(optsOrWho) == "string" then
            o.who = optsOrWho
        elseif type(optsOrWho) == "table" then
            for k, v in pairs(optsOrWho) do o[k] = v end
            o.mode = "selection"
        elseif type(optsOrWho) == "function" then
            return ctrl.skipTurn(function(ctx)
                if ctx.kind ~= "selection" then return false end
                return optsOrWho(ctx) and "selection" or false
            end)
        end
        return ctrl.skipTurn(o)
    end

    function ctrl.skipConsumption(optsOrWho)
        local o = { mode = "consumption" }
        if type(optsOrWho) == "string" then
            o.who = optsOrWho
        elseif type(optsOrWho) == "table" then
            for k, v in pairs(optsOrWho) do o[k] = v end
            o.mode = "consumption"
        elseif type(optsOrWho) == "function" then
            return ctrl.skipTurn(function(ctx)
                if ctx.kind ~= "consumption" then return false end
                return optsOrWho(ctx) and "consumption" or false
            end)
        end
        return ctrl.skipTurn(o)
    end

    -----------------------------------------------------------------------------------------------
    -- endsCardPhase guards
    -----------------------------------------------------------------------------------------------

    local function evalCardPhaseGuards(ctx)
        local decision = nil
        for _, g in ipairs(state.cardPhaseGuards) do
            if g.active then
                local ok, res = pcall(g.fn, ctx)
                if ok and type(res) == "boolean" then
                    decision = res
                end
            end
        end
        return decision
    end

    local function applyForceMoveToSelectGlass(decision)
        if decision == nil then return end
        for _, ab in ipairs(rt.findAll("GA_MainGameState_SelectTrickCard_C")) do
            if rt.valid(ab) and not rt.isCDO(ab) then
                pcall(function()
                    ab["Forve Move To Select Glass"] = decision
                end)
            end
        end
    end

    local function ensureCardPhaseHooks()
        if state.hooks.trick then return end
        state.hooks.trick = true
        rt.registerHook(PATHS.notifyTrickUsed, function(_, skillItemParam)
            local skillItem = skillItemParam
            pcall(function()
                if type(skillItemParam) == "userdata" and type(skillItemParam.get) == "function" then
                    skillItem = skillItemParam:get()
                end
            end)
            local cardId
            pcall(function()
                if rt.valid(skillItem) then cardId = skillItem.SkillItemID end
            end)
            local decision = evalCardPhaseGuards({
                cardId = cardId,
                skillItem = skillItem,
                phase = state.currentPhase,
                turn = state.turnCount,
            })
            applyForceMoveToSelectGlass(decision)
        end)
        rt.registerHook(PATHS.runSkillItemV2, nil, function(ability, skillItemParam)
            local skillItem = skillItemParam
            pcall(function()
                if type(skillItemParam) == "userdata" and type(skillItemParam.get) == "function" then
                    skillItem = skillItemParam:get()
                end
            end)
            local cardId
            pcall(function()
                if rt.valid(skillItem) then cardId = skillItem.SkillItemID end
            end)
            local decision = evalCardPhaseGuards({
                cardId = cardId,
                skillItem = skillItem,
                phase = state.currentPhase,
                turn = state.turnCount,
            })
            if decision ~= nil and rt.valid(ability) then
                pcall(function()
                    ability["Forve Move To Select Glass"] = decision
                end)
            end
        end)
    end

    function ctrl.endsCardPhase(guardOrId, maybeBool)
        ensureCardPhaseHooks()
        local fn
        if type(guardOrId) == "function" then
            fn = guardOrId
        elseif type(guardOrId) == "boolean" then
            local val = guardOrId
            fn = function() return val end
        elseif type(guardOrId) == "number" then
            if type(maybeBool) ~= "boolean" then
                error("endsCardPhase(cardId, boolean) requires a boolean second argument", 2)
            end
            local targetId, val = guardOrId, maybeBool
            fn = function(ctx)
                if ctx.cardId == targetId then return val end
                return nil
            end
        elseif type(guardOrId) == "table" then
            local targetId = guardOrId.cardId
            local val = guardOrId.ends
            if type(val) ~= "boolean" then
                error("endsCardPhase({ cardId, ends }) requires boolean 'ends'", 2)
            end
            fn = function(ctx)
                if targetId == nil or ctx.cardId == targetId then return val end
                return nil
            end
        else
            error("endsCardPhase expects a function, boolean, cardId+boolean, or table", 2)
        end

        local entry = { id = nextId(), fn = fn, active = true }
        state.cardPhaseGuards[#state.cardPhaseGuards + 1] = entry
        return function()
            entry.active = false
        end
    end

    -----------------------------------------------------------------------------------------------
    -- temporary hand tokens
    -----------------------------------------------------------------------------------------------

    local function ensureGameEventTracking()
        if state.hooks.gameEvents then return end
        state.hooks.gameEvents = true
        gameOn("gameStart", function()
            state.turnCount = 0
            state.glassCount = { both = 0, player = 0, fam = 0 }
        end)
        gameOn("phase", function(name)
            state.currentPhase = name
        end)
        gameOn("turnStart", function()
            state.turnCount = state.turnCount + 1
            for i = #state.tempTokens, 1, -1 do
                local tok = state.tempTokens[i]
                if tok.active and tok.turns ~= nil then
                    tok.turns = tok.turns - 1
                    if tok.turns <= 0 then
                        tok:remove()
                    end
                end
            end
        end)
        gameOn("battleEnd", function()
            for i = #state.tempTokens, 1, -1 do
                local tok = state.tempTokens[i]
                if tok.active and tok.removeOnBattleEnd then
                    tok:remove()
                end
            end
        end)
    end

    local function currentItems(pp)
        if not rt.valid(pp) then return nil, false end
        local arr
        pcall(function() arr = pp:GetCurrentSkillItems() end)
        if arr == nil then pcall(function() arr = pp.CurrentSkillItems end) end
        if arr == nil then return nil, false end
        if type(arr) == "table" then
            -- A plain table must expose a raw GetArrayNum.  This keeps
            -- native-like test arrays whose elements sit behind a numeric
            -- __index working (1.3.3 API sweep) while failing closed before
            -- any metatable method lookup when GetArrayNum is synthesized.
            if rawget(arr, "GetArrayNum") == nil then return nil, false end
        end
        local count
        if not pcall(function() count = arr:GetArrayNum() end) or type(count) ~= "number"
            or count ~= count or count == math.huge or count < 0
            or count ~= math.floor(count) then
            return nil, false
        end
        local out = {}
        for i = 1, count do
            local ok, item = pcall(function() return arr[i] end)
            if not ok or item == nil then return nil, false end
            local okAddr, address = pcall(function() return item:GetAddress() end)
            if not okAddr or address == nil then return nil, false end
            out[#out + 1] = item
        end
        return out, true
    end

    local function itemAddress(item)
        if item == nil then return nil end
        local ok, address = pcall(function() return item:GetAddress() end)
        return ok and address or nil
    end

    local function itemById(item)
        for _, key in ipairs({ "SkillItemID", "Id", "ID" }) do
            local ok, value = pcall(function() return item[key] end)
            if ok and type(value) == "number" then return value end
        end
        return nil
    end

    local function findItemAddress(items, address)
        if address == nil then return nil end
        for _, item in ipairs(items or {}) do
            if itemAddress(item) == address then return item end
        end
        return nil
    end

    local function refreshHand(pp)
        local refreshed = false
        pcall(function()
            local hand = rt.findLive("BCS_HandCardsWidget")
            if rt.valid(hand) then
                local items
                pcall(function() items = pp:GetCurrentSkillItems() end)
                if items == nil then pcall(function() items = pp.CurrentSkillItems end) end
                if items ~= nil then
                    refreshed = pcall(function() hand:SyncHandCards(items) end)
                    if not refreshed then
                        refreshed = pcall(function() hand:SyncHandCards(pp.CurrentSkillItems) end)
                    end
                end
            end
        end)
        pcall(function()
            local mg = rt.mainGame()
            if mg and rt.valid(mg.SkillItemPlacementHandler) and type(mg.SkillItemPlacementHandler.OnHandRearranged) == "function" then
                mg.SkillItemPlacementHandler:OnHandRearranged()
            end
            if not refreshed and type(pp.NotifyCurrentSkillItemsRearranged) == "function" then
                pp:NotifyCurrentSkillItemsRearranged()
            end
        end)
        return refreshed
    end

    local function itemKey(item)
        local id = itemById(item)
        if id ~= nil then return "id:" .. tostring(id) end
        return "addr:" .. tostring(itemAddress(item))
    end

    -- Match an expected hand list to the actual list one-to-one.  Exact live
    -- addresses win first; engine-recreated clones (new address, same card
    -- identity) are then matched by SkillItemID in order.
    local function matchItems(expected, actual)
        local map, used = {}, {}
        local actualByAddress = {}
        for j, item in ipairs(actual or {}) do
            local address = itemAddress(item)
            if address ~= nil then actualByAddress[address] = j end
        end
        for i, item in ipairs(expected or {}) do
            local address = itemAddress(item)
            local j = address ~= nil and actualByAddress[address] or nil
            if j ~= nil and not used[j] then
                map[i] = j
                used[j] = true
            end
        end
        for i, item in ipairs(expected or {}) do
            if map[i] == nil then
                local key = itemKey(item)
                for j, candidate in ipairs(actual or {}) do
                    if not used[j] and itemKey(candidate) == key then
                        map[i] = j
                        used[j] = true
                        break
                    end
                end
            end
        end
        local leftovers = {}
        for j, item in ipairs(actual or {}) do
            if not used[j] then leftovers[#leftovers + 1] = item end
        end
        return map, leftovers
    end

    local function addItem(curPp, item)
        if type(curPp.AddCurrentSkillItemAllowOverLimit) == "function" then
            local ok, err = pcall(function() curPp:AddCurrentSkillItemAllowOverLimit(item) end)
            if not ok then return false, tostring(err) end
            return true
        elseif type(curPp.AddCurrentSkillItem) == "function" then
            local ok, err = pcall(function() curPp:AddCurrentSkillItem(item) end)
            if not ok then return false, tostring(err) end
            return true
        end
        return false, "AddCurrentSkillItem is unavailable"
    end

    -- Point surviving temp tokens at the instances the engine left in the hand
    -- after a clear/recreate cycle.  Cards removed/consumed before this operation
    -- are absent from `pre`, so they are never resurrected.
    local function reconcileTokens(stateTable, pre, beforeIndex, after, map, exceptToken)
        for k, item in ipairs(pre or {}) do
            if k ~= beforeIndex then
                local expectedIndex = k < beforeIndex and k or (k - 1)
                local finalIndex = map[expectedIndex]
                local finalItem = finalIndex and after[finalIndex] or nil
                local address = itemAddress(item)
                if address ~= nil and finalItem ~= nil then
                    local finalAddress = itemAddress(finalItem)
                    for _, token in ipairs(stateTable.tempTokens or {}) do
                        if token ~= exceptToken and token.active and token._address == address then
                            token._asset = finalItem
                            token._address = finalAddress
                            token._id = itemById(finalItem) or token._id
                        end
                    end
                end
            end
        end
    end

    function ctrl.addTempCard(cardIdOrAsset, cardOpts)
        ensureGameEventTracking()
        cardOpts = cardOpts or {}
        local baseAsset
        if type(cardIdOrAsset) == "number" then
            baseAsset = rt.findSkillItemById(cardIdOrAsset)
            if not rt.valid(baseAsset) then
                return nil, "skill item id " .. tostring(cardIdOrAsset) .. " not found"
            end
        elseif rt.valid(cardIdOrAsset) then
            baseAsset = cardIdOrAsset
        else
            return nil, "invalid card id or asset"
        end

        local pp = rt.progress()
        if not rt.valid(pp) then return nil, "player progress subsystem not available" end

        local turns = cardOpts.turns
        if turns == nil then turns = 1 end
        if turns == 0 or turns == false then turns = nil end

        local before = currentItems(pp)
        if before == nil then return nil, "cannot read current skill items" end
        local beforeAddresses = {}
        for _, item in ipairs(before) do
            local address = itemAddress(item)
            if address ~= nil then beforeAddresses[address] = true end
        end

        local instance = baseAsset
        pcall(function()
            if type(pp.MakeSkillItemInstance) == "function" then
                local inst = pp:MakeSkillItemInstance(baseAsset, pp)
                if rt.valid(inst) then instance = inst end
            end
        end)
        local cardId = itemById(instance)

        -- `MakeSkillItemInstance` returns a fresh data-asset clone on this build.
        -- An actor variant instead carries `SkillItemData`, so point that at the
        -- source asset to preserve `ItemName` and the Rank1 description map.
        pcall(function()
            if instance ~= baseAsset then
                instance.SkillItemData = baseAsset
            end
        end)

        local function applyOptions(card)
            pcall(function()
                if turns ~= nil then
                    card.bAutoRemove = true
                    card.AutoRemoveRemainTurn = turns
                end
                if cardOpts.faceDown ~= nil then card.bIsFaceDown = cardOpts.faceDown == true end
                if cardOpts.sealed ~= nil then card.bIsSealed = cardOpts.sealed == true end
            end)
        end
        applyOptions(instance)

        local allowOver = cardOpts.allowOverLimit ~= false
        local okAdd, errAdd = pcall(function()
            if allowOver and type(pp.AddCurrentSkillItemAllowOverLimit) == "function" then
                pp:AddCurrentSkillItemAllowOverLimit(instance)
            elseif type(pp.AddCurrentSkillItem) == "function" then
                pp:AddCurrentSkillItem(instance)
            else
                error("AddCurrentSkillItem unavailable")
            end
        end)
        if not okAdd then return nil, tostring(errAdd) end

        -- The engine may store a fresh clone rather than the object passed in.
        -- Track the object that actually landed in the hand, otherwise removal
        -- cannot address it and would silently report success.
        local after = currentItems(pp)
        if after == nil then return nil, "cannot verify the added card" end
        local stored = nil
        for i = #after, 1, -1 do
            local item = after[i]
            local address = itemAddress(item)
            if address ~= nil and not beforeAddresses[address]
                and (cardId == nil or itemById(item) == cardId) then
                stored = item
                break
            end
        end
        if stored == nil then return nil, "card was not added to the current hand" end
        instance = stored
        local instanceAddress = itemAddress(instance)
        if instanceAddress == nil then return nil, "added card has no address" end
        cardId = itemById(instance) or cardId
        applyOptions(instance)

        -- Refresh the live hand immediately.  `BCS_HandCardsWidget:SyncHandCards`
        -- is the safe native entry point used by the game while a hand is on
        -- screen (SelectTrickCard/DrawCard); the placement-subsystem notification
        -- remains as a fallback when no hand widget is present.
        local handRefreshed = refreshHand(pp)

        local token = {
            active = true,
            turns = turns,
            removeOnBattleEnd = cardOpts.removeOnBattleEnd ~= false,
            _asset = instance,
            _address = instanceAddress,
            _id = cardId,
            _handRefreshed = handRefreshed,
        }
        function token:isActive() return self.active end
        function token:turnsRemaining() return self.turns end
        function token:id() return self._id end
        function token:asset() return self._asset end
        function token:remove()
            if not self.active then return false, "token is not active" end
            if self._address == nil then return false, "card identity is unavailable" end
            local curPp = rt.progress()
            if not rt.valid(curPp) then return false, "player progress subsystem not available" end
            local pre = currentItems(curPp)
            if pre == nil then return false, "cannot read current skill items" end
            local ownedIndex, ownedItem = nil, nil
            for i, item in ipairs(pre) do
                if itemAddress(item) == self._address then
                    ownedIndex, ownedItem = i, item
                    break
                end
            end
            -- Gameplay may have consumed the temporary card already.  That is a
            -- successful cleanup: do not touch or recreate anything else.
            if ownedIndex == nil then
                self.active = false
                refreshHand(curPp)
                return true, nil
            end
            if type(curPp.RemoveCurrentSkillItem) ~= "function" then
                return false, "RemoveCurrentSkillItem is unavailable"
            end

            -- Snapshot the hand immediately before this removal, excluding only
            -- the owned temporary instance.  Cards consumed earlier are absent
            -- and cards acquired meanwhile stay; only collateral removals from
            -- the engine call itself are restored below.
            local expected = {}
            for i, item in ipairs(pre) do
                if i ~= ownedIndex then expected[#expected + 1] = item end
            end

            local ok, err = pcall(function() curPp:RemoveCurrentSkillItem(ownedItem) end)
            if not ok then return false, tostring(err) end
            local after = currentItems(curPp)
            if after == nil then return false, "cannot verify card removal" end
            if findItemAddress(after, self._address) ~= nil then
                return false, "card is still in the hand after removal"
            end

            local map, leftovers = matchItems(expected, after)
            local missing = {}
            for i, item in ipairs(expected) do
                if map[i] == nil then missing[#missing + 1] = item end
            end
            for _, item in ipairs(missing) do
                local added, addErr = addItem(curPp, item)
                if not added then return false, "cannot restore hand card: " .. tostring(addErr) end
            end
            local final = currentItems(curPp)
            if final == nil then return false, "cannot verify the restored hand" end
            map, leftovers = matchItems(expected, final)
            for i, item in ipairs(expected) do
                if map[i] == nil then
                    return false, "hand card is missing after removal (" .. itemKey(item) .. ")"
                end
            end
            if #leftovers > 0 then
                return false, "unexpected hand card after removal (" .. itemKey(leftovers[1]) .. ")"
            end
            if findItemAddress(final, self._address) ~= nil then
                return false, "card is still in the hand after removal"
            end

            reconcileTokens(state, pre, ownedIndex, final, map, self)
            self.active = false
            refreshHand(curPp)
            return true, nil
        end

        state.tempTokens[#state.tempTokens + 1] = token
        return token
    end

    function ctrl.removeTempCard(token)
        if type(token) == "table" and type(token.remove) == "function" then
            return token:remove()
        end
        return false
    end

    -----------------------------------------------------------------------------------------------
    -- Opponent Trick AI (Femme's FamSkill decisions)
    -----------------------------------------------------------------------------------------------

    local function deref(v)
        if v == nil then return nil end
        if type(v) == "userdata" or type(v) == "table" then
            local okParam, g = pcall(function() return v.get and v:get() or nil end)
            if okParam and g ~= nil and g ~= v then return g end
            local okGet, obj = pcall(function() return v.Get and v:Get() or nil end)
            if okGet and obj ~= nil and obj ~= v then return obj end
            local okLoad, loaded = pcall(function() return v.Load and v:Load() or nil end)
            if okLoad and loaded ~= nil and loaded ~= v then return loaded end
            local okStr, path = pcall(function() return v.ToString and v:ToString() or nil end)
            if okStr and type(path) == "string" and path ~= "" then
                local loadAsset = rawget(_G, "LoadAsset")
                if type(loadAsset) == "function" then
                    local clean = path:gsub("%.[^%.]+$", "")
                    local okA, asset = pcall(loadAsset, path)
                    if not okA or not rt.valid(asset) then
                        okA, asset = pcall(loadAsset, clean)
                    end
                    if okA and rt.valid(asset) then return asset end
                end
            end
        end
        return v
    end

    local function famCardId(card)
        if not rt.valid(card) then return nil end
        for _, key in ipairs({ "SkillItemID", "Id", "ID" }) do
            local ok, value = pcall(function() return card[key] end)
            if ok and type(value) == "number" and value == math.floor(value) then return value end
        end
        return nil
    end

    local function famCardName(card)
        if not rt.valid(card) then return nil end
        for _, key in ipairs({ "ItemName", "Name", "DisplayName" }) do
            local ok, value = pcall(function() return card[key] end)
            if ok and value ~= nil then
                local text = rt.textStr(value)
                if text ~= "" then return text end
            end
        end
        local ok, name = pcall(function() return card:GetName() end)
        return ok and type(name) == "string" and name or nil
    end

    local function isFamSkillCard(card)
        if not rt.valid(card) then return false end
        local fn = rt.fullName(card) or ""
        if fn:find("FamSkillItem", 1, true) then return true end
        local okCls, cls = pcall(function()
            local c = card.GetClass and card:GetClass() or nil
            if c and c.GetFName then return c:GetFName():ToString() end
        end)
        return okCls and type(cls) == "string" and cls:find("FamSkillItem", 1, true) ~= nil
    end

    local function addUniqueCard(out, seen, value)
        value = deref(value)
        if not rt.valid(value) or rt.isCDO(value) then return end
        local addr = itemAddress(value) or tostring(value)
        if seen[addr] then return end
        seen[addr] = true
        out[#out + 1] = value
    end

    local function collectOpponentHand(mg)
        local out, seen = {}, {}
        if rt.valid(mg) then
            for _, key in ipairs({ "CurrentFamSkills", "LastSuggestedFamSkill",
                "PendingNextFamSkill", "CurrentFamSkill" }) do
                local ok, value = pcall(function() return mg[key] end)
                if ok and value ~= nil then
                    if type(value) == "table" or (type(value) == "userdata" and type(value.GetArrayNum) == "function") then
                        for _, item in ipairs(rt.toArray(value)) do addUniqueCard(out, seen, item) end
                    else
                        addUniqueCard(out, seen, value)
                    end
                end
            end
            local rule
            pcall(function() rule = mg.MainGameRule end)
            if rt.valid(rule) then
                local ok, arr = pcall(function() return rule.FamSkillItemDataAssets end)
                if ok and arr ~= nil then
                    for _, item in ipairs(rt.toArray(arr)) do addUniqueCard(out, seen, item) end
                end
            end
        end
        return out
    end

    local function findFamCardById(id)
        if type(id) ~= "number" or id ~= math.floor(id) then return nil end
        for _, card in ipairs(rt.findAll("BCS_FamSkillItemDataAsset")) do
            if rt.valid(card) and not rt.isCDO(card) and famCardId(card) == id then return card end
        end
        -- The asset may not be loaded in every scene yet.  The game uses the
        -- same deterministic path for all 19 vanilla Fam tricks.
        local load = rawget(_G, "LoadAsset")
        if type(load) == "function" and id > 0 and id < 1000 then
            local name = string.format("DA_FamSkillItem_%04d", id)
            local path = "/Game/Bacchus/Gameplay/MainGame/SkillItem/FamSkill/" .. name .. "." .. name
            local ok, card = pcall(load, path)
            if ok and rt.valid(card) then return card end
        end
        for _, card in ipairs(rt.findAll("BCS_SkillItemDataAsset")) do
            if rt.valid(card) and not rt.isCDO(card) and famCardId(card) == id then
                local fn = rt.fullName(card) or ""
                if fn:find("FamSkill", 1, true) then return card end
            end
        end
        return nil
    end

    local function famCardInfo(card, index)
        if not rt.valid(card) then return nil end
        local info = { index = index, card = card, id = famCardId(card), name = famCardName(card) }
        pcall(function() info.requiredAlcohol = card.RequiredAlcohol end)
        pcall(function() info.requiredAlcoholPercent = card.RequiredFamAlcoholPercent end)
        pcall(function() info.changeCost = card.ChangeCost end)
        local okUse, usable = pcall(function() return card:HasUsableTrick() end)
        if okUse and type(usable) == "boolean" then info.usable = usable end
        return info
    end

    local function opponentGlasses()
        local ok, list = pcall(ctrl.getGlasses)
        if ok and type(list) == "table" then return list end
        return {}
    end

    local function cardInHand(card, hand)
        for _, item in ipairs(hand) do
            if rt.sameObj(item, card) then return true end
        end
        return false
    end

    local function abilityKey(ability)
        return itemAddress(ability) or tostring(ability)
    end

    local function abilityCard(ability)
        if not rt.valid(ability) then return nil end
        local ok, card = pcall(function() return ability["Fam Skill Data"] end)
        if ok then return card end
        return nil
    end

    local function fieldMatches(current, expected)
        if current == nil or expected == nil then
            return current == nil and expected == nil
        end
        if type(current) == "table" or type(current) == "userdata" then
            if type(expected) == "table" or type(expected) == "userdata" then
                return rt.sameObj(current, expected)
            end
        end
        return current == expected
    end

    local function readAbilityField(ability)
        if not rt.valid(ability) then return nil, false end
        local ok, value = pcall(function() return ability["Fam Skill Data"] end)
        return value, ok
    end

    local function readLastField(mg)
        if not rt.valid(mg) then return nil, false end
        local ok, value = pcall(function() return mg.LastSuggestedFamSkill end)
        return value, ok
    end

    local function writeAbilityField(ability, value)
        if not rt.valid(ability) then return false, "invalid ability" end
        local ok, err = pcall(function() ability["Fam Skill Data"] = value end)
        if not ok then return false, tostring(err) end
        local current, readOk = readAbilityField(ability)
        if not readOk or not fieldMatches(current, value) then
            return false, "ability field did not read back as written"
        end
        return true, nil
    end

    local function writeLastField(mg, value)
        if not rt.valid(mg) then return false, "invalid main game subsystem" end
        local ok, err = pcall(function() mg.LastSuggestedFamSkill = value end)
        if not ok then return false, tostring(err) end
        local current, readOk = readLastField(mg)
        if not readOk or not fieldMatches(current, value) then
            return false, "LastSuggestedFamSkill did not read back as written"
        end
        return true, nil
    end

    -- Each field is guarded independently.  A field is owned only while it
    -- still holds the value this decision last wrote; an external change
    -- (including nil) permanently releases that field so cleanup/fallback never
    -- overwrites another owner's value.
    local function updateDecisionField(decision, kind, desired)
        local field = decision.fields and decision.fields[kind]
        if not field or not field.active then return end
        local current, readOk
        if kind == "ability" then
            current, readOk = readAbilityField(decision.ability)
        else
            current, readOk = readLastField(decision.mg)
        end
        if not readOk or not fieldMatches(current, field.value) then
            field.active = false
            return
        end
        if fieldMatches(current, desired) then
            field.value = desired
            return
        end
        local ok
        if kind == "ability" then
            ok = writeAbilityField(decision.ability, desired)
        else
            ok = writeLastField(decision.mg, desired)
        end
        if ok then
            field.value = desired
        else
            field.active = false
            log.warn("[battle] onOpponentTrickSelect could not update %s while rebalancing owners",
                kind == "ability" and "ability Fam Skill Data" or "LastSuggestedFamSkill")
        end
    end

    local function applyDecisionAction(decision, action)
        if type(decision) ~= "table" then return action end
        decision.action = action
        decision.skip = action ~= nil and action.skip == true
        decision.card = action and action.card or nil
        local overrideCard = decision.card
        if overrideCard ~= nil and decision.original ~= nil
            and fieldMatches(overrideCard, decision.original) then
            overrideCard = nil
        end
        local desiredCard = overrideCard or decision.original
        local desiredLast = overrideCard or decision.originalLast
        updateDecisionField(decision, "ability", desiredCard)
        updateDecisionField(decision, "last", desiredLast)
        if decision.proposed ~= nil then
            if decision.skip then
                state.lastOpponentTrick = { proposed = famCardId(decision.proposed), skipped = true }
            elseif decision.card ~= nil then
                state.lastOpponentTrick = { proposed = famCardId(decision.proposed), played = famCardId(decision.card) }
            end
        end
        return action
    end

    local function effectiveDecisionAction(decision)
        local action
        for _, contribution in ipairs(decision.contributions or {}) do
            local listener = contribution.listener
            if listener and listener.active and contribution.action then
                action = contribution.action
            end
        end
        return action
    end

    local function rebalanceDecision(decision)
        if type(decision) ~= "table" then return end
        applyDecisionAction(decision, effectiveDecisionAction(decision))
    end

    local function clearDecision(key, decision)
        rebalanceDecision(decision)
        state.opponentAbilityDecisions[key] = nil
        if state.pendingAbilityApply == decision then state.pendingAbilityApply = nil end
    end

    local function restoreAllAbilityDecisions()
        local keys = {}
        for key in pairs(state.opponentAbilityDecisions) do keys[#keys + 1] = key end
        for _, key in ipairs(keys) do
            clearDecision(key, state.opponentAbilityDecisions[key])
        end
        state.opponentAbilityDecisions = {}
        state.pendingAbilityApply = nil
    end

    local function rebalanceDecisionsForListener(listener)
        local touched = {}
        for key, decision in pairs(state.opponentAbilityDecisions) do
            if type(decision) == "table" then
                for _, contribution in ipairs(decision.contributions or {}) do
                    if contribution.listener == listener then
                        touched[#touched + 1] = key
                        break
                    end
                end
            end
        end
        for _, key in ipairs(touched) do
            local decision = state.opponentAbilityDecisions[key]
            if decision then rebalanceDecision(decision) end
        end
        if #state.opponentTrickListeners == 0 then restoreAllAbilityDecisions() end
    end

    local function resolveOpponentAction(result, hand, partner)
        if result == nil then return nil end
        if result == false or result == "skip" then return { skip = true } end
        if type(result) == "table" and result.skip == true then return { skip = true } end

        local out = {}
        local cardSpec, partnerSpec
        if type(result) == "number" then
            cardSpec = result
        elseif rt.valid(result) then
            if not isFamSkillCard(result) then return { invalid = "override asset is not a FamSkill card" } end
            cardSpec = result
        elseif type(result) == "table" then
            cardSpec = result.card or result.id
            partnerSpec = result.partner
            if cardSpec == nil and type(result.index) == "number" then
                cardSpec = hand[result.index]
                if cardSpec == nil then return { invalid = "override index is out of range" } end
            end
        else
            return { invalid = true }
        end

        local function resolve(spec)
            if spec == nil then return nil, nil end
            if type(spec) == "number" then
                for _, card in ipairs(hand) do
                    if famCardId(card) == spec then return card, nil end
                end
                if #hand == 0 then
                    local card = findFamCardById(spec)
                    if card ~= nil then return card, nil end
                end
                return nil, "FamSkill id " .. tostring(spec) .. " is not in Femme's hand"
            end
            if rt.valid(spec) then
                if not isFamSkillCard(spec) then
                    return nil, "override asset is not a FamSkill card"
                end
                if #hand > 0 and not cardInHand(spec, hand) then
                    return nil, "override is not in Femme's hand"
                end
                return spec, nil
            end
            return nil, "override must be a FamSkill id, asset, or { index = n }"
        end

        local card, err = resolve(cardSpec)
        if cardSpec ~= nil and card == nil then out.invalid = err or "invalid override" end
        out.card = card
        if partnerSpec ~= nil then
            local pc, perr = resolve(partnerSpec)
            if pc == nil then out.invalid = perr or "invalid partner override"
            else out.partner = pc end
        end
        if out.card == nil and out.partner == nil and not out.invalid then return nil end
        return out
    end

    local function evaluateOpponentTrickHandlers(mg, candidate, partner)
        local hand = collectOpponentHand(mg)
        if #state.opponentTrickListeners == 0 then return nil, hand, {} end
        local ctx = {
            hand = {},
            glasses = opponentGlasses(),
            candidate = famCardInfo(candidate, nil),
            partner = famCardInfo(partner, nil),
            combo = partner ~= nil,
            turn = gameState().turn,
            phase = state.currentPhase,
        }
        for i, card in ipairs(hand) do ctx.hand[i] = famCardInfo(card, i) end
        local action
        local contributions = {}
        for _, listener in ipairs(state.opponentTrickListeners) do
            if listener.active then
                local contribution = { listener = listener, action = nil }
                local ok, result = pcall(listener.fn, ctx)
                if ok then
                    local parsed = resolveOpponentAction(result, hand, partner)
                    if parsed and parsed.invalid then
                        log.warn("[battle] onOpponentTrickSelect ignored invalid result: %s", tostring(parsed.invalid))
                    elseif parsed then
                        contribution.action = parsed
                        if listener.active then action = parsed end
                    end
                else
                    log.warn("[battle] onOpponentTrickSelect callback error: %s", tostring(result))
                end
                contributions[#contributions + 1] = contribution
            end
        end
        return action, hand, contributions
    end

    local function runOpponentTrickHandlers(mg, candidate, partner)
        local action, hand = evaluateOpponentTrickHandlers(mg, candidate, partner)
        return action, hand
    end

    local function runAbilityDecision(ability, mg)
        if not rt.valid(ability) then return nil end
        local key = abilityKey(ability)
        local existing = state.opponentAbilityDecisions[key]
        if existing then return existing end
        if #state.opponentTrickListeners == 0 then return nil end
        local proposed = abilityCard(ability)
        if not rt.valid(proposed) then return nil end
        mg = mg or rt.mainGame() or rt.findLive("BCS_MainGameSubsystem")
        local originalLast
        if rt.valid(mg) then pcall(function() originalLast = mg.LastSuggestedFamSkill end) end
        local action, _hand, contributions = evaluateOpponentTrickHandlers(mg, proposed, nil)
        local decision = {
            handled = true, proposed = proposed, original = proposed,
            originalLast = originalLast, ability = ability, mg = mg,
            contributions = contributions,
            fields = {
                ability = { active = true, value = proposed },
                last = { active = true, value = originalLast },
            },
        }
        applyDecisionAction(decision, effectiveDecisionAction(decision))
        state.opponentAbilityDecisions[key] = decision
        -- The event may be driven from Lua (where Accept's pre hook can be
        -- deferred), so arm the dedupe at activation time as well.  The next
        -- matching ApplyFamSkill consumes it without re-running handlers.
        state.pendingAbilityApply = decision
        return decision
    end

    local function ensureOpponentTrickHooks()
        if state.hooks.opponentTrick then return end
        state.hooks.opponentTrick = true
        -- Game-driven Femme Trick suggestions run through this Blueprint ability.
        -- Its K2_ActivateAbility picks the random FamSkill into `Fam Skill Data`
        -- before returning; overriding that property here changes the card the
        -- game's own Accept/AI flow applies.  Blueprint activity is dispatched
        -- synchronously from the engine, unlike Lua-invoked native Final calls.
        for _, path in ipairs({
            "/Script/Bacchus.BCS_MainGameSubsystem:Start",
            "/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck",
            "/Script/Bacchus.BCS_MainGameSubsystem:NotifyTrickUsed",
            "/Script/Bacchus.BCS_MainGameSubsystem:OnPlayerDrinkedForAchievement",
        }) do
            rt.registerHook(path, function(...)
                local o = deref(select(1, ...))
                if rt.valid(o) then rt.cacheMainGame(o) end
            end)
        end
        rt.registerHook(PATHS.selectTrickActivate, nil, function(...)
            local ability = deref(select(1, ...))
            if rt.valid(ability) and not rt.isCDO(ability) then
                local ok, fn = pcall(function() return ability.OnSelected_Card end)
                if ok and type(fn) == "function" then state.selectTrickAbility = ability end
            end
        end)
        rt.registerHook(PATHS.suggestActivate, nil, function(...)
            local ability = deref(select(1, ...))
            if not rt.valid(ability) then return end
            local key = abilityKey(ability)
            -- A reused ability is a new decision; never serve the previous
            -- decision or its override.
            state.opponentAbilityDecisions[key] = nil
            state.pendingAbilityApply = nil
            runAbilityDecision(ability)
        end)
        rt.registerHook(PATHS.suggestAccept,
            function(...)
                local ability = deref(select(1, ...))
                if not rt.valid(ability) then return end
                local key = abilityKey(ability)
                local decision = state.opponentAbilityDecisions[key]
                if #state.opponentTrickListeners == 0 then
                    if decision then clearDecision(key, decision) end
                    return
                end
                if decision == nil then decision = runAbilityDecision(ability) end
                if decision and decision.skip then
                    clearDecision(key, decision)
                    local n = select("#", ...)
                    local ctx = select(n, ...)
                    if ctx and type(ctx.skip) == "function" then pcall(function() ctx:skip() end) end
                elseif decision then
                    state.pendingAbilityApply = decision
                end
            end,
            function(...)
                local ability = deref(select(1, ...))
                if rt.valid(ability) then state.opponentAbilityDecisions[abilityKey(ability)] = nil end
            end)
        rt.registerHook(PATHS.applyFamSkill, function(mg, param, ctx)
            if #state.opponentTrickListeners == 0 then
                state.pendingAbilityApply = nil
                return
            end
            local candidate = param and type(param.get) == "function" and param:get() or param
            local action
            local pending = state.pendingAbilityApply
            if pending and (rt.sameObj(candidate, pending.proposed)
                or (pending.card ~= nil and rt.sameObj(candidate, pending.card))) then
                action = pending.action
                state.pendingAbilityApply = nil
            else
                action = runOpponentTrickHandlers(mg, candidate, nil)
            end
            if not action then return end
            local played = action.card
            if action.skip then
                state.lastOpponentTrick = { proposed = famCardId(candidate), skipped = true }
                if ctx and type(ctx.skip) == "function" then pcall(function() ctx:skip() end) end
                return
            end
            if played then
                state.lastOpponentTrick = { proposed = famCardId(candidate), played = famCardId(played) }
                if not rt.sameObj(played, candidate) and param and type(param.set) == "function" then
                    local ok, err = pcall(function() param:set(played) end)
                    if not ok then log.warn("[battle] onOpponentTrickSelect could not replace card: %s", tostring(err)) end
                end
            end
        end)
        rt.registerHook(PATHS.applyFamSkillCombo, function(mg, primaryParam, partnerParam, ctx)
            state.pendingAbilityApply = nil
            if #state.opponentTrickListeners == 0 then return end
            local primary = primaryParam and type(primaryParam.get) == "function" and primaryParam:get() or primaryParam
            local partner = partnerParam and type(partnerParam.get) == "function" and partnerParam:get() or partnerParam
            local action = runOpponentTrickHandlers(mg, primary, partner)
            if not action then return end
            if action.skip then
                state.lastOpponentTrick = { proposed = famCardId(primary), partner = famCardId(partner), skipped = true, combo = true }
                if ctx and type(ctx.skip) == "function" then pcall(function() ctx:skip() end) end
                return
            end
            state.lastOpponentTrick = { proposed = famCardId(primary), played = famCardId(action.card or primary),
                partner = famCardId(action.partner or partner), combo = true }
            if action.card and not rt.sameObj(action.card, primary) and primaryParam and type(primaryParam.set) == "function" then
                pcall(function() primaryParam:set(action.card) end)
            end
            if action.partner and not rt.sameObj(action.partner, partner) and partnerParam and type(partnerParam.set) == "function" then
                pcall(function() partnerParam:set(action.partner) end)
            end
        end)
    end

    function ctrl.onOpponentTrickSelect(fn)
        if type(fn) ~= "function" then error("onOpponentTrickSelect expects a function", 2) end
        ensureOpponentTrickHooks()
        local listener = { id = nextId(), fn = fn, active = true }
        state.opponentTrickListeners[#state.opponentTrickListeners + 1] = listener
        return function()
            if not listener.active then return false end
            listener.active = false
            for i, entry in ipairs(state.opponentTrickListeners) do
                if entry == listener then table.remove(state.opponentTrickListeners, i); break end
            end
            rebalanceDecisionsForListener(listener)
            return true
        end
    end

    -----------------------------------------------------------------------------------------------
    -- Hand limit & overflow UI
    -----------------------------------------------------------------------------------------------

    local function activeHandLimitRule()
        local rule
        for _, entry in ipairs(state.handLimitRules) do
            if entry.active then rule = entry end
        end
        return rule
    end

    -- Returns the getter value followed by the explicit unlimited flag.  Only
    -- an explicit unlimited rule reports the 9999 sentinel; a finite rule keeps
    -- its exact value even at 9999, 10000 or INT32_MAX.
    local function effectiveHandLimit()
        local rule = activeHandLimitRule()
        if not rule then return nil end
        if rule.unlimited then return UNLIMITED_HAND_LIMIT, true end
        return rule.value, false
    end

    local function handCountValue(pp)
        local items, complete = currentItems(pp)
        if items == nil or not complete then return nil end
        return #items
    end

    local function handLimitUiRule()
        local rule
        for _, entry in ipairs(state.handLimitRules) do
            if entry.active and entry.overflow ~= false and entry.ui
                and type(entry.ui.panel) == "function" then
                rule = entry
            end
        end
        return rule
    end

    local OVERFLOW_PAGE_SIZE = 5

    local function destroyHandLimitPanel()
        local panel = state.handLimitPanel
        state.handLimitPanel = nil
        state.handLimitPanelSig = nil
        state.handLimitPanelUi = nil
        state.handLimitPanelPage = 1
        if panel ~= nil then
            pcall(function() panel:destroy() end)
        end
    end

    local function reachableHandAddresses()
        local out, status = {}, "unavailable"
        for _, widget in ipairs(rt.findAll("BCS_HandCardsWidget")) do
            if rt.valid(widget) and not rt.isCDO(widget) then
                local inView
                pcall(function() inView = widget:IsInViewport() end)
                if inView ~= false then
                    local ok, arr = pcall(function() return widget.ActivatableSkillDatas end)
                    if not ok then
                        return {}, "failed"
                    elseif arr ~= nil then
                        local list, complete = rt.toArray(arr)
                        if not complete then return {}, "failed" end
                        for _, item in ipairs(list) do
                            item = deref(item)
                            if item == nil then return {}, "failed" end
                            local okAddr, address = pcall(function() return item:GetAddress() end)
                            if not okAddr or address == nil then return {}, "failed" end
                            out[address] = true
                        end
                        status = "read"
                    end
                end
            end
        end
        return out, status
    end

    local function isSelectTrickAbility(ability)
        if not rt.valid(ability) or rt.isCDO(ability) then return false end
        local okActive, active = pcall(function() return ability.bIsActive end)
        if okActive and active == false then return false end
        local ok, fn = pcall(function() return ability.OnSelected_Card end)
        return ok and type(fn) == "function"
    end

    local function findSelectTrickAbility()
        for _, ability in ipairs(rt.findAll("GA_MainGameState_SelectTrickCard_C")) do
            if isSelectTrickAbility(ability) then
                state.selectTrickAbility = ability
                return ability
            end
        end
        if isSelectTrickAbility(state.selectTrickAbility) then return state.selectTrickAbility end
        return nil
    end

    local function cardUsableNow(card)
        local mg = rt.mainGame() or rt.findLive("BCS_MainGameSubsystem")
        if not rt.valid(mg) then return false, "main game subsystem not available" end
        local okFn, fn = pcall(function() return mg.CanUseTrick end)
        if not okFn or type(fn) ~= "function" then
            return false, "CanUseTrick is unavailable"
        end
        local okCall, allowed = pcall(function() return mg:CanUseTrick(card) end)
        if not okCall then
            return false, "CanUseTrick failed: " .. tostring(allowed)
        end
        if type(allowed) ~= "boolean" then
            return false, "CanUseTrick returned a non-boolean result"
        end
        if allowed == false then
            return false, "CanUseTrick returned false"
        end
        return true, nil
    end

    local refreshHandLimitUi

    local function selectOverflowCard(entry)
        local card = entry and entry.card
        local pp = rt.progress()
        if not rt.valid(card) or not rt.valid(pp) then
            state.lastOverflowSelect = { ok = false, reason = "card or progress unavailable" }
            refreshHandLimitUi(false)
            return false
        end
        local items = currentItems(pp) or {}
        local live = false
        for _, item in ipairs(items) do
            if rt.sameObj(item, card) then live = true; break end
        end
        if not live then
            state.lastOverflowSelect = { ok = false, reason = "card is no longer in hand", id = entry.id }
            log.warn("[battle] overflow selection rejected: card is no longer in hand")
            refreshHandLimitUi(false)
            return false
        end
        local usable, reason = cardUsableNow(card)
        if not usable then
            state.lastOverflowSelect = { ok = false, reason = reason or "card is not usable", id = entry.id }
            log.warn("[battle] overflow selection rejected: %s", tostring(reason))
            refreshHandLimitUi(false)
            return false
        end
        local ability = findSelectTrickAbility()
        if not ability then
            state.lastOverflowSelect = { ok = false, reason = "SelectTrickCard phase is not available", id = entry.id }
            log.warn("[battle] overflow selection rejected: SelectTrickCard phase is not available")
            refreshHandLimitUi(false)
            return false
        end
        local ok, err = pcall(function() ability:OnSelected_Card(card) end)
        if not ok then
            state.lastOverflowSelect = { ok = false, reason = tostring(err), id = entry.id }
            log.warn("[battle] overflow selection failed: %s", tostring(err))
            refreshHandLimitUi(false)
            return false
        end
        state.lastOverflowSelect = { ok = true, id = entry.id, address = entry.address }
        log.info("[battle] overflow select id=%s address=%s", tostring(entry.id), tostring(entry.address))
        refreshHandLimitUi(false)
        return true
    end

    refreshHandLimitUi = function(force)
        local rule = handLimitUiRule()
        local pp = rt.progress()
        if not rule or not rt.valid(pp) then destroyHandLimitPanel(); return end
        local items = currentItems(pp)
        local baseline = state.handLimitBaseline
        if items == nil or not baseline then destroyHandLimitPanel(); return end
        local nativeCap = baseline.limit or baseline.base or 0
        if #items <= nativeCap then destroyHandLimitPanel(); return end
        local reachable, reachStatus = reachableHandAddresses()
        if reachStatus ~= "read" then
            if reachStatus == "failed" then
                log.warn("[battle] hand overflow UI skipped: widget array read failed or incomplete")
            end
            destroyHandLimitPanel()
            return
        end
        local entries, parts = {}, {}
        for i, item in ipairs(items) do
            local address = itemAddress(item)
            if address ~= nil and not reachable[address] then
                local entry = { card = item, address = address, id = famCardId(item), name = famCardName(item) or "" }
                entries[#entries + 1] = entry
                parts[#parts + 1] = tostring(i) .. ":" .. tostring(address) .. ":" .. tostring(entry.id or "")
            end
        end
        if #entries == 0 then destroyHandLimitPanel(); return end
        local sig = table.concat(parts, ",")
        local pageCount = math.max(1, math.ceil(#entries / OVERFLOW_PAGE_SIZE))
        if state.handLimitPanelSig ~= sig then
            state.handLimitPanelPage = 1
        end
        local page = state.handLimitPanelPage or 1
        if page < 1 then page = 1 end
        if page > pageCount then page = pageCount end
        if not force and state.handLimitPanel ~= nil and state.handLimitPanelSig == sig
            and state.handLimitPanelPage == page then
            return
        end
        local panel = state.handLimitPanel
        if panel ~= nil and (state.handLimitPanelUi ~= rule.ui or type(panel.clear) ~= "function") then
            destroyHandLimitPanel()
            panel = nil
        end
        local err
        if panel ~= nil then
            pcall(function() panel:hide() end)
            pcall(function() panel:clear(string.format("Hand overflow (%d)", #entries)) end)
        else
            panel, err = rule.ui.panel({
                title = string.format("Hand overflow (%d)", #entries),
                x = 48, y = 132, width = 520, height = 420, z = 60, input = false,
            })
        end
        state.handLimitPanelPage = page
        state.handLimitPanelUi = rule.ui
        if panel == nil then
            log.warn("[battle] overflow hand panel unavailable: %s", tostring(err))
            return
        end
        pcall(function()
            panel:text(string.format("Page %d/%d - %d card(s) not shown by the native hand panel",
                page, pageCount, #entries))
        end)
        local first = (page - 1) * OVERFLOW_PAGE_SIZE + 1
        local last = math.min(#entries, first + OVERFLOW_PAGE_SIZE - 1)
        for index = first, last do
            local entry = entries[index]
            local short = entry.address and tostring(entry.address):sub(-5) or "?"
            local label = string.format("Use ID %s %s [%s]", tostring(entry.id or "?"), tostring(entry.name), short)
            pcall(function()
                panel:button(label, function()
                    selectOverflowCard(entry)
                end)
            end)
        end
        if pageCount > 1 then
            if page > 1 then
                pcall(function()
                    panel:button("Overflow prev", function()
                        state.handLimitPanelPage = math.max(1, page - 1)
                        refreshHandLimitUi(true)
                    end)
                end)
            end
            if page < pageCount then
                pcall(function()
                    panel:button("Overflow next", function()
                        state.handLimitPanelPage = math.min(pageCount, page + 1)
                        refreshHandLimitUi(true)
                    end)
                end)
            end
        end
        pcall(function() panel:show() end)
        state.handLimitPanel = panel
        state.handLimitPanelSig = sig
    end

    local function ensureHandLimitHooks()
        if not state.hooks.handLimit then
            state.hooks.handLimit = true
            -- The native hook passes every declared parameter (including the
            -- `ReturnValue` slot) and appends the hook context last.  Find the
            -- context by shape so this works with and without a return slot.
            local function hookCtx(...)
                local n = select("#", ...)
                local last = n > 0 and select(n, ...) or nil
                if (type(last) == "table" or type(last) == "userdata")
                    and type(last.setReturn) == "function" then
                    return last
                end
                return nil
            end
            local function setHookReturn(value, ...)
                local ctx = hookCtx(...)
                if ctx ~= nil then pcall(function() ctx:setReturn(value) end) end
            end
            local function limitPre(...)
                local value = effectiveHandLimit()
                if value == nil then return end
                setHookReturn(value, ...)
            end
            rt.registerHook(PATHS.getHandLimit, limitPre)
            rt.registerHook(PATHS.getBaseHandLimit, limitPre)
            rt.registerHook(PATHS.getRemainingHandCapacity, function(pp, ...)
                local value, unlimited = effectiveHandLimit()
                if value == nil then return end
                if unlimited then
                    setHookReturn(UNLIMITED_HAND_LIMIT, ...)
                    return
                end
                local count = handCountValue(pp)
                if count == nil then return end
                setHookReturn(math.max(0, value - count), ...)
            end)
            rt.registerHook(PATHS.getHandOverflowCount, function(pp, ...)
                local value, unlimited = effectiveHandLimit()
                if value == nil then return end
                if unlimited then
                    setHookReturn(0, ...)
                    return
                end
                local count = handCountValue(pp)
                if count == nil then return end
                setHookReturn(math.max(0, count - value), ...)
            end)
            rt.registerHook(PATHS.selectTrickActivate, nil, function(...)
                local ability = deref(select(1, ...))
                if isSelectTrickAbility(ability) then state.selectTrickAbility = ability end
            end)
        end
        if not state.hooks.handChanges then
            state.hooks.handChanges = true
            for _, path in ipairs({
                PATHS.addCurrentSkillItem,
                PATHS.addCurrentSkillItemOverLimit,
                PATHS.removeCurrentSkillItem,
                PATHS.clearCurrentSkillItems,
                PATHS.replaceCurrentSkillItem,
                PATHS.resetCurrentSkillItemsToInitial,
                PATHS.restoreCurrentSkillItemsFromSave,
                PATHS.changeAllRandom,
                PATHS.syncHandCards,
                PATHS.syncHandCardsBp,
            }) do
                rt.registerHook(path, nil, function()
                    if #state.handLimitRules > 0 then refreshHandLimitUi() end
                end)
            end
            gameOn("gameStart", function() refreshHandLimitUi(true) end)
            gameOn("turnStart", function() refreshHandLimitUi(true) end)
            gameOn("phase", function() refreshHandLimitUi(true) end)
        end
    end

    local function captureHandLimitBaseline(pp)
        if state.handLimitBaseline ~= nil then return end
        local limit, base, prop
        if rt.valid(pp) then
            pcall(function() limit = pp:GetHandLimit() end)
            pcall(function() base = pp:GetBaseHandLimit() end)
            pcall(function() prop = pp.BaseHandLimit end)
        end
        if type(limit) ~= "number" then limit = type(base) == "number" and base or 0 end
        if type(base) ~= "number" then base = type(prop) == "number" and prop or limit end
        if type(prop) ~= "number" then prop = base end
        state.handLimitBaseline = { limit = limit, base = base, prop = prop }
        state.handLimitPpAddress = itemAddress(pp)
    end

    local function readHandLimitProperty(pp)
        if not rt.valid(pp) then return nil, "player progress subsystem not available" end
        local ok, value = pcall(function() return pp.BaseHandLimit end)
        if not ok then return nil, tostring(value) end
        if type(value) ~= "number" then return nil, "BaseHandLimit is not numeric" end
        return value, nil
    end

    -- Write and read back the native backing property.  The getters above are
    -- deferred for Lua callers, so the property is the value game/HUD consumers
    -- read; a failed write must be reported instead of silently pretending the
    -- cap was applied.
    local function writeHandLimitProperty(pp, value)
        local ok, err = pcall(function() pp.BaseHandLimit = value end)
        if not ok then return false, "BaseHandLimit write failed: " .. tostring(err) end
        local got, readErr = readHandLimitProperty(pp)
        if got == nil then return false, "BaseHandLimit read-back failed: " .. tostring(readErr) end
        if got ~= value then
            return false, string.format("BaseHandLimit write did not stick: expected %s, got %s", tostring(value), tostring(got))
        end
        return true, nil
    end

    local function syncHandLimitBaseline(pp)
        if not rt.valid(pp) then return false, "player progress subsystem not available" end
        local address = itemAddress(pp)
        if state.handLimitBaseline ~= nil and state.handLimitPpAddress ~= nil
            and address ~= nil and address ~= state.handLimitPpAddress then
            -- A new progress subsystem means a new scene/save; never restore
            -- the previous scene's property onto the new object.
            state.handLimitBaseline = nil
            state.handLimitWritten = nil
        end
        if state.handLimitBaseline == nil then captureHandLimitBaseline(pp) end
        state.handLimitPpAddress = address
        local baseline = state.handLimitBaseline
        local current = readHandLimitProperty(pp)
        if current ~= nil and state.handLimitWritten ~= nil and current ~= state.handLimitWritten then
            -- Another owner changed the native backing property while our token
            -- was active.  Rebase the restore value so clearing our token (in
            -- any order) leaves that independent change in place.
            baseline.prop = current
            baseline.base = current
            baseline.limit = current
        end
        return true, nil
    end

    -- The native getters are Blueprint-callable; when a probe or mod reads them
    -- from Lua the runtime defers the pre hook, so also write the backing
    -- property.  This is the value the game's own Blueprint/HUD consumers read.
    local function applyHandLimitProperty(pp)
        local ok, err = syncHandLimitBaseline(pp)
        if not ok then return false, err end
        local baseline = state.handLimitBaseline
        if not baseline then return false, "hand-limit baseline unavailable" end
        local rule = activeHandLimitRule()
        if rule then
            local value = rule.unlimited and UNLIMITED_HAND_LIMIT or rule.value
            local wrote, writeErr = writeHandLimitProperty(pp, value)
            if not wrote then return false, writeErr end
            state.handLimitWritten = value
            return true, nil
        end
        if state.handLimitWritten == nil then
            -- No token owned the property; nothing to restore.
            return true, nil
        end
        local wrote, writeErr = writeHandLimitProperty(pp, baseline.prop)
        if not wrote then return false, writeErr end
        state.handLimitWritten = nil
        return true, nil
    end

    function ctrl.setHandLimit(maxCards, lopts)
        lopts = lopts or {}
        local valid, validErr = validHandLimitValue(maxCards)
        if not valid then return nil, validErr end
        local pp = rt.progress()
        if not rt.valid(pp) then return nil, "player progress subsystem not available" end
        ensureHandLimitHooks()
        if not isSelectTrickAbility(state.selectTrickAbility) then
            state.selectTrickAbility = findSelectTrickAbility()
        end
        local ok, err = syncHandLimitBaseline(pp)
        if not ok then return nil, err end
        local rule = {
            id = nextId(),
            value = maxCards,
            unlimited = maxCards == nil,
            active = true,
            ui = lopts.ui,
            overflow = lopts.overflow ~= false,
            modId = lopts.modId,
        }
        state.handLimitRules[#state.handLimitRules + 1] = rule
        local wrote, writeErr = applyHandLimitProperty(pp)
        if not wrote then
            table.remove(state.handLimitRules, #state.handLimitRules)
            applyHandLimitProperty(pp)
            return nil, writeErr
        end
        refreshHandLimitUi(true)

        local token = {}
        function token:set(value)
            if not rule.active then return false, "token cleared" end
            local okSet, errSet = validHandLimitValue(value)
            if not okSet then return false, errSet end
            local oldValue, oldUnlimited = rule.value, rule.unlimited
            rule.value, rule.unlimited = value, value == nil
            local wrote, err = applyHandLimitProperty(rt.progress())
            if not wrote then
                rule.value, rule.unlimited = oldValue, oldUnlimited
                applyHandLimitProperty(rt.progress())
                return false, err
            end
            refreshHandLimitUi(true)
            return true
        end
        function token:clear()
            if not rule.active then return false, "token cleared" end
            local index
            for i, entry in ipairs(state.handLimitRules) do
                if entry == rule then index = i; break end
            end
            rule.active = false
            if index then table.remove(state.handLimitRules, index) end
            local ppNow = rt.progress()
            local wrote, err = applyHandLimitProperty(ppNow)
            if not wrote then
                -- Put the token back so a failed restore is not reported as a
                -- successful (but partially applied) clear.
                rule.active = true
                if index then table.insert(state.handLimitRules, index, rule) else
                    state.handLimitRules[#state.handLimitRules + 1] = rule
                end
                applyHandLimitProperty(ppNow)
                return false, err
            end
            if activeHandLimitRule() == nil then
                state.handLimitBaseline = nil
                state.handLimitPpAddress = nil
                destroyHandLimitPanel()
            else
                refreshHandLimitUi(true)
            end
            return true
        end
        function token:active() return rule.active == true end
        function token:value() return rule.active and not rule.unlimited and rule.value or nil end
        function token:unlimited() return rule.active and rule.unlimited == true end
        return token
    end

    function ctrl.destroyUi()
        destroyHandLimitPanel()
    end

    function ctrl.reset()
        for _, listener in ipairs(state.opponentTrickListeners) do listener.active = false end
        state.opponentTrickListeners = {}
        restoreAllAbilityDecisions()
        destroyHandLimitPanel()
    end

    -----------------------------------------------------------------------------------------------
    -- Chaos Trick exclusion (D8)
    -----------------------------------------------------------------------------------------------

    local function skillItemId(item)
        if not rt.valid(item) then return nil end
        for _, k in ipairs({ "SkillItemID", "Id", "ID" }) do
            local ok, v = pcall(function() return item[k] end)
            if ok and type(v) == "number" and v == math.floor(v) then return v end
        end
        return nil
    end

    local function resolveChaosExcludedIds()
        local ids = {}
        local needCustom = false
        for _, entry in ipairs(state.chaosExclusions) do
            if entry.active then
                if entry.allCustom then needCustom = true end
                for eid in pairs(entry.ids) do ids[eid] = true end
            end
        end
        if needCustom then
            local tricks = opts.game and opts.game.tricks
            if tricks and type(tricks.list) == "function" then
                local ok, list = pcall(tricks.list)
                if ok and type(list) == "table" then
                    for _, t in ipairs(list) do
                        if type(t) == "table" and t.custom == true and type(t.id) == "number" then
                            ids[t.id] = true
                        end
                    end
                end
            end
        end
        return ids
    end

    local function ensureChaosHook()
        if state.hooks.chaos then return end
        state.hooks.chaos = true
        rt.registerHook(PATHS.changeAllRandom,
            function(pp)
                state.pendingChaosRestore = nil
                local hasActive = false
                for _, entry in ipairs(state.chaosExclusions) do
                    if entry.active then hasActive = true; break end
                end
                if not hasActive or not rt.valid(pp) then return end
                local excluded = resolveChaosExcludedIds()
                if next(excluded) == nil then return end
                local okItems, rawItems = pcall(function() return pp:GetCurrentSkillItems() end)
                if not okItems or rawItems == nil then
                    okItems, rawItems = pcall(function() return pp.CurrentSkillItems end)
                end
                if not okItems or rawItems == nil then return end
                local items = rt.toArray(rawItems)
                local saved = {}
                for i, item in ipairs(items) do
                    local sid = skillItemId(item)
                    if sid and excluded[sid] then
                        saved[#saved + 1] = { index = i, item = item, id = sid }
                    end
                end
                if #saved > 0 then
                    state.pendingChaosRestore = { pp = pp, saved = saved }
                end
            end,
            function(pp)
                local pending = state.pendingChaosRestore
                state.pendingChaosRestore = nil
                if not pending or not rt.valid(pp) then return end
                local okAfter, rawAfter = pcall(function() return pp:GetCurrentSkillItems() end)
                if not okAfter or rawAfter == nil then
                    okAfter, rawAfter = pcall(function() return pp.CurrentSkillItems end)
                end
                local after = (okAfter and rawAfter ~= nil) and rt.toArray(rawAfter) or {}
                for _, rec in ipairs(pending.saved) do
                    local already = false
                    for _, item in ipairs(after) do
                        if skillItemId(item) == rec.id and rt.sameObj(item, rec.item) then
                            already = true; break
                        end
                    end
                    if not already then
                        local replaced = after[rec.index]
                        if replaced and not rt.sameObj(replaced, rec.item) and rt.valid(replaced) then
                            pcall(function() pp:RemoveCurrentSkillItem(replaced) end)
                        end
                        local toAdd = rec.item
                        if not rt.valid(toAdd) then
                            local baseAsset = rt.findSkillItemById(rec.id)
                            if baseAsset and type(pp.MakeSkillItemInstance) == "function" then
                                local okM, inst = pcall(function() return pp:MakeSkillItemInstance(baseAsset, pp) end)
                                if okM and rt.valid(inst) then toAdd = inst end
                            end
                        end
                        if rt.valid(toAdd) then
                            local okAdd = pcall(function() pp:AddCurrentSkillItemAllowOverLimit(toAdd) end)
                            if not okAdd then
                                pcall(function() pp:AddCurrentSkillItem(toAdd) end)
                            end
                            after[#after + 1] = toAdd
                        end
                    end
                end
            end
        )
    end

    local function normalizeChaosSpec(spec)
        if spec == true then return true, {} end
        if type(spec) == "number" and spec > 0 and spec == math.floor(spec) then
            return false, { [spec] = true }
        end
        if type(spec) == "table" then
            local allCustom = spec.allCustom == true
            local list = type(spec.ids) == "table" and spec.ids or spec
            local ids = {}
            local count = 0
            for _, v in ipairs(list) do
                if type(v) == "number" and v > 0 and v == math.floor(v) then
                    ids[v] = true
                    count = count + 1
                end
            end
            if count == 0 and not allCustom and spec.ids == nil then allCustom = true end
            return allCustom, ids
        end
        return nil, nil
    end

    function ctrl.excludeFromChaosTrick(spec)
        local allCustom, ids = normalizeChaosSpec(spec)
        if allCustom == nil then
            return nil, "excludeFromChaosTrick expects true, a trick id, a list of ids, or { ids = ... }"
        end
        ensureChaosHook()
        local entry = { id = nextId(), allCustom = allCustom, ids = ids, active = true }
        state.chaosExclusions[#state.chaosExclusions + 1] = entry
        local token = {}
        function token:clear()
            if not entry.active then return false end
            entry.active = false
            for i, e in ipairs(state.chaosExclusions) do
                if e == entry then table.remove(state.chaosExclusions, i); break end
            end
            return true
        end
        function token:active()
            return entry.active == true
        end
        return token
    end

    -----------------------------------------------------------------------------------------------
    -- Max intoxication overrides
    -----------------------------------------------------------------------------------------------

    local function applyMaxIntox()
        local curRound = gameState().round
        local pVal, fVal
        for _, rule in ipairs(state.maxIntoxRules) do
            if rule.active and (rule.round == nil or rule.round == curRound) then
                if rule.who == "player" or rule.who == "both" then pVal = rule.value end
                if rule.who == "fam" or rule.who == "both" then fVal = rule.value end
            end
        end

        local pp = rt.progress()
        local pDrinker = rt.playerDrinker()
        local pStatus = pDrinker and (function()
            local ok, s = pcall(function() return pDrinker.DrinkerStatus end)
            return ok and rt.valid(s) and s or nil
        end)() or nil

        if pVal ~= nil then
            if state.origMaxIntox.player == nil then
                local ppOrig, statusOrig
                local gsMax = gameState().alcoholMax
                if type(gsMax) == "number" and gsMax > 0 then
                    ppOrig = gsMax
                elseif rt.valid(pp) then
                    local okA, va = pcall(function() return pp.AlcoholMax end)
                    if okA and type(va) == "number" and va > 0 then
                        ppOrig = va
                    else
                        local ok, v = pcall(function() return pp.CurrentAlcoholMax end)
                        if ok and type(v) == "number" then ppOrig = v end
                    end
                end
                if pStatus then
                    local ok, v = pcall(function() return pStatus.AlcoholMax end)
                    if ok and type(v) == "number" then statusOrig = v end
                end
                if ppOrig ~= nil or statusOrig ~= nil then
                    state.origMaxIntox.player = { pp = ppOrig, status = statusOrig }
                end
            elseif type(state.origMaxIntox.player) == "table" and state.origMaxIntox.player.status == nil and pStatus then
                local ok, v = pcall(function() return pStatus.AlcoholMax end)
                if ok and type(v) == "number" then state.origMaxIntox.player.status = v end
            end
            if rt.valid(pp) then
                pcall(function() pp:SetAlcoholMax(pVal) end)
            end
            if pStatus then
                local ok = pcall(function() pStatus:SetAlcoholMax(pVal) end)
                if not ok then pcall(function() pStatus.AlcoholMax = pVal end) end
            end
        elseif state.origMaxIntox.player ~= nil then
            local orig = state.origMaxIntox.player
            state.origMaxIntox.player = nil
            local ppOrig = type(orig) == "table" and orig.pp or orig
            local statusOrig = type(orig) == "table" and orig.status or orig
            if ppOrig ~= nil and rt.valid(pp) then
                pcall(function() pp:SetAlcoholMax(ppOrig) end)
            end
            if statusOrig ~= nil and pStatus then
                local ok = pcall(function() pStatus:SetAlcoholMax(statusOrig) end)
                if not ok then pcall(function() pStatus.AlcoholMax = statusOrig end) end
            end
        end

        local fDrinker = rt.famDrinker()
        local fStatus = fDrinker and (function()
            local ok, s = pcall(function() return fDrinker.DrinkerStatus end)
            return ok and rt.valid(s) and s or nil
        end)() or nil

        if fVal ~= nil then
            if state.origMaxIntox.fam == nil and fStatus then
                local ok, v = pcall(function() return fStatus.AlcoholMax end)
                if ok and type(v) == "number" then state.origMaxIntox.fam = v end
            end
            if fStatus then
                pcall(function() fStatus:SetAlcoholMax(fVal) end)
            end
        elseif state.origMaxIntox.fam ~= nil then
            local orig = state.origMaxIntox.fam
            state.origMaxIntox.fam = nil
            if fStatus then
                pcall(function() fStatus:SetAlcoholMax(orig) end)
            end
        end
    end

    local function ensureMaxIntoxHooks()
        if state.hooks.maxIntox then return end
        state.hooks.maxIntox = true
        gameOn("gameStart", function()
            applyMaxIntox()
        end)
        gameOn("turnStart", function()
            applyMaxIntox()
        end)
        gameOn("roundChange", function()
            for i = #state.maxIntoxRules, 1, -1 do
                local rule = state.maxIntoxRules[i]
                if rule.mode == "round" and rule.round == nil then
                    rule.active = false
                    table.remove(state.maxIntoxRules, i)
                end
            end
            applyMaxIntox()
        end)
        gameOn("battleEnd", function()
            for i = #state.maxIntoxRules, 1, -1 do
                local rule = state.maxIntoxRules[i]
                if rule.mode == "round" or rule.mode == "battle" then
                    rule.active = false
                    table.remove(state.maxIntoxRules, i)
                end
            end
            applyMaxIntox()
        end)
    end

    function ctrl.setMaxIntox(value, mopts)
        if type(value) ~= "number" or value ~= value or value <= 0 then
            return nil, "setMaxIntox expects a positive number"
        end
        mopts = mopts or {}
        local who = mopts.who or "player"
        if who ~= "player" and who ~= "fam" and who ~= "both" then
            return nil, "setMaxIntox who must be 'player', 'fam', or 'both'"
        end
        local mode = mopts.mode or "dynamic"
        if mode ~= "dynamic" and mode ~= "round" and mode ~= "battle" then
            return nil, "setMaxIntox mode must be 'dynamic', 'round', or 'battle'"
        end
        local roundFilter = mopts.round
        if roundFilter ~= nil and (type(roundFilter) ~= "number" or roundFilter ~= math.floor(roundFilter)) then
            return nil, "setMaxIntox round must be an integer"
        end
        ensureMaxIntoxHooks()
        local rule = {
            id = nextId(),
            value = math.floor(value + 0.5),
            who = who,
            mode = mode,
            round = roundFilter,
            active = true,
        }
        state.maxIntoxRules[#state.maxIntoxRules + 1] = rule
        applyMaxIntox()

        local token = {}
        function token:set(newVal)
            if not rule.active then return false, "token cleared" end
            if type(newVal) ~= "number" or newVal ~= newVal or newVal <= 0 then
                return false, "setMaxIntox expects a positive number"
            end
            rule.value = math.floor(newVal + 0.5)
            applyMaxIntox()
            return true
        end
        function token:clear()
            if not rule.active then return false end
            rule.active = false
            for i, r in ipairs(state.maxIntoxRules) do
                if r == rule then table.remove(state.maxIntoxRules, i); break end
            end
            applyMaxIntox()
            return true
        end
        function token:value()
            return rule.active and rule.value or nil
        end
        return token
    end

    -----------------------------------------------------------------------------------------------
    -- phase & cadence hooks (onPhase, everyNTurns, everyNGlasses)
    -----------------------------------------------------------------------------------------------

    function ctrl.onPhase(phaseOrOpts, fn)
        ensureGameEventTracking()
        local filter, once
        if type(phaseOrOpts) == "function" then
            fn = phaseOrOpts
        elseif type(phaseOrOpts) == "string" then
            filter = { [phaseOrOpts] = true }
        elseif type(phaseOrOpts) == "table" then
            once = phaseOrOpts.once == true
            if type(phaseOrOpts.phase) == "string" then
                filter = { [phaseOrOpts.phase] = true }
            elseif type(phaseOrOpts.phase) == "table" then
                filter = {}
                for _, p in ipairs(phaseOrOpts.phase) do filter[p] = true end
            end
        else
            error("onPhase expects a function, phase name, or options table", 2)
        end
        if type(fn) ~= "function" then error("onPhase requires a callback function", 2) end

        local active = true
        local unsub
        unsub = gameOn("phase", function(name, st)
            if not active then return end
            if filter and not filter[name] then return end
            if once then
                active = false
                unsub()
            end
            fn(name, st)
        end)
        return function()
            active = false
            unsub()
        end
    end

    function ctrl.everyNTurns(n, optsOrFn, fn)
        ensureGameEventTracking()
        n = tonumber(n)
        if not n or n < 1 or n ~= math.floor(n) then
            error("everyNTurns expects a positive integer N", 2)
        end
        local turnOpts = {}
        if type(optsOrFn) == "function" then
            fn = optsOrFn
        elseif type(optsOrFn) == "table" then
            turnOpts = optsOrFn
        else
            error("everyNTurns expects a callback or options table", 2)
        end
        if type(fn) ~= "function" then error("everyNTurns requires a callback function", 2) end

        local offset = tonumber(turnOpts.offset) or 0
        local count = 0
        local lastSawTurnStart = false
        local function fireTurn(st)
            count = count + 1
            local turn = (type(st) == "table" and tonumber(st.turn)) or count
            if ((count - offset) % n) == 0 then
                fn(turn, st or gameState())
            end
        end
        local unsubStart = gameOn("gameStart", function()
            count = 0
            lastSawTurnStart = false
        end)
        local unsubTurn = gameOn("turnStart", function(st)
            lastSawTurnStart = true
            fireTurn(st)
        end)
        local unsubPhase = gameOn("phase", function(name, st)
            if name == "PlayDrinkToBoard" then
                if lastSawTurnStart then
                    lastSawTurnStart = false
                    return
                end
                fireTurn(st or gameState())
            end
        end)
        return function()
            unsubStart()
            unsubTurn()
            unsubPhase()
        end
    end

    function ctrl.everyNGlasses(n, optsOrFn, fn)
        ensureGameEventTracking()
        n = tonumber(n)
        if not n or n < 1 or n ~= math.floor(n) then
            error("everyNGlasses expects a positive integer N", 2)
        end
        local glassOpts = {}
        if type(optsOrFn) == "function" then
            fn = optsOrFn
        elseif type(optsOrFn) == "table" then
            glassOpts = optsOrFn
        else
            error("everyNGlasses expects a callback or options table", 2)
        end
        if type(fn) ~= "function" then error("everyNGlasses requires a callback function", 2) end

        local whoFilter = glassOpts.who or "both"
        if whoFilter == "bartender" then whoFilter = "fam" end
        if whoFilter ~= "both" and whoFilter ~= "player" and whoFilter ~= "fam" then
            error("everyNGlasses who must be 'both', 'player', or 'fam'", 2)
        end
        local offset = tonumber(glassOpts.offset) or 0
        local count = 0
        local unsubStart = gameOn("gameStart", function()
            if not glassOpts.persistAcrossBattles then count = 0 end
        end)
        local unsubDrink = gameOn("drink", function(arg1, arg2)
            local who, drinkInfo
            if type(arg1) == "table" then
                who = arg1.who
                drinkInfo = (type(arg1.drinks) == "table" and arg1.drinks[1]) or arg1
            else
                who = arg1
                drinkInfo = arg2
            end
            if whoFilter ~= "both" and who ~= whoFilter then return end
            count = count + 1
            if ((count - offset) % n) == 0 then
                fn(count, who, drinkInfo)
            end
        end)
        return function()
            unsubStart()
            unsubDrink()
        end
    end

    local speedCtrl = battleSpeed.new(opts)
    function ctrl.setSpeed(multiplier, sopts)
        return speedCtrl.setSpeed(multiplier, sopts)
    end
    ctrl._speed = speedCtrl

    -- Expose internal state for unit tests.
    ctrl._state = state
    ctrl._rt = rt
    return ctrl
end

---------------------------------------------------------------------------------------------------
-- shared runtime instance + per-mod facade with automatic cleanup
---------------------------------------------------------------------------------------------------

local sharedCtrl

local function getShared(Mod)
    if not sharedCtrl then
        sharedCtrl = M.new({ game = Mod and Mod.game or require("api.game") })
    end
    return sharedCtrl
end

function M.forMod(m, _api, Mod)
    local ctrl = getShared(Mod)
    local facade = {}
    local speedFacade = battleSpeed.forMod(m, _api, Mod)

    local function wrapSub(label, unsub)
        if type(unsub) == "function" then
            ownership.defer(m, label, unsub)
        end
        return unsub
    end

    function facade.onPhase(phaseOrOpts, fn)
        return wrapSub("battle.onPhase", ctrl.onPhase(phaseOrOpts, fn))
    end

    function facade.everyNTurns(n, optsOrFn, fn)
        return wrapSub("battle.everyNTurns", ctrl.everyNTurns(n, optsOrFn, fn))
    end

    function facade.everyNGlasses(n, optsOrFn, fn)
        return wrapSub("battle.everyNGlasses", ctrl.everyNGlasses(n, optsOrFn, fn))
    end

    function facade.getGlasses()
        return ctrl.getGlasses()
    end

    function facade.getGlassPositions()
        return ctrl.getGlassPositions()
    end

    function facade.modifyGlass(target, patch)
        return ctrl.modifyGlass(target, patch)
    end

    function facade.forceGlassPick(whoOrTarget, target)
        return ctrl.forceGlassPick(whoOrTarget, target)
    end

    local function command(label, dryRun, ...)
        if m ~= nil and m.enabled == false then return nil, "mod is disabled" end
        local token, err = dryRun(...)
        if token then
            ownership.defer(m, label, function()
                if token:active() then return token:clear() end
                return true
            end)
        end
        return token, err
    end

    function facade.setGlassLabel(target, label)
        return command("battle.setGlassLabel", ctrl.setGlassLabel, target, label)
    end

    function facade.addGlass(drinkOrId, opts)
        return command("battle.addGlass", ctrl.addGlass, drinkOrId, opts)
    end

    function facade.removeRandomGlass(opts)
        return command("battle.removeRandomGlass", ctrl.removeRandomGlass, opts)
    end

    function facade.breakAllGlasses(opts)
        return command("battle.breakAllGlasses", ctrl.breakAllGlasses, opts)
    end

    function facade.arrangeGlassesSymmetric(spacingScale)
        return command("battle.arrangeGlassesSymmetric", ctrl.arrangeGlassesSymmetric, spacingScale)
    end

    function facade.setFamAlcoholMax(value, opts)
        return command("battle.setFamAlcoholMax", ctrl.setFamAlcoholMax, value, opts)
    end

    function facade.countUpFamAlcoholMax(delta, opts)
        return command("battle.countUpFamAlcoholMax", ctrl.countUpFamAlcoholMax, delta, opts)
    end

    function facade.skipTurn(optsOrMode)
        return wrapSub("battle.skipTurn", ctrl.skipTurn(optsOrMode))
    end

    function facade.skipSelection(optsOrWho)
        return wrapSub("battle.skipSelection", ctrl.skipSelection(optsOrWho))
    end

    function facade.skipConsumption(optsOrWho)
        return wrapSub("battle.skipConsumption", ctrl.skipConsumption(optsOrWho))
    end

    function facade.addTempCard(cardIdOrAsset, cardOpts)
        local tok, err = ctrl.addTempCard(cardIdOrAsset, cardOpts)
        if tok then
            ownership.defer(m, "battle.tempCard", function() tok:remove() end)
        end
        return tok, err
    end

    function facade.removeTempCard(token)
        return ctrl.removeTempCard(token)
    end

    function facade.endsCardPhase(guardOrId, maybeBool)
        return wrapSub("battle.endsCardPhase", ctrl.endsCardPhase(guardOrId, maybeBool))
    end

    function facade.excludeFromChaosTrick(spec)
        local tok, err = ctrl.excludeFromChaosTrick(spec)
        if tok then
            ownership.defer(m, "battle.excludeFromChaosTrick", function() tok:clear() end)
        end
        return tok, err
    end

    function facade.setMaxIntox(value, mopts)
        local tok, err = ctrl.setMaxIntox(value, mopts)
        if tok then
            ownership.defer(m, "battle.setMaxIntox", function() tok:clear() end)
        end
        return tok, err
    end

    local function disabled()
        return m ~= nil and m.enabled == false
    end

    function facade.onOpponentTrickSelect(fn)
        if disabled() then return nil, "mod is disabled" end
        local unsub = ctrl.onOpponentTrickSelect(fn)
        return ownership.subscription(m, "battle.onOpponentTrickSelect", unsub)
    end

    function facade.setHandLimit(maxCards, lopts)
        if disabled() then return nil, "mod is disabled" end
        local options = {}
        for k, v in pairs(lopts or {}) do options[k] = v end
        if options.ui == nil then options.ui = Mod and Mod.ui or nil end
        if options.modId == nil then options.modId = m and m.id or nil end
        local tok, err = ctrl.setHandLimit(maxCards, options)
        if tok then
            ownership.defer(m, "battle.setHandLimit", function()
                if tok:active() then return tok:clear() end
                return true
            end)
        end
        return tok, err
    end

    function facade.setSpeed(multiplier, sopts)
        return speedFacade.setSpeed(multiplier, sopts)
    end

    return facade
end

function M._reset()
    if sharedCtrl and type(sharedCtrl.reset) == "function" then pcall(sharedCtrl.reset) end
    sharedCtrl = nil
    battleSpeed._reset()
end

return M
