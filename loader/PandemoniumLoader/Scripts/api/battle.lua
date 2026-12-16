-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.battle: Mod.battle. Battle phase/cadence hooks (D2) and turn/glass/card-phase
-- control APIs, with reverse-order cleanup on mod disable/reload.
local log = require("core.log")
local ownership = require("core.ownership")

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
}
M.PATHS = PATHS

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

    local function mainGame()
        return findLive("BCS_MainGameSubsystem", function(o)
            local ok, active = pcall(function()
                return valid(o.MainGameRule) or valid(o.Player) or valid(o.Bartender)
            end)
            return ok and active
        end)
    end

    local function progress()
        return findLive("BCS_PlayerProgressSubsystem")
    end

    local function phaseSubsystem()
        return findLive("BCS_GamePhaseSubsystem")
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
        if type(arr) ~= "table" and type(arr) ~= "userdata" then return {} end
        if type(arr) == "table" and arr.GetArrayNum == nil and arr.ForEach == nil then return arr end
        local out = {}
        local okEach = pcall(function()
            arr:ForEach(function(_, elem)
                local v = elem
                if type(elem) == "userdata" and type(elem.get) == "function" then
                    local okG, g = pcall(function() return elem:get() end)
                    if okG then v = g end
                end
                out[#out + 1] = v
            end)
        end)
        if okEach and #out > 0 then return out end
        local ok, n = pcall(function() return arr:GetArrayNum() end)
        if not ok or type(n) ~= "number" then return out end
        for i = 1, n do
            local okE, e = pcall(function() return arr[i] end)
            if okE then out[#out + 1] = e end
        end
        return out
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

    return {
        valid = valid,
        isCDO = isCDO,
        fullName = fullName,
        findAll = findAll,
        findFirst = findFirst,
        findLive = findLive,
        mainGame = mainGame,
        progress = progress,
        phaseSubsystem = phaseSubsystem,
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

    -- Resolves glass list from GlassPlacementHandler or FindAllOf fallback.
    local function rawGlasses()
        local mg = rt.mainGame()
        if mg then
            local okH, handler = pcall(function() return mg.GlassPlacementHandler end)
            if okH and rt.valid(handler) then
                local okG, arr = pcall(function() return handler.GlassesOnBoard end)
                if okG and arr ~= nil then
                    local list = rt.toArray(arr)
                    local out = {}
                    for _, g in ipairs(list) do
                        if rt.valid(g) and not rt.isCDO(g) then out[#out + 1] = g end
                    end
                    return out, handler, mg
                end
            end
        end
        local out = {}
        for _, g in ipairs(rt.findAll("BP_Glass_C")) do
            if rt.valid(g) and not rt.isCDO(g) then out[#out + 1] = g end
        end
        if #out == 0 then
            for _, g in ipairs(rt.findAll("BCS_Glass")) do
                if rt.valid(g) and not rt.isCDO(g) then out[#out + 1] = g end
            end
        end
        return out, nil, mg
    end

    local function glassInfo(g, index, mg)
        local info = { index = index, glass = g }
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
        if not rt.valid(pp) then return nil end
        local arr
        pcall(function() arr = pp:GetCurrentSkillItems() end)
        if arr == nil then pcall(function() arr = pp.CurrentSkillItems end) end
        if arr == nil then return nil end
        local count
        if not pcall(function() count = arr:GetArrayNum() end) or type(count) ~= "number" then
            return nil
        end
        local out = {}
        for i = 1, count do
            local ok, item = pcall(function() return arr[i] end)
            if ok and item ~= nil then
                local okAddr, address = pcall(function() return item:GetAddress() end)
                if okAddr and address ~= nil then out[#out + 1] = item end
            end
        end
        return out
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

    function facade.modifyGlass(target, patch)
        return ctrl.modifyGlass(target, patch)
    end

    function facade.forceGlassPick(whoOrTarget, target)
        return ctrl.forceGlassPick(whoOrTarget, target)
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

    return facade
end

function M._reset()
    sharedCtrl = nil
end

return M
