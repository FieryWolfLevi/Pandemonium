-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_phases: battle phase events, intoxication/card-tier tracking, coin source attribution,
-- Femme-rule change tracking and battle result detection.
--
-- The pure helpers at the top are unit tested without a game. The installer at the bottom touches engine
-- globals lazily (never at require time) and fails soft: unknown engine paths only produce one warning and
-- events that cannot be observed simply never fire.
local M = {}

-- Engine details that have not been proven in a live session yet. Everything here is used through pcall
-- and a failure only disables the corresponding feature.
local PATHS = {
    -- untested: Blueprint class path of the battle state abilities and the GAS activation entry point.
    -- The game exposes the states as /Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_<Name>.
    stateClass = "/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_%s.GA_MainGameState_%s_C",
    activate = { "K2_ActivateAbility", "ActivateAbility" },
    gameStart = "/Script/Bacchus.BCS_MainGameSubsystem:Start",
    turnStart = "/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck",
    drink = "/Script/Bacchus.BCS_DrinkerStatusComponent:Drink",
    roundChange = "/Script/Bacchus.BCS_PlayerProgressSubsystem:SetCurrentRoundIndex",
    -- untested: candidate properties that may hold the active Femme rule list on BCS_MainGameSubsystem.
    -- The first one that exists and can be read wins; if none exists, ruleChanged never fires.
    ruleLists = {
        "CurrentFamSkillItemIDs",
        "FamSkillItemIDs",
        "CurrentFamSkillItems",
        "FamSkillItems",
        "CurrentFamRuleIDs",
        "FamRuleIDs",
        "CurrentRules",
        "Rules",
    },
}
M.PATHS = PATHS

-- Battle state machine names from the game's GA_MainGameState_* abilities.
M.PHASES = {
    "Start",
    "1stCheers",
    "PlayDrinkToBoard",
    "ShuffleDrinksOnBoard",
    "SuggestChangeRules",
    "SelectTrickCard",
    "ChoiseSkillItem",
    "CoinFlip",
    "SelectGlassPlayer",
    "SelectGlassBartender",
    "SelectedGlassBoth",
    "Cheer",
    "ReduceAlcohol",
    "DrawCard",
    "BustPlayer",
    "BustBartender",
    "BustBoth",
    "GameOver",
    "CustomDeck",
    "Ending",
}
M.BASE = {}
for _, name in ipairs(M.PHASES) do M.BASE[name] = true end

M.RESULTS = { win = true, overkill = true, draw = true, lose = true, overkillLose = true }
M.COIN_SOURCES = {
    ["battle bonus"] = true,
    win = true,
    overkill = true,
    discard = true,
    bunny = true,
    ["soul purchase"] = true,
    ["rule change"] = true,
    unknown = true,
}

---------------------------------------------------------------------------------------------------
-- pure helpers (unit tested)
---------------------------------------------------------------------------------------------------

-- "GA_MainGameState_CoinFlip_C" / the full BP package path / "CoinFlip" -> "CoinFlip".
-- Returns nil for strings that do not look like a phase at all.
function M.phaseName(value)
    if type(value) ~= "string" or value == "" then return nil end
    local seg = value:match("([^/]+)$") or value
    seg = seg:match("^([^%.]+)") or seg
    seg = seg:gsub("_C$", "")
    local suffix = seg:match("^GA_MainGameState_(.+)$")
    if suffix and suffix ~= "" then return suffix end
    if M.BASE[seg] then return seg end
    if not value:find("[/%.]") then return seg end
    return nil
end

-- Rank tier (0 = below the first requirement, 1..N = highest RankRequiredAlcohol entry reached).
function M.tierFor(alcohol, thresholds)
    if type(alcohol) ~= "number" or alcohol ~= alcohol then return 0 end
    if type(thresholds) ~= "table" then return 0 end
    local tier = 0
    for i = 1, #thresholds do
        local req = tonumber(thresholds[i])
        if req ~= nil and alcohol >= req then tier = tier + 1 end
    end
    return tier
end

-- prev/next: cardId -> tier. Returns a deterministic list of { cardId, oldTier, newTier } for cards
-- present in both snapshots whose tier changed.
function M.diffTiers(prev, next)
    local out = {}
    if type(prev) ~= "table" or type(next) ~= "table" then return out end
    for cardId, newTier in pairs(next) do
        local oldTier = prev[cardId]
        if oldTier ~= nil and oldTier ~= newTier then
            out[#out + 1] = { cardId = cardId, oldTier = oldTier, newTier = newTier }
        end
    end
    table.sort(out, function(a, b) return tostring(a.cardId) < tostring(b.cardId) end)
    return out
end

-- Context: playerAlcohol/playerMax, famAlcohol/famMax, margin (overkill margin), lastBust
-- ("player"|"fam"|"both"|nil). Returns win|overkill|draw|lose|overkillLose or nil.
function M.battleResult(o)
    o = o or {}
    local margin = tonumber(o.margin) or 10
    local pAlc, pMax = tonumber(o.playerAlcohol), tonumber(o.playerMax)
    local fAlc, fMax = tonumber(o.famAlcohol), tonumber(o.famMax)
    local pOver = pAlc ~= nil and pMax ~= nil and pAlc > pMax
    local fOver = fAlc ~= nil and fMax ~= nil and fAlc > fMax
    local pKill = pOver and (pAlc - pMax >= margin)
    local fKill = fOver and (fAlc - fMax >= margin)
    if o.lastBust == "both" or (pOver and fOver) then return "draw" end
    if o.lastBust == "player" then return pKill and "overkillLose" or "lose" end
    if o.lastBust == "fam" then return fKill and "overkill" or "win" end
    if pOver then return pKill and "overkillLose" or "lose" end
    if fOver then return fKill and "overkill" or "win" end
    return nil
end

-- Module-level coin-source hints. A hook that knows why coins are about to change (bunny, soul
-- purchase, ...) calls M.tagNextCoinSource(label); the next AddCoin within the window consumes it.
-- One pending tag is shared by every tracker instance, so the hint also works when no phase tracker
-- has been created yet (the fallback path in api/game.lua).
M.COIN_HINT_WINDOW = 3 -- seconds
local pendingHint = nil

-- label must be one of M.COIN_SOURCES. Returns true when the tag was accepted.
function M.tagNextCoinSource(label, seconds, now)
    if not M.COIN_SOURCES[label] then return false end
    local window = tonumber(seconds) or M.COIN_HINT_WINDOW
    if window < 0 then window = 0 end
    pendingHint = {
        label = label,
        at = tonumber(now) or os.clock(),
        window = window,
    }
    return true
end

-- Returns the pending label when it is still inside its window and clears it.
function M.takeCoinSourceHint(now)
    if not pendingHint then return nil end
    local t = tonumber(now) or os.clock()
    local label = pendingHint.label
    local live = (t - pendingHint.at) <= pendingHint.window
    pendingHint = nil
    if live then return label end
    return nil
end

function M.clearCoinSourceHint()
    pendingHint = nil
end

function M.pendingCoinSourceHint()
    return pendingHint and pendingHint.label or nil
end

-- Best-effort attribution of a coin delta. ctx = { phase, result, inBattle, hint, now }.
-- The result is always one of M.COIN_SOURCES.
function M.coinSource(delta, ctx)
    ctx = ctx or {}
    local tagged
    if ctx.useTaggedHint ~= false then tagged = M.takeCoinSourceHint(ctx.now) end
    local hint = ctx.hint or tagged
    if hint and M.COIN_SOURCES[hint] then return hint end
    local phase = ctx.phase
    if phase == "SuggestChangeRules" then return "rule change" end
    if phase == "Start" or phase == "Cheer" then return "battle bonus" end
    if phase == "SelectTrickCard" or phase == "ChoiseSkillItem" or phase == "DrawCard" then
        if (tonumber(delta) or 0) > 0 then return "discard" end
    end
    if ctx.inBattle == false and (tonumber(delta) or 0) < 0 then return "soul purchase" end
    if phase == "BustPlayer" or phase == "BustBartender" or phase == "BustBoth" or phase == "GameOver"
        or (phase ~= nil and phase:match("^Ending")) then
        local result = ctx.result
        local positive = (tonumber(delta) or 0) > 0
        if positive and (result == "overkill" or result == "overkillLose") then return "overkill" end
        if positive and result == "win" then return "win" end
        if positive then return "win" end
        return "unknown"
    end
    return "unknown"
end

-- Sorted copy of an id list (numbers and strings are both allowed).
function M.sortedIds(ids)
    local out = {}
    if type(ids) ~= "table" then return out end
    for i = 1, #ids do out[#out + 1] = ids[i] end
    table.sort(out, function(a, b) return tostring(a) < tostring(b) end)
    return out
end

function M.sameIds(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
    local key = {}
    for i = 1, #a do key[tostring(a[i])] = (key[tostring(a[i])] or 0) + 1 end
    for i = 1, #b do
        local k = tostring(b[i])
        if not key[k] or key[k] == 0 then return false end
        key[k] = key[k] - 1
    end
    return true
end

---------------------------------------------------------------------------------------------------
-- engine helpers (lazy, never at require time)
---------------------------------------------------------------------------------------------------

local function engine(name)
    local v = _G[name]
    return type(v) == "function" and v or nil
end

function M.isValid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    if ok then return v == true end
    -- plain Lua tables used in tests have no IsValid method; treat them as live objects
    return type(o) == "table"
end

local function unwrap(v)
    if v ~= nil and type(v) ~= "number" and type(v) ~= "string" then
        local ok, inner = pcall(function() return v:get() end)
        if ok and inner ~= nil then return inner end
    end
    return v
end

-- Array or plain Lua table -> list. Returns nil for nil/unreadable values.
local function toArray(arr)
    if arr == nil then return nil end
    if type(arr) == "number" or type(arr) == "string" then return nil end
    local ok, count = pcall(function() return arr:GetArrayNum() end)
    if ok and type(count) == "number" then
        local out = {}
        for i = 1, count do out[i] = arr[i] end
        return out
    end
    if type(arr) == "table" then return arr end
    return nil
end

local function idOf(v)
    v = unwrap(v)
    if type(v) == "number" or type(v) == "string" then return v end
    if v == nil then return nil end
    local ok, id = pcall(function()
        return v.FamSkillItemID or v.SkillItemID or v.RuleID or v.ID
    end)
    if ok then return id end
    return nil
end

-- Accepts TArray / TMap / TSet / plain list and returns a de-duplicated id list.
function M.collectIds(value)
    local out, seen = {}, {}
    local function add(v)
        local id = idOf(v)
        if id == nil then return end
        local key = tostring(id)
        if seen[key] then return end
        seen[key] = true
        out[#out + 1] = id
    end
    if value == nil then return nil end
    if type(value) == "number" or type(value) == "string" then add(value); return out end
    if type(value) ~= "table" then
        local ok = pcall(function()
            value:ForEach(function(k) add(k) end)
        end)
        return ok and out or nil
    end
    local n = value.GetArrayNum
    if type(n) == "function" then
        local list = toArray(value)
        if not list then return nil end
        for _, v in ipairs(list) do add(v) end
        return out
    end
    if type(value.ForEach) == "function" then
        local ok = pcall(function()
            value:ForEach(function(k) add(k) end)
        end)
        return ok and out or nil
    end
    for _, v in ipairs(value) do add(v) end
    return out
end

---------------------------------------------------------------------------------------------------
-- per-session tracker / installer
---------------------------------------------------------------------------------------------------

-- opts:
--   bus          event bus with emit(name, ...)                      (required)
--   registerHook RegisterHook-compatible function                      (optional)
--   getState     fun() -> state table                                  (optional)
--   find         fun(className) -> object                              (default FindFirstOf)
--   findAll      fun(className) -> object[]                            (default FindAllOf)
--   warn         fun(fmt, ...)                                         (optional)
--   now          fun() -> seconds                                      (default os.clock; tests)
--   margin       number fallback overkill margin (default 10)
function M.new(opts)
    opts = opts or {}
    local self = {
        bus = opts.bus,
        opts = opts,
        installed = false,
        hooked = {},       -- hook key -> true|false
        hookErr = {},      -- hook key -> first error
        phaseHookIds = {}, -- registered Blueprint GA_MainGameState_* hook IDs (re-hooked on gameStart)
        warned = {},       -- warning key -> true
        current = nil,
        lastEmitName = nil,
        lastEmitAt = nil,
        prevAlcohol = {},
        prevTiers = nil,
        prevRules = nil,
        coinHint = nil,
        coinHintAt = nil,
        coinHintWindow = M.COIN_HINT_WINDOW,
        lastStatus = nil,
        lastEmitAddr = nil,
        battle = { active = false, emitted = false, result = nil, lastBust = nil, bustStatus = nil },
    }

    local function defaultRegister(path, pre, post)
        local reg = engine("RegisterHook")
        if not reg then error("RegisterHook unavailable") end
        return reg(path, pre or function() end, post)
    end

    function self:warnOnce(key, fmt, ...)
        if self.warned[key] then return end
        self.warned[key] = true
        if type(opts.warn) == "function" then
            pcall(opts.warn, fmt, ...)
        end
    end

    function self:emit(name, ...)
        if not self.bus or type(self.bus.emit) ~= "function" then return end
        pcall(self.bus.emit, name, ...)
    end

    function self:phase() return self.current end

    function self:findFirst(className)
        if type(opts.find) == "function" then
            local ok, v = pcall(opts.find, className)
            return ok and v or nil
        end
        local find = engine("FindFirstOf")
        if not find then return nil end
        local ok, v = pcall(find, className)
        return ok and v or nil
    end

    function self:findAll(className)
        if type(opts.findAll) == "function" then
            local ok, v = pcall(opts.findAll, className)
            return ok and v or {}
        end
        local find = engine("FindAllOf")
        if not find then return {} end
        local ok, v = pcall(find, className)
        return ok and v or {}
    end

    local function isCDO(o)
        if not M.isValid(o) then return false end
        local ok, fn = pcall(function() return o:GetFullName() end)
        return ok and type(fn) == "string" and fn:find("Default__", 1, true) ~= nil
    end

    function self:findLive(className, pred)
        local list = self:findAll(className)
        if type(list) == "table" and #list > 0 then
            local fallback
            for _, o in ipairs(list) do
                if M.isValid(o) and not isCDO(o) then
                    if not pred or pred(o) then return o end
                    if not fallback then fallback = o end
                end
            end
            if fallback then return fallback end
        end
        local o = self:findFirst(className)
        if M.isValid(o) and not isCDO(o) then return o end
        return nil
    end

    function self:progress()
        return self:findLive("BCS_PlayerProgressSubsystem")
    end

    function self:mainGame()
        return self:findLive("BCS_MainGameSubsystem", function(o)
            local ok, active = pcall(function()
                return M.isValid(o.MainGameRule) or M.isValid(o.Player) or M.isValid(o.Bartender)
            end)
            return ok and active
        end)
    end

    function self:readDrinker(className)
        local mg = self:mainGame()
        local o
        if mg then
            local okProp, d = pcall(function()
                if className == "BCS_Drinker_Player" then return mg.Player end
                if className == "BCS_Drinker_Bartender" then return mg.Bartender end
                return nil
            end)
            if okProp and M.isValid(d) and not isCDO(d) then o = d end
        end
        if not o then
            o = self:findLive(className, function(cand)
                local ok, s = pcall(function() return M.isValid(cand.DrinkerStatus) end)
                return ok and s
            end)
        end
        if not M.isValid(o) then return nil end
        local ok, status = pcall(function()
            local comp = o.DrinkerStatus
            if comp == nil or not M.isValid(comp) then return nil end
            return { alcohol = comp.AlcoholCurrent, max = comp.AlcoholMax }
        end)
        if ok then return status end
        return nil
    end

    function self:snapshot()
        return {
            player = self:readDrinker("BCS_Drinker_Player"),
            fam = self:readDrinker("BCS_Drinker_Bartender"),
        }
    end

    function self:stateTable(name)
        local st
        if type(opts.getState) == "function" then
            local ok, v = pcall(opts.getState)
            if ok and type(v) == "table" then st = v end
        end
        st = st or {}
        st.phase = name
        return st
    end

    function self:beginBattle()
        self.battle = {
            active = true,
            emitted = false,
            result = nil,
            lastBust = nil,
            bustStatus = nil,
        }
        self.prevAlcohol = {}
        self.prevTiers = nil
        self.coinHint = nil
        self.coinHintAt = nil
    end

    function self:now()
        return (type(opts.now) == "function" and opts.now()) or os.clock()
    end

    function self:margin()
        local fallback = tonumber(opts.margin) or 10
        for _, asset in ipairs(self:findAll("BCS_MainGameRuleDataAsset") or {}) do
            if M.isValid(asset) then
                local ok, v = pcall(function() return asset.OverkillAlcoholMargin end)
                if ok and tonumber(v) ~= nil then return tonumber(v) end
            end
        end
        return fallback
    end

    function self:finishBattle()
        if not self.battle.active or self.battle.emitted then return end
        local s = self.battle.bustStatus or self.lastStatus or self:snapshot()
        local p, f = s.player or {}, s.fam or {}
        local result = M.battleResult({
            playerAlcohol = p.alcohol, playerMax = p.max,
            famAlcohol = f.alcohol, famMax = f.max,
            margin = self:margin(),
            lastBust = self.battle.lastBust,
        })
        if not result then return end
        self.battle.emitted = true
        self.battle.result = result
        self.battle.active = false
        self:emit("battleEnd", result)
    end

    function self:poll()
        local player = self:readDrinker("BCS_Drinker_Player")
        local fam = self:readDrinker("BCS_Drinker_Bartender")
        self.lastStatus = { player = player, fam = fam }

        local function diff(who, cur)
            if not cur then return end
            local old = self.prevAlcohol[who]
            if old == nil then
                self.prevAlcohol[who] = cur
                return
            end
            if old.alcohol ~= cur.alcohol then
                self.prevAlcohol[who] = cur
                self:emit("alcoholChanged", who, old.alcohol, cur.alcohol, cur.max)
            elseif old.max ~= cur.max then
                self.prevAlcohol[who] = cur
            end
        end
        diff("player", player)
        diff("fam", fam)

        -- Rank tiers are computed from the player's alcohol versus each card's RankRequiredAlcohol.
        local pp = self:progress()
        if M.isValid(pp) and player then
            local ok, cards = pcall(function()
                local hand = toArray(pp.CurrentSkillItems) or {}
                local out = {}
                for _, card in ipairs(hand) do
                    if M.isValid(card) then
                        local id = card.SkillItemID
                        local thresholds = toArray(card.RankRequiredAlcohol) or {}
                        if id ~= nil then out[id] = M.tierFor(player.alcohol, thresholds) end
                    end
                end
                return out
            end)
            if ok then
                if self.prevTiers == nil then
                    self.prevTiers = cards
                else
                    for _, change in ipairs(M.diffTiers(self.prevTiers, cards)) do
                        self:emit("cardTierChanged", change.cardId, change.oldTier, change.newTier)
                    end
                    self.prevTiers = cards
                end
            end
        end
    end

    function self:readRules()
        local mg = self:mainGame()
        if not M.isValid(mg) then return nil end
        for _, prop in ipairs(PATHS.ruleLists) do
            local ok, ids = pcall(function()
                local value = mg[prop]
                if value == nil then return nil end
                return M.collectIds(value)
            end)
            if ok and ids then return M.sortedIds(ids) end
        end
        return nil
    end

    function self:pollRules()
        local ids = self:readRules()
        if not ids then return end
        if self.prevRules == nil then
            self.prevRules = ids
            return
        end
        if not M.sameIds(self.prevRules, ids) then
            self.prevRules = ids
            self:emit("ruleChanged", ids)
        end
    end

    function self:coinSource(delta)
        local now = self:now()
        local hint = self.coinHint
        if hint and self.coinHintAt and (now - self.coinHintAt) > self.coinHintWindow then hint = nil end
        local source = M.coinSource(delta, {
            phase = self.current,
            result = self.battle.result,
            inBattle = self.battle.active,
            hint = hint,
            now = now,
        })
        self.coinHint = nil
        self.coinHintAt = nil
        return source
    end

    -- Tags the next coin change, e.g. from a soul/rabbit hook: "soul purchase", "bunny".
    -- The hint expires after `seconds` (default 3) so a stale tag cannot mislabel a later gain.
    function self:setCoinHint(label, seconds)
        if M.COIN_SOURCES[label] then
            self.coinHint = label
            self.coinHintAt = self:now()
            local window = tonumber(seconds)
            if window and window >= 0 then self.coinHintWindow = window end
        end
        return self.coinHint ~= nil
    end

    function self:markPhase(name)
        name = M.phaseName(name) or name
        if type(name) ~= "string" or name == "" then return end
        self.current = name
        if name == "Start" then
            self:beginBattle()
        elseif not self.battle.active and name ~= "GameOver" and not name:match("^Ending") then
            self:beginBattle()
        end
    end

    function self:onPhase(name, obj)
        name = M.phaseName(name) or name
        if type(name) ~= "string" or name == "" then return end

        local addr
        if obj ~= nil then
            local ok, v = pcall(function() return obj:GetAddress() end)
            if ok then addr = v end
        end
        local now = self:now()
        local recent = self.lastEmitName == name and self.lastEmitAt and (now - self.lastEmitAt) < 0.25
        if recent and (addr == nil or addr == self.lastEmitAddr) then
            return -- both K2_ActivateAbility and ActivateAbility fired for the same activation
        end
        self.lastEmitName, self.lastEmitAt, self.lastEmitAddr = name, now, addr

        self:markPhase(name)
        self:emit("phase", name, self:stateTable(name))
        self:poll()

        if name == "BustPlayer" then
            self.battle.lastBust = "player"; self.battle.bustStatus = self.lastStatus
        elseif name == "BustBartender" then
            self.battle.lastBust = "fam"; self.battle.bustStatus = self.lastStatus
        elseif name == "BustBoth" then
            self.battle.lastBust = "both"; self.battle.bustStatus = self.lastStatus
        end

        self:pollRules()
        if name == "GameOver" or name:match("^Ending") then
            self:finishBattle()
        end
    end

    local function recordPhaseHookId(id)
        if id == nil or id == 0 then return end
        for _, existing in ipairs(self.phaseHookIds) do
            if existing == id then return end
        end
        self.phaseHookIds[#self.phaseHookIds + 1] = id
    end

    local function hook(key, path, pre, post, retry, trackPhaseId)
        if self.hooked[key] == true then return true end
        if self.hooked[key] == false and not retry then return false end
        local register = opts.registerHook or defaultRegister
        local ok, r1, r2 = pcall(register, path, pre or function() end, post)
        self.hooked[key] = ok and true or false
        if ok and trackPhaseId then
            recordPhaseHookId(r1)
            recordPhaseHookId(r2)
        elseif not ok then
            self.hookErr[key] = tostring(r1)
        end
        return ok
    end

    function self:tryPhaseHook(name, fnName)
        local key = name .. ":" .. fnName
        local path = string.format(PATHS.stateClass, name, name) .. ":" .. fnName
        -- Pre marks the phase so coin changes during the ability's logic are attributed to it; post emits
        -- the event and polls once the activation has applied its state/status changes.
        return hook(key, path,
            function() self:markPhase(name) end,
            function(obj) self:onPhase(name, obj) end,
            true,
            true)
    end

    function self:rehookPhases()
        local unreg = opts.unregisterHook or engine("UnregisterHook")
        if type(unreg) ~= "function" then
            self:refresh()
            return
        end
        for _, id in ipairs(self.phaseHookIds) do
            if id ~= nil and id ~= 0 then pcall(unreg, id) end
        end
        self.phaseHookIds = {}
        for _, name in ipairs(M.PHASES) do
            for _, fnName in ipairs(PATHS.activate) do
                self.hooked[name .. ":" .. fnName] = nil
            end
        end
        self:refresh()
    end

    function self:installPollHooks()
        hook("ev:" .. PATHS.gameStart, PATHS.gameStart, function()
            self:rehookPhases()
        end, function()
            self:refresh()
            self:poll()
            self:pollRules()
        end, true)
        hook("ev:" .. PATHS.turnStart, PATHS.turnStart, nil, function()
            self:refresh()
            self:poll()
        end, true)
        hook("ev:" .. PATHS.drink, PATHS.drink, nil, function() self:poll() end, true)
        hook("ev:" .. PATHS.roundChange, PATHS.roundChange, nil, function()
            self:poll()
            self:pollRules()
        end, true)
    end

    function self:refresh()
        local any = false
        for _, name in ipairs(M.PHASES) do
            for _, fnName in ipairs(PATHS.activate) do
                if self:tryPhaseHook(name, fnName) then any = true end
            end
        end
        self:installPollHooks()
        if not any then
            self:warnOnce("phase-hooks", "phase events unavailable: no GA_MainGameState_* activation could be hooked (see the docs for a probe)")
        end
    end

    function self:install()
        if self.installed then return self end
        self.installed = true
        self:refresh()
        return self
    end

    return self
end

return M
