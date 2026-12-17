local ownership = require("core.ownership")
-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_rules_ext: Femme's rules (the "fam rules" / DA_FamSkillItem_* data assets) and the Femme glass-pick AI.
-- The asset/class/function names below are inferred from the game's data inventory; everything that touches the
-- engine is pcall-protected and fails soft (`nil, err` or `false, err`), never throwing into the game.
local log = require("core.log")
local events = require("api.game_events")

local M = {}

-- untested: none of these paths/properties has been confirmed in a live session yet. They are probed in order and
-- every failure is ignored. See the report for ready-to-paste probe snippets.
local PATHS = {
    -- data-asset classes that may hold the 18 built-in rules
    ruleClasses = {
        "BCS_FamSkillItemDataAsset",
        "BCS_FamSkillDataAsset",
        "BCS_FamRuleDataAsset",
        "BCS_FamSkillItem",
        "BCS_SkillItemDataAsset", -- fallback: filter by name (DA_FamSkillItem_*)
    },
    ruleClassPaths = {
        "/Script/Bacchus.BCS_FamSkillItemDataAsset",
        "/Script/Bacchus.BCS_FamSkillDataAsset",
        "/Script/Bacchus.BCS_FamRuleDataAsset",
        "/Script/Bacchus.BCS_SkillItemDataAsset",
    },
    -- per-story-level rule pools
    levelClasses = {
        "BCS_GameLevelDataAsset",
        "BCS_GameLevel",
        "BCS_LevelDataAsset",
        "BCS_GameLevelAsset",
    },
    levelDirs = {
        "/Game/Bacchus/Gameplay/MainGame/GameLevel/",
        "/Game/Bacchus/Gameplay/MainGame/Level/",
        "/Game/Bacchus/Gameplay/MainGame/",
        "/Game/Bacchus/Gameplay/GameLevel/",
        "/Game/Bacchus/Gameplay/Level/",
        "/Game/Bacchus/Data/GameLevel/",
        "/Game/Bacchus/Data/MainGame/GameLevel/",
    },
    ruleDirs = {
        "/Game/Bacchus/Gameplay/MainGame/SkillItem/FamSkill/",
        "/Game/Bacchus/Gameplay/MainGame/FamSkill/",
        "/Game/Bacchus/Gameplay/MainGame/FamSkillItem/",
        "/Game/Bacchus/Gameplay/MainGame/FamRule/",
        "/Game/Bacchus/Gameplay/MainGame/Rule/",
        "/Game/Bacchus/Gameplay/MainGame/Duel/",
        "/Game/Bacchus/Gameplay/FamSkill/",
        "/Game/Bacchus/Gameplay/FamRule/",
        "/Game/Bacchus/Data/FamSkill/",
        "/Game/Bacchus/Data/MainGame/FamSkill/",
    },
    -- properties that may carry the rule id / name / description / category
    idProps = { "FamSkillItemID", "FamSkillID", "FamRuleID", "RuleID", "RuleId", "ID", "Id", "SkillItemID" },
    idFns = { "GetFamSkillItemID", "GetFamSkillID", "GetFamRuleID", "GetRuleID", "GetID" },
    nameProps = { "RuleName", "FamRuleName", "Name", "ItemName", "DisplayName", "Title" },
    descProps = { "RuleDescription", "FamRuleDescription", "Description", "Desc", "Explain", "RuleDetail" },
    categoryProps = { "Category", "RuleCategory", "RuleType", "Kind", "Type", "CategoryName" },
    textKeyProps = { "TextKey", "RuleTextKey", "FamRuleTextKey", "NameTextKey", "TextID", "RuleTextID",
        "FamRuleTextID", "LocalizeTextID", "RuleTextId", "TextId", "RuleText" },
    -- pool properties on a DA_GameLevel_* asset (array, map or set of FamSkillItem refs)
    poolProps = { "FamSkillItems", "FamSkillItemList", "FamSkillItemArray", "FamSkillItemRefs",
        "FamRuleItems", "FamRuleList", "FamRules", "RuleItems", "RuleList", "Rules", "AvailableFamRules",
        "SelectableFamRules", "FamRulePool", "RulePool", "FamSkillItemIDs", "FamRuleIDs" },
    -- live properties that may expose which rules are currently in effect
    activeProps = { "CurrentFamRules", "ActiveFamRules", "SelectedFamRules", "FamRuleList", "FamRules",
        "CurrentRules", "CurrentFamRule", "ActiveFamRule", "FamRule", "CurrentRule" },
    gaugeProps = { "FamRuleGauge", "FamRuleGaugeCurrent", "FamRuleGaugeValue", "RuleGauge", "RuleGaugeValue" },
    turnProp = "CurrentTurn",
    -- suspected rule-change entry points; hooking one that does not exist is harmless
    ruleHooks = {
        "/Script/Bacchus.BCS_MainGameSubsystem:SuggestChangeRules",
        "/Script/Bacchus.BCS_MainGameSubsystem:ChangeFamRule",
        "/Script/Bacchus.BCS_MainGameSubsystem:ApplyFamRule",
        "/Script/Bacchus.BCS_MainGameSubsystem:SetFamRule",
        "/Script/Bacchus.BCS_MainGameSubsystem:SelectFamRule",
        "/Script/Bacchus.BCS_MainGameSubsystem:SetupFamRule",
    },
    -- Femme glass-pick entry points
    pickHooks = {
        "/Script/Bacchus.BCS_MainGameSubsystem:GA_MainGameState_SelectGlassBartender",
        "/Script/Bacchus.BCS_MainGameSubsystem:SelectGlassBartender",
        "/Script/Bacchus.BCS_MainGameSubsystem:SelectGlass",
        "/Script/Bacchus.BCS_MainGameSubsystem:SetSelectGlassBartender",
    },
    pickClasses = { "GA_MainGameState_SelectGlassBartender", "GA_MainGameState_SelectGlassPlayer" },
    pickProps = { "Glasses", "CurrentGlasses", "DrinkGlasses", "GlassList", "BoardGlasses", "SelectableGlasses" },
    selectFns = { "SelectGlassBartender", "SetSelectGlassBartender", "SelectGlass", "ChooseGlass",
        "SetSelectedGlass", "SelectGlassForBartender" },
    selectPropProps = { "SelectedGlassBartender", "SelectedGlass", "CurrentGlass", "SelectGlassIndex" },
    glassProps = { "DrinkID", "Alcohol", "bSelected", "IsSelected" },
    glassClass = "BP_Glass_C",
    getRerollCost = "/Script/Bacchus.BCS_MainGameSubsystem:GetRerollCost",
}

M.PATHS = PATHS -- introspection only; not part of the stable API contract

-- id -> English name. 18 rules; DA_FamSkillItem_0010 has no text and is unused.
local BUILTIN_NAMES = {
    [1] = "Double", [2] = "Triple", [3] = "Water Chaser", [4] = "Hellspirytus",
    [5] = "Inferno Seven", [6] = "Astaquila", [7] = "Chaos Trick", [8] = "Sudden Death",
    [9] = "Brain Fog", [11] = "Armageddon", [12] = "Limit", [13] = "Demon's Decree",
    [14] = "Last Call", [15] = "Hangover", [16] = "Blind Shuffle", [17] = "Femme's Blessing",
    [18] = "Prohibition", [19] = "Trick Tax",
}
M.BUILTIN_NAMES = BUILTIN_NAMES

local MIN_LEVEL, MAX_LEVEL = 1, 5
local MIN_CUSTOM_ID, MAX_CUSTOM_ID = 1000, 99999
local RF_PUBLIC_STANDALONE = 3
local CADENCE_FIELDS = { glasses = "everyGlasses", turns = "everyTurns", rounds = "everyRounds" }

-- Rule-definition option -> Mod.game.rules name. Only applied while the rule is active and the
-- current run is in challenge mode.
local CHALLENGE_KEYS = {
    coinGain = "coinGainMultiplier",
    famCoinGain = "famCoinGainMultiplier",
    coinCost = "coinCostMultiplier",
}
M.CHALLENGE_KEYS = CHALLENGE_KEYS

local S = {
    custom = {},       -- id -> { def, modId, modDir, obj, pooled, enabled, game, errors, textProps }
    pickers = {},      -- { fn, modId, enabled }
    hooked = {},       -- hook path -> true|false
    notifiers = {},    -- class -> true|false
    warned = {},       -- key -> true
    levelMap = nil,    -- level number -> asset
    levelTried = {},   -- level -> true after a load attempt
    ruleLoadTried = {},-- rule id -> true after a load attempt
    loadedRules = {},  -- rule id -> live asset loaded by findRuleObj
    activeKnown = false,
    activeIds = {},
    activeKey = "",
    refreshing = false,
    lastPick = nil,
    pickHandled = {},  -- hook path -> true when the pre callback already picked
    appliedChallenge = {}, -- modId -> { ruleName -> true }
    rerollHookedMods = {}, -- modId -> true
    fnCache = {},         -- class path -> set of UFunction names
    ruleHookProbe = nil,  -- summary of candidate discovery for the last install
}

local bus = events.new({
    onError = function(owner, name, err)
        log.error("[%s] error in famRules event '%s': %s", tostring(owner), name, tostring(err))
    end,
})

local function warnOnce(key, fmt, ...)
    if S.warned[key] then return end
    S.warned[key] = true
    log.warn("[famRules] " .. fmt, ...)
end

local function runSafe(label, fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok then warnOnce("safe:" .. label, "%s failed: %s", label, tostring(err)) end
    return ok
end

local function callSafe(label, fn, ...)
    local ok, res = pcall(fn, ...)
    if not ok then
        warnOnce("safe:" .. label, "%s failed: %s", label, tostring(res))
        return false
    end
    return res
end

local function isInt(v) return type(v) == "number" and v == math.floor(v) end
local function str(v, max) return type(v) == "string" and #v > 0 and #v <= (max or 512) end
local function contains(list, value)
    for _, v in ipairs(list or {}) do if v == value then return true end end
    return false
end
local function copyList(list)
    local out = {}
    for i, v in ipairs(list or {}) do out[i] = v end
    return out
end
local function keyOf(ids)
    local s = {}
    for i, id in ipairs(ids or {}) do s[i] = tostring(id) end
    table.sort(s)
    return table.concat(s, ",")
end
local function diffIds(from, to)
    local added, removed = {}, {}
    for _, id in ipairs(to or {}) do if not contains(from, id) then added[#added + 1] = id end end
    for _, id in ipairs(from or {}) do if not contains(to, id) then removed[#removed + 1] = id end end
    return added, removed
end
local function dedupe(ids)
    local out, seen = {}, {}
    for _, id in ipairs(ids or {}) do
        if not seen[id] then seen[id] = true; out[#out + 1] = id end
    end
    return out
end

---------------------------------------------------------------------------------------------------
-- pure definition helpers (unit tested)
---------------------------------------------------------------------------------------------------

-- `true` means "everything"; otherwise a de-duplicated list of positive integer ids.
local function normalizeIdSelection(value, field)
    if value == nil or value == false then return nil end
    if value == true then return true end
    if type(value) ~= "table" then return nil, field .. " must be true or a list of ids" end
    local out = {}
    for _, id in ipairs(value) do
        if not (isInt(id) and id > 0 and id <= MAX_CUSTOM_ID) then
            return nil, field .. " entries must be positive integer ids"
        end
        out[#out + 1] = id
    end
    out = dedupe(out)
    if #out == 0 then return true end
    return out
end

local function normalizeChallengeMultipliers(def)
    local scalar = def.challengeMultiplier
    if scalar == nil then scalar = def.challengeBonusMul end
    if def.challengeMultiplier ~= nil and def.challengeBonusMul ~= nil then
        return nil, "specify either challengeMultiplier or challengeBonusMul, not both"
    end
    local list = def.challengeMultipliers
    if list ~= nil and type(list) ~= "table" then
        return nil, "challengeMultipliers must be an object keyed by coinGain, famCoinGain, or coinCost"
    end
    local out
    if scalar ~= nil then
        if type(scalar) ~= "number" or scalar ~= scalar or scalar <= 0 or scalar > 100 then
            return nil, "challengeMultiplier must be a number in (0, 100]"
        end
        out = { coinGain = scalar, famCoinGain = scalar }
    end
    for key, value in pairs(list or {}) do
        if CHALLENGE_KEYS[key] == nil then
            return nil, "challengeMultipliers: unknown key '" .. tostring(key) ..
                "' (allowed: coinGain, famCoinGain, coinCost)"
        end
        if type(value) ~= "number" or value ~= value or value < 0 or value > 100 then
            return nil, "challengeMultipliers." .. key .. " must be a number in [0, 100]"
        end
        out = out or {}
        out[key] = value
    end
    return out
end

-- Returns a clean custom-rule definition, or nil, err.
function M.normalizeAdd(def)
    if type(def) ~= "table" then return nil, "rule definition must be an object" end
    if not isInt(def.id) then return nil, "id must be an integer" end
    if def.id < MIN_CUSTOM_ID or def.id > MAX_CUSTOM_ID then
        return nil, string.format("id %s out of range %d..%d (ids below %d belong to the game)",
            tostring(def.id), MIN_CUSTOM_ID, MAX_CUSTOM_ID, MIN_CUSTOM_ID)
    end
    if not str(def.name, 64) then return nil, "name must be a non-empty string (max 64)" end
    if def.description ~= nil and type(def.description) ~= "string" then return nil, "description must be a string" end
    if def.category ~= nil and not str(def.category, 64) then return nil, "category must be a non-empty string (max 64)" end
    if def.template ~= nil and not (isInt(def.template) and def.template > 0) then
        return nil, "template must be an existing rule id"
    end
    local levels = def.levels
    if levels == nil then levels = { 3, 4, 5 } end
    if type(levels) ~= "table" or #levels < 1 then return nil, "levels must be a non-empty list of 1..5" end
    local clean = {}
    for _, lv in ipairs(levels) do
        if not (isInt(lv) and lv >= MIN_LEVEL and lv <= MAX_LEVEL) then
            return nil, "levels entries must be integers 1..5"
        end
        clean[#clean + 1] = lv
    end
    clean = dedupe(clean)
    table.sort(clean)
    for _, k in ipairs({ "onApply", "onTurn", "onRemove", "onTrigger" }) do
        if def[k] ~= nil and type(def[k]) ~= "function" then return nil, k .. " must be a function" end
    end
    local hasCadence = false
    for _, field in pairs(CADENCE_FIELDS) do
        local interval = def[field]
        if interval ~= nil then
            if type(interval) ~= "number" or not math.tointeger(interval) or interval < 1 then
                return nil, field .. " must be a positive integer"
            end
            hasCadence = true
        end
    end
    if hasCadence ~= (def.onTrigger ~= nil) then
        return nil, "onTrigger requires at least one cadence interval and each interval requires onTrigger"
    end
    local rerolls = def.rerolls
    if rerolls ~= nil and not (isInt(rerolls) and rerolls >= 0 and rerolls <= 99) then
        return nil, "rerolls must be an integer 0..99"
    end
    local hidden, hErr = normalizeIdSelection(def.hiddenAbvs ~= nil and def.hiddenAbvs or def.hiddenAbv, "hiddenAbvs")
    if hErr then return nil, hErr end
    local excluded, cErr = normalizeIdSelection(def.excludeFromChaosTrick, "excludeFromChaosTrick")
    if cErr then return nil, cErr end
    local challenge, chErr = normalizeChallengeMultipliers(def)
    if chErr then return nil, chErr end
    return {
        id = def.id,
        name = def.name,
        description = def.description or "",
        category = def.category,
        template = def.template or 1,
        levels = clean,
        onApply = def.onApply,
        onTurn = def.onTurn,
        onRemove = def.onRemove,
        onTrigger = def.onTrigger,
        everyGlasses = def.everyGlasses,
        everyTurns = def.everyTurns,
        everyRounds = def.everyRounds,
        rerolls = rerolls,
        hiddenAbvs = hidden,
        excludeFromChaosTrick = excluded,
        challengeMultipliers = challenge,
    }
end

-- `spec` is either a full id list or { add = {...}, remove = {...} }. Returns a normalised spec, or nil, err.
function M.normalizePoolSpec(spec)
    if type(spec) ~= "table" then return nil, "pool spec must be a list of ids or {add=..., remove=...}" end
    local hasPatch = spec.add ~= nil or spec.remove ~= nil
    if hasPatch then
        local out = { add = {}, remove = {} }
        for _, key in ipairs({ "add", "remove" }) do
            local list = spec[key]
            if list ~= nil then
                if type(list) ~= "table" then return nil, key .. " must be a list of ids" end
                for _, id in ipairs(list) do
                    if not (isInt(id) and id > 0 and id <= MAX_CUSTOM_ID) then
                        return nil, key .. " entries must be positive integer rule ids"
                    end
                    out[key][#out[key] + 1] = id
                end
                out[key] = dedupe(out[key])
            end
        end
        return out
    end
    local out = {}
    for _, id in ipairs(spec) do
        if not (isInt(id) and id > 0 and id <= MAX_CUSTOM_ID) then
            return nil, "pool entries must be positive integer rule ids"
        end
        out[#out + 1] = id
    end
    return { set = dedupe(out) }
end

-- Applies a normalised pool spec to a list of ids. Returns the new list.
function M.mergeIds(current, spec)
    local out = copyList(current)
    if spec.set then return copyList(spec.set) end
    for _, id in ipairs(spec.remove or {}) do
        for i = #out, 1, -1 do if out[i] == id then table.remove(out, i) end end
    end
    for _, id in ipairs(spec.add or {}) do
        if not contains(out, id) then out[#out + 1] = id end
    end
    return out
end

---------------------------------------------------------------------------------------------------
-- engine helpers (all fail soft)
---------------------------------------------------------------------------------------------------

local function valid(o)
    if o == nil or (type(o) ~= "userdata" and type(o) ~= "table") then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function fullName(o)
    if not valid(o) then return nil end
    local ok, n = pcall(function() return o:GetFullName() end)
    return ok and n or nil
end

local function shortName(o)
    local n = fullName(o) or ""
    return n:match("([^%.%s]+)$") or n
end

local function findAll(cls)
    local f = rawget(_G, "FindAllOf")
    if type(f) ~= "function" then return {} end
    local ok, list = pcall(f, cls)
    if ok and type(list) == "table" then return list end
    return {}
end

local function findFirst(cls)
    local f = rawget(_G, "FindFirstOf")
    if type(f) ~= "function" then return nil end
    local ok, o = pcall(f, cls)
    if ok and valid(o) then return o end
    return nil
end

local function prop(obj, name)
    if obj == nil then return nil end
    local ok, v = pcall(function() return obj[name] end)
    return ok and v or nil
end

local function mainGame()
    for _, obj in ipairs(findAll("BCS_MainGameSubsystem")) do
        if valid(obj) then
            local fn = fullName(obj) or ""
            if not fn:find("Default__", 1, true) then
                local ok, active = pcall(function()
                    return valid(obj.MainGameRule) or valid(obj.Player) or valid(obj.Bartender)
                end)
                if ok and active then return obj end
            end
        end
    end
    return findFirst("BCS_MainGameSubsystem")
end
local function progress() return findFirst("BCS_PlayerProgressSubsystem") end
local function famDrinker() return findFirst("BCS_Drinker_Bartender") end

local function toText(v)
    if v == nil then return nil end
    if type(v) == "string" then return v end
    local ok, s = pcall(function() return v:ToString() end)
    if ok and type(s) == "string" then return s end
    return nil
end

local function firstText(obj, names)
    for _, name in ipairs(names) do
        local v = prop(obj, name)
        local s = toText(v)
        if s ~= nil and s ~= "" then return s, name end
    end
    return nil
end

local function firstString(obj, names)
    for _, name in ipairs(names) do
        local v = prop(obj, name)
        if type(v) == "string" and v ~= "" then return v, name end
        local s = toText(v) -- FName wrappers
        if s ~= nil and s ~= "" then return s, name end
    end
    return nil
end

local function readId(obj)
    for _, name in ipairs(PATHS.idProps) do
        local v = prop(obj, name)
        if isInt(v) then return v, name end
    end
    for _, name in ipairs(PATHS.idFns) do
        local fn = prop(obj, name)
        if type(fn) == "function" then
            local ok, v = pcall(fn, obj)
            if ok and isInt(v) then return v, name end
        end
    end
    return nil
end

local function parseRuleId(s)
    if type(s) ~= "string" then return nil end
    local n = s:match("DA_FamSkillItem_0*(%d+)")
        or s:match("PNDM_FamRule_?(%d+)")
        or s:match("FamSkillItem_?(%d+)")
        or s:match("FamRule_?(%d+)")
    if n then return tonumber(n) end
    local plain = s:match("^(%d+)$")
    return plain and tonumber(plain) or nil
end

local function deref(v)
    if v == nil then return nil end
    local ok, getter = pcall(function() return v.get end)
    if ok and type(getter) == "function" then
        local ok2, inner = pcall(function() return v:get() end)
        if ok2 and inner ~= nil and inner ~= v then return inner end
    end
    return v
end

local function valueId(v)
    v = deref(v)
    if isInt(v) and v > 0 then return v end
    if type(v) == "string" then return parseRuleId(v) end
    if valid(v) then
        local id = readId(v)
        if id then return id end
        return parseRuleId(shortName(v))
    end
    local s = toText(v)
    if s then return parseRuleId(s) end
    return nil
end

local function containerKind(c)
    if c == nil or (type(c) ~= "userdata" and type(c) ~= "table") then return nil end
    local okF, fn = pcall(function() return c.Find end)
    if okF and type(fn) == "function" then return "map" end
    local okC, cfn = pcall(function() return c.Contains end)
    if okC and type(cfn) == "function" then return "set" end
    local okN, n = pcall(function() return c:GetArrayNum() end)
    if okN and type(n) == "number" then return "array" end
    return nil
end

local function structItemId(raw)
    if raw == nil or (type(raw) ~= "userdata" and type(raw) ~= "table") then return nil end
    local okS, si = pcall(function() return raw.SkillItem end)
    if not okS or si == nil then return nil end
    local okGet, obj = pcall(function() return si:Get() end)
    if okGet and valid(obj) then
        local id = readId(obj) or parseRuleId(shortName(obj))
        if id then return id, obj end
    end
    local okStr, s = pcall(function() return tostring(si) end)
    if okStr and type(s) == "string" then
        local id = parseRuleId(s)
        if id then return id, s end
    end
    return nil
end

local function structFields(raw)
    local fields = {}
    pcall(function()
        local si = raw.SkillItem
        if si ~= nil then fields.SkillItem = tostring(si) end
    end)
    pcall(function() local v = raw.Weight; if v ~= nil then fields.Weight = v end end)
    pcall(function() local v = raw.WeightScaling; if v ~= nil then fields.WeightScaling = v end end)
    pcall(function() local v = raw.ChangeCost; if v ~= nil then fields.ChangeCost = v end end)
    return fields
end

local function collectContainer(c, kind)
    local out, seen, keys, details = {}, {}, {}, {}
    local function add(raw, key)
        local v = deref(raw)
        local sid = structItemId(v)
        if sid then
            out[#out + 1] = sid
            details[#details + 1] = { struct = true, fields = structFields(raw) }
            if key ~= nil then keys[sid] = key end
            return
        end
        local isObj = valid(v)
        if not isObj and not isInt(v) and type(v) ~= "string" then return end
        if isObj then
            local addr
            local ok, a = pcall(function() return v:GetAddress() end)
            if ok then addr = a end
            if addr and seen[addr] then return end
            if addr then seen[addr] = true end
        end
        local id = valueId(v)
        out[#out + 1] = v
        details[#details + 1] = {}
        if key ~= nil and id ~= nil then keys[id] = key end
    end
    local ok = pcall(function()
        if kind == "map" then
            c:ForEach(function(k, v) add(v, k) end)
        elseif kind == "set" then
            c:ForEach(function(v) add(v) end)
        elseif kind == "array" then
            c:ForEach(function(_, v) add(v) end)
        end
    end)
    if not ok and kind == "array" then
        local n = 0
        pcall(function() n = c:GetArrayNum() end)
        for i = 1, n do add(c[i]) end
    end
    return out, keys, details
end

local function readContainerIds(c, kind)
    local items, keys, details = collectContainer(c, kind)
    local ids, entryKind, seen, entries = {}, nil, {}, {}
    for index, item in ipairs(items) do
        local id = valueId(item)
        if id then
            if not seen[id] then seen[id] = true; ids[#ids + 1] = id end
            local detail = details[index]
            if detail and detail.struct then
                entries[id] = detail.fields
                if entryKind == nil then entryKind = "struct" end
            elseif entryKind == nil then
                local v = deref(item)
                if type(v) == "string" then entryKind = "name"
                elseif isInt(v) then entryKind = "number"
                else entryKind = "object" end
            end
        end
    end
    return ids, { kind = kind, keys = keys, entryKind = entryKind, container = c, entries = entries }
end

local function getClassOf(obj)
    local ok, cls = pcall(function() return obj:GetClass() end)
    if ok and cls ~= nil then return cls end
    local sf = rawget(_G, "StaticFindObject")
    if type(sf) == "function" then
        for _, path in ipairs(PATHS.ruleClassPaths) do
            local ok2, c = pcall(sf, path)
            if ok2 and c ~= nil then return c end
        end
    end
    return nil
end

local function newText(value)
    local ctor = rawget(_G, "FText")
    if type(ctor) == "function" then
        local ok, t = pcall(ctor, value)
        if ok and t ~= nil then return t end
    end
    return value
end

local function writeFirst(obj, names, value, converter)
    for _, name in ipairs(names) do
        local v = value
        if converter then v = converter(value) end
        local ok = pcall(function() obj[name] = v end)
        if ok then return name end
    end
    return nil
end

---------------------------------------------------------------------------------------------------
-- rule assets
---------------------------------------------------------------------------------------------------

local function isFamAsset(cls, full)
    if cls ~= "BCS_SkillItemDataAsset" then return true end
    full = full or ""
    return full:find("FamSkill", 1, true) ~= nil or full:find("FamRule", 1, true) ~= nil
end

local function discoverRuleObjects()
    local out = {}
    for _, cls in ipairs(PATHS.ruleClasses) do
        for _, obj in ipairs(findAll(cls)) do
            if valid(obj) then
                local full = fullName(obj)
                if isFamAsset(cls, full) then
                    local id = readId(obj) or parseRuleId(shortName(obj))
                    if id and not out[id] then out[id] = obj end
                end
            end
        end
    end
    return out
end

local function findRuleObj(id)
    local entry = S.custom[id]
    if entry and valid(entry.obj) then return entry.obj end
    if valid(S.loadedRules[id]) then return S.loadedRules[id] end
    local objs = discoverRuleObjects()
    if objs[id] then return objs[id] end
    if S.ruleLoadTried[id] then return nil end
    local load = rawget(_G, "LoadAsset")
    if type(load) ~= "function" then return nil end
    local name = string.format("DA_FamSkillItem_%04d", id)
    for _, dir in ipairs(PATHS.ruleDirs) do
        local dotted = dir .. name .. "." .. name
        local ok, obj = pcall(load, dotted)
        if ok and valid(obj) then S.ruleLoadTried[id] = true; S.loadedRules[id] = obj; return obj end
        ok, obj = pcall(load, dir .. name)
        if ok and valid(obj) then S.ruleLoadTried[id] = true; S.loadedRules[id] = obj; return obj end
    end
    return nil
end

local function entryFromObject(id, obj)
    local name = firstText(obj, PATHS.nameProps)
    local desc = firstText(obj, PATHS.descProps)
    local category = firstString(obj, PATHS.categoryProps)
    local textKey = firstString(obj, PATHS.textKeyProps)
    -- Built-in assets often store a localization key (SYS_01RUL_NN); prefer the known English name then.
    if BUILTIN_NAMES[id] and (name == nil or name == textKey or name:match("^SYS_")) then
        name = BUILTIN_NAMES[id]
    end
    if not name and textKey then name = textKey end
    if not name then name = BUILTIN_NAMES[id] end
    return {
        id = id,
        name = name or ("Rule " .. tostring(id)),
        description = desc or "",
        category = category,
        textKey = textKey,
        custom = S.custom[id] ~= nil,
        loaded = true,
    }
end

local function entryFromDef(entry)
    local d = entry.def
    return {
        id = d.id,
        name = d.name,
        description = d.description or "",
        category = d.category,
        textKey = entry.textKey,
        custom = true,
        loaded = valid(entry.obj),
    }
end

---------------------------------------------------------------------------------------------------
-- level pools
---------------------------------------------------------------------------------------------------

local function parseLevel(obj)
    local full = fullName(obj) or ""
    if full:find("Default__", 1, true) then return nil end
    local n = shortName(obj):match("DA_GameLevel_0*(%d+)")
    if n then
        local lv = tonumber(n)
        if lv and lv >= MIN_LEVEL and lv <= MAX_LEVEL then return lv end
    end
    for _, name in ipairs({ "GameLevel", "GameLevelIndex", "Level", "LevelIndex", "Stage" }) do
        local v = prop(obj, name)
        if isInt(v) and v >= MIN_LEVEL and v <= MAX_LEVEL then return v end
    end
    return nil
end

local function discoverLevels()
    local out = S.levelMap or {}
    S.levelMap = out
    for _, cls in ipairs(PATHS.levelClasses) do
        for _, obj in ipairs(findAll(cls)) do
            if valid(obj) then
                local lv = parseLevel(obj)
                if lv and not out[lv] then out[lv] = obj end
            end
        end
    end
    return out
end

local function findLevelObj(level)
    local out = discoverLevels()
    if out[level] then return out[level] end
    if S.levelTried[level] then return nil end
    S.levelTried[level] = true
    local load = rawget(_G, "LoadAsset")
    if type(load) ~= "function" then return nil end
    local name = string.format("DA_GameLevel_%02d", level)
    for _, dir in ipairs(PATHS.levelDirs) do
        local ok, obj = pcall(load, dir .. name)
        if ok and valid(obj) then
            if parseLevel(obj) == level or parseLevel(obj) == nil then out[level] = obj; return obj end
        end
    end
    return nil
end

local function findPoolProp(levelObj)
    for _, name in ipairs(PATHS.poolProps) do
        local v = prop(levelObj, name)
        if v ~= nil then
            local kind = containerKind(v)
            if kind then return v, name, kind end
        end
    end
    return nil
end

-- Returns ids, meta or nil, err.
local function readPool(level)
    local levelObj = findLevelObj(level)
    if not levelObj then return nil, "level " .. tostring(level) .. " asset not found" end
    local container, name, kind = findPoolProp(levelObj)
    if not container then return nil, "no rule-pool property found on DA_GameLevel_" .. string.format("%02d", level) end
    local ids, meta = readContainerIds(container, kind)
    meta.prop = name
    meta.levelObj = levelObj
    return ids, meta
end

local function resolvePoolValue(id, entryKind)
    if entryKind == "number" then return id end
    local obj = findRuleObj(id)
    if not obj then return nil, "rule " .. tostring(id) .. " not found" end
    if entryKind == "name" then return shortName(obj) end
    return obj
end

-- Writes the desired id list into an existing pool container. Best effort (UE has no universal Remove).
local function writePool(meta, ids)
    local container, kind = meta.container, meta.kind
    if kind == "set" then return false, "pool is a TSet; writing it is not supported yet" end
    local values = {}
    for i, id in ipairs(ids) do
        local existing = meta.entries and meta.entries[id]
        if meta.entryKind == "struct" and existing and existing.SkillItem ~= nil then
            -- Preserve the exact soft-object path of already-present entries; resolving the
            -- built-in asset object is unnecessary (and can fail for unloaded assets).
            values[i] = existing.SkillItem
        else
            local v, err = resolvePoolValue(id, meta.entryKind)
            if v == nil then return false, err end
            values[i] = v
        end
    end
    if kind == "array" then
        if meta.entryKind == "struct" then
            local n = 0
            pcall(function() n = container:GetArrayNum() end)
            for i = 1, #ids do
                local id = ids[i]
                local curId = nil
                pcall(function() curId = structItemId(container[i]) end)
                if curId ~= id then
                    local fields = meta.entries and meta.entries[id]
                    local tbl = {}
                    local src = fields or { Weight = 1, WeightScaling = 0, ChangeCost = 0 }
                    for k, fv in pairs(src) do tbl[k] = fv end
                    tbl.SkillItem = values[i]
                    local ok = pcall(function() container[i] = tbl end)
                    if not ok then return false, "cannot write pool array entry " .. i end
                end
            end
            for i = n, #ids + 1, -1 do
                local ok, rm = pcall(function() return container.RemoveAt end)
                local done = ok and type(rm) == "function"
                if done then
                    done = pcall(function() container:RemoveAt(i - 1) end)
                end
                if not done then
                    local ok2, err2 = pcall(function() container[i] = nil end)
                    if not ok2 then return false, "cannot clear pool array entry " .. i .. ": " .. tostring(err2) end
                end
            end
            return true
        end
        for i, v in ipairs(values) do
            local ok = pcall(function() container[i] = v end)
            if not ok then return false, "cannot write pool array entry " .. i end
        end
        local n = 0
        pcall(function() n = container:GetArrayNum() end)
        for i = #values + 1, n do
            local ok, err = pcall(function() container[i] = nil end)
            if not ok then return false, "cannot clear pool array entry " .. i .. ": " .. tostring(err) end
        end
        return true
    end
    if kind == "map" then
        for i, id in ipairs(ids) do
            local key = (meta.keys and meta.keys[id]) or id
            local ok = pcall(function() container:Add(key, values[i]) end)
            if not ok then return false, "cannot write pool map entry " .. tostring(id) end
        end
        local wanted = {}
        for _, id in ipairs(ids) do wanted[id] = true end
        for id, key in pairs(meta.keys or {}) do
            if not wanted[id] then
                local ok, err = pcall(function() container:Add(key, nil) end)
                if not ok then return false, "cannot clear pool map entry " .. id .. ": " .. tostring(err) end
            end
        end
        return true
    end
    return false, "unknown pool container"
end

local function poolIds(level)
    local ids = readPool(level) or {}
    for rid, entry in pairs(S.custom) do
        if entry.enabled() and contains(entry.def.levels, level) and not contains(ids, rid) then
            ids[#ids + 1] = rid
        end
    end
    return ids
end

local function applyPool(level, normalised)
    local current, meta = readPool(level)
    if current == nil then return nil, meta end
    local nextIds = M.mergeIds(current, normalised)
    local ok, err = writePool(meta, nextIds)
    if not ok then return nil, err end
    local actual = readPool(level)
    if not actual or #actual ~= #nextIds then return nil, "pool write read-back differs" end
    for _, id in ipairs(nextIds) do
        if not contains(actual, id) then return nil, "pool write read-back differs" end
    end
    return nextIds
end

local function readAllPools()
    local out = {}
    for level = MIN_LEVEL, MAX_LEVEL do out[level] = poolIds(level) end
    return out
end

local function levelsFor(id, pools)
    local out = {}
    for level = MIN_LEVEL, MAX_LEVEL do
        if contains(pools[level], id) then out[#out + 1] = level end
    end
    return out
end

---------------------------------------------------------------------------------------------------
-- live rule state + callbacks
---------------------------------------------------------------------------------------------------

local function activeIdsFrom(v)
    if v == nil then return nil end
    local id = valueId(v)
    if id then return { id } end
    local kind = containerKind(v)
    if kind then
        local ids = readContainerIds(v, kind)
        return ids
    end
    return nil
end

local function readActiveIds()
    local sources = {}
    local mg, fam = mainGame(), famDrinker()
    if valid(mg) then sources[#sources + 1] = mg end
    if valid(fam) then sources[#sources + 1] = fam end
    for _, src in ipairs(sources) do
        for _, name in ipairs(PATHS.activeProps) do
            local v = prop(src, name)
            if v ~= nil then
                local ids = activeIdsFrom(v)
                if ids then return ids, name end
            end
        end
    end
    return nil
end

local function buildFamState()
    local st = { rules = {} }
    local fam = famDrinker()
    if valid(fam) then
        local ok, status = pcall(function() return fam.DrinkerStatus end)
        if ok and valid(status) then
            pcall(function()
                st.alcohol = status.AlcoholCurrent
                st.max = status.AlcoholMax
            end)
        end
    end
    local pp = progress()
    if valid(pp) then
        pcall(function()
            st.level = pp:GetCurrentGameLevel()
            st.round = pp:GetCurrentRoundIndex()
        end)
    end
    local mg = mainGame()
    if valid(mg) then
        pcall(function() st.turn = mg[PATHS.turnProp] end)
        for _, name in ipairs(PATHS.gaugeProps) do
            local v = prop(mg, name)
            if isInt(v) or type(v) == "number" then st.gauge = v; break end
        end
    end
    local ids = readActiveIds()
    st.rules = ids or copyList(S.activeIds)
    if S.lastPick then st.lastPick = { index = S.lastPick.index } end
    return st
end

local function makeCtx(entry, ids)
    local ctx = { id = entry.def.id, name = entry.def.name, rule = entry.def, rules = copyList(ids) }
    local ok, fs = pcall(buildFamState)
    if ok and fs then ctx.fam = fs end
    local g = entry.game
    if g and type(g.state) == "function" then
        local ok2, s = pcall(g.state)
        if ok2 and s then ctx.game = s end
    end
    return ctx
end

local function callDef(entry, kind, ctx)
    local fn = entry.def[kind]
    if type(fn) ~= "function" then return end
    if entry.enabled and not entry.enabled() then return end
    local ok, err = pcall(fn, ctx)
    if not ok then
        entry.errors = entry.errors or {}
        local n = (entry.errors[kind] or 0) + 1
        entry.errors[kind] = n
        if n <= 5 then
            log.modError(entry.modId, "famRules %s callback of rule %d failed: %s", kind, entry.def.id, tostring(err))
        end
    end
end

local function subscribeCadence(entry, run)
    local game = entry.game
    if not game or type(game.on) ~= "function" then
        return nil, "cadence requires Mod.game.on"
    end
    local off = {}
    local stopped = false
    local level, round, lastTurn
    local roundReady = false
    local counts = { glasses = 0, turns = 0, rounds = 0 }

    local function stop()
        stopped = true
        local pending = off
        off = {}
        return ownership.drain(pending)
    end

    local function subscribe(on, label, fn, event)
        local function guarded(...)
            if not stopped and entry.enabled() and S.custom[entry.def.id] == entry then fn(...) end
        end
        local ok, unsubscribe
        if event then
            ok, unsubscribe = pcall(on, event, guarded)
        else
            ok, unsubscribe = pcall(on, guarded)
        end
        if ok and type(unsubscribe) == "function" then
            off[#off + 1] = unsubscribe
            return true
        end
        stop()
        return nil, "cadence could not subscribe to " .. label
    end

    local function advance(kind)
        local interval = entry.def[CADENCE_FIELDS[kind]]
        if not interval then return end
        local count = counts[kind] + 1
        counts[kind] = count
        if count % interval ~= 0 then return end
        local ids = readActiveIds()
        if not contains(ids, entry.def.id) then return end
        local ctx = makeCtx(entry, ids)
        ctx.trigger, ctx.count = kind, count
        callDef(entry, "onTrigger", ctx)
    end

    local function observeRound(state)
        if type(state) ~= "table" or not isInt(state.level) or not isInt(state.round) then return end
        if state.level ~= level or state.round ~= round then
            level, round, lastTurn = state.level, state.round, nil
            counts.glasses, counts.turns = 0, 0
            roundReady = true
            advance("rounds")
        else
            roundReady = true
        end
        return roundReady
    end

    local handlers = {
        gameStart = observeRound,
        roundChange = function(index)
            -- The setter can fire inside Start, before the round is playable.
            if isInt(index) and index ~= round then roundReady = false end
        end,
        turnStart = function(state)
            if not observeRound(state) then return end
            local turn = tonumber(state.turn)
            if turn ~= nil and turn == lastTurn then return end
            lastTurn = turn
            advance("turns")
        end,
        drink = function(info)
            -- Count one bartender achievement notification, regardless of the drink list length.
            if roundReady and type(info) == "table" and info.who == "fam" then advance("glasses") end
        end,
    }
    for name, fn in pairs(handlers) do
        local ok, err = subscribe(game.on, name, fn, name)
        if not ok then return nil, err end
    end
    if run and type(run.onReset) == "function" then
        local ok, err = subscribe(run.onReset, "Mod.run.onReset", function()
            level, round, lastTurn, roundReady = nil, nil, nil, false
            counts.glasses, counts.turns, counts.rounds = 0, 0, 0
        end)
        if not ok then return nil, err end
    end
    return stop
end

local function emitRuleChanged(payload)
    pcall(bus.emit, "ruleChanged", payload)
end

local function isChallengeActive(ids)
    for _, id in ipairs(ids or {}) do
        local e = S.custom[id]
        if e and e.Mod and e.Mod.game and type(e.Mod.game.state) == "function" then
            local ok, st = pcall(e.Mod.game.state)
            if ok and type(st) == "table" then return st.challenge == true end
        end
    end
    for _, e in pairs(S.custom) do
        if e.Mod and e.Mod.game and type(e.Mod.game.state) == "function" then
            local ok, st = pcall(e.Mod.game.state)
            if ok and type(st) == "table" then return st.challenge == true end
        end
    end
    return false
end

local function syncChallengeMultipliers(ids)
    local isChallenge = isChallengeActive(ids)
    local desired = {} -- modId -> { mod = Mod, mul = { ruleName -> val } }
    if isChallenge then
        for _, id in ipairs(ids or {}) do
            local e = S.custom[id]
            if e and e.enabled() and e.def.challengeMultipliers and e.Mod
                and e.Mod.game and e.Mod.game.rules then
                local bucket = desired[e.modId]
                if not bucket then
                    bucket = { mod = e.Mod, mul = {} }
                    desired[e.modId] = bucket
                end
                for k, v in pairs(e.def.challengeMultipliers) do
                    local ruleName = CHALLENGE_KEYS[k]
                    if ruleName then
                        bucket.mul[ruleName] = (bucket.mul[ruleName] or 1) * v
                    end
                end
            end
        end
    end

    -- Clear any previously applied challenge multipliers that are no longer desired.
    for modId, applied in pairs(S.appliedChallenge) do
        local bucket = desired[modId]
        local modObj = applied._mod
        for ruleName in pairs(applied) do
            if ruleName ~= "_mod" and (not bucket or bucket.mul[ruleName] == nil) then
                if modObj and modObj.game and modObj.game.rules and type(modObj.game.rules.clear) == "function" then
                    pcall(modObj.game.rules.clear, ruleName)
                end
                applied[ruleName] = nil
            end
        end
    end

    -- Apply desired challenge multipliers.
    for modId, bucket in pairs(desired) do
        local applied = S.appliedChallenge[modId]
        if not applied then
            applied = { _mod = bucket.mod }
            S.appliedChallenge[modId] = applied
        end
        applied._mod = bucket.mod
        if type(bucket.mod.game.rules.set) == "function" then
            for ruleName, val in pairs(bucket.mul) do
                pcall(bucket.mod.game.rules.set, ruleName, val)
                applied[ruleName] = true
            end
        end
    end
end

local function clearEntryTokens(e)
    if not e then return end
    if e.hideAbvToken then
        pcall(function() e.hideAbvToken:clear() end)
        e.hideAbvToken = nil
    end
    if e.chaosToken then
        pcall(function() e.chaosToken:clear() end)
        e.chaosToken = nil
    end
end

local function syncRuleEffects(ids, removed)
    for _, id in ipairs(removed or {}) do
        clearEntryTokens(S.custom[id])
    end
    for _, id in ipairs(ids or {}) do
        local e = S.custom[id]
        if e and e.enabled() and e.Mod then
            if e.def.hiddenAbvs ~= nil and not e.hideAbvToken then
                local drinks = e.Mod.game and e.Mod.game.drinks
                if drinks and type(drinks.hideAbv) == "function" then
                    local ok, tok = pcall(drinks.hideAbv, e.def.hiddenAbvs, { ruleId = e.def.id })
                    if ok and tok then e.hideAbvToken = tok end
                end
            end
            if e.def.excludeFromChaosTrick ~= nil and not e.chaosToken then
                local battle = e.Mod.battle
                if battle and type(battle.excludeFromChaosTrick) == "function" then
                    local ok, tok = pcall(battle.excludeFromChaosTrick, e.def.excludeFromChaosTrick)
                    if ok and tok then e.chaosToken = tok end
                end
            end
        end
    end
    syncChallengeMultipliers(ids)
end

local function refreshActive()
    if S.refreshing then return end
    local ids = readActiveIds()
    if ids == nil then return end
    S.refreshing = true
    local key = keyOf(ids)
    if not S.activeKnown then
        S.activeKnown = true
        S.activeIds, S.activeKey = ids, key
        syncRuleEffects(ids, nil)
        emitRuleChanged({ rules = copyList(ids), previous = {}, added = copyList(ids), removed = {}, initial = true })
        for _, id in ipairs(ids) do
            local e = S.custom[id]
            if e then callDef(e, "onApply", makeCtx(e, ids)) end
        end
        S.refreshing = false
        return
    end
    if key ~= S.activeKey then
        local previous = copyList(S.activeIds)
        local added, removed = diffIds(previous, ids)
        S.activeIds, S.activeKey = ids, key
        syncRuleEffects(ids, removed)
        emitRuleChanged({ rules = copyList(ids), previous = previous, added = added, removed = removed })
        for _, id in ipairs(removed) do
            local e = S.custom[id]
            if e then callDef(e, "onRemove", makeCtx(e, ids)) end
        end
        for _, id in ipairs(added) do
            local e = S.custom[id]
            if e then callDef(e, "onApply", makeCtx(e, ids)) end
        end
    end
    S.refreshing = false
end

local realizePending -- defined with the custom-rule helpers below

local function onTurnAll()
    realizePending(true)
    refreshActive()
    local ids = S.activeIds or {}
    syncChallengeMultipliers(ids)
    for id, e in pairs(S.custom) do
        if contains(ids, id) then callDef(e, "onTurn", makeCtx(e, ids)) end
    end
end

---------------------------------------------------------------------------------------------------
-- custom rules
---------------------------------------------------------------------------------------------------

local function cloneRule(tmpl, id)
    local ctor = rawget(_G, "StaticConstructObject")
    if type(ctor) ~= "function" then return nil, "StaticConstructObject unavailable" end
    local cls = getClassOf(tmpl)
    if cls == nil then return nil, "cannot find the rule asset class" end
    local outer
    pcall(function() outer = tmpl:GetOuter() end)
    local fnameCtor = rawget(_G, "FName")
    local name = (type(fnameCtor) == "function") and fnameCtor("PNDM_FamRule_" .. id) or ("PNDM_FamRule_" .. id)
    local ok, obj = pcall(ctor, cls, outer, name, RF_PUBLIC_STANDALONE, 0, false, false, tmpl)
    if not ok then return nil, tostring(obj) end
    if not valid(obj) then return nil, "StaticConstructObject returned nothing" end
    return obj
end

-- Registers the name/description on a cloned asset. Prefers literal FText properties (like drinks/tricks).
local function registerText(obj, def, entry)
    local set = {}
    local nameProp = writeFirst(obj, PATHS.nameProps, def.name, newText)
    if nameProp then set.name = nameProp end
    local descProp = writeFirst(obj, PATHS.descProps, def.description or "", newText)
    if descProp then set.description = descProp end
    if def.category then
        local catProp = writeFirst(obj, PATHS.categoryProps, def.category)
        if not catProp then catProp = writeFirst(obj, PATHS.categoryProps, def.category, newText) end
        if catProp then set.category = catProp end
    end
    if not nameProp then
        -- The asset may keep only a localization key. Writing the key is the best we can do until the loader
        -- can add rows to the game's text tables.
        local key = "PNDM_RULE_" .. tostring(def.id) .. "_NAME"
        local keyProp = writeFirst(obj, PATHS.textKeyProps, key)
        if keyProp then
            entry.textKey = key
            set.textKey = keyProp
        end
    end
    if not descProp and def.description and def.description ~= "" and not set.textKey then
        local key = "PNDM_RULE_" .. tostring(def.id) .. "_DESC"
        local keyProp = writeFirst(obj, PATHS.textKeyProps, key)
        if keyProp then set.textKey = keyProp end
    end
    entry.textProps = set
    return set
end

local function addToPools(entry, quiet)
    if not valid(entry.obj) then return end
    for _, level in ipairs(entry.def.levels) do
        if not entry.pooled[level] then
            local ids, err = applyPool(level, { add = { entry.def.id } })
            if ids then
                entry.pooled[level] = true
            elseif not quiet then
                warnOnce("pool:" .. entry.def.id .. ":" .. level, "rule %d could not be added to level %d pool: %s",
                    entry.def.id, level, tostring(err))
            end
        end
    end
end

local function realizeOne(id, entry, quiet)
    if valid(entry.obj) then
        addToPools(entry, quiet)
        return true
    end
    local objs = discoverRuleObjects()
    local tmpl = objs[entry.def.template]
    local base = S.custom[entry.def.template]
    if base then
        if valid(base.obj) then tmpl = base.obj else return true end -- wait for the template rule
    end
    if not tmpl then
        -- Built-in FamSkillItem assets are soft-loaded; once the main game exists, load the template asset.
        if next(objs) == nil and not mainGame() and not progress() then return true end -- game not loaded yet: keep it pending
        tmpl = findRuleObj(entry.def.template)
    end
    if not tmpl then
        return false, "template rule " .. tostring(entry.def.template) .. " not found"
    end
    local obj, err = cloneRule(tmpl, id)
    if not obj then return false, err end
    pcall(function() obj.Id = id end)
    writeFirst(obj, PATHS.idProps, id)
    registerText(obj, entry.def, entry)
    pcall(function() obj.bIsEnabled = true end)
    entry.obj = obj
    addToPools(entry, quiet)
    return true
end

realizePending = function(quiet)
    for id, entry in pairs(S.custom) do
        if not valid(entry.obj) then
            local ok, err = realizeOne(id, entry, quiet)
            if not ok and not quiet then
                warnOnce("realize:" .. id, "custom rule %d could not be created: %s", id, tostring(err))
            end
        elseif valid(entry.obj) then
            addToPools(entry, quiet)
        end
    end
end

---------------------------------------------------------------------------------------------------
-- hooks
---------------------------------------------------------------------------------------------------

local function hookOnce(path, pre, post)
    if S.hooked[path] == true then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then S.hooked[path] = false; return false end
    local ok = pcall(reg, path, pre or function() end, post)
    S.hooked[path] = ok and true or false
    if not ok then warnOnce("hook:" .. path, "cannot hook %s", path) end
    return ok
end

local function probeFunction(path)
    local classPath, fnName = path:match("^(.-):([^:]+)$")
    if not classPath or not fnName then return nil end
    local set = S.fnCache[classPath]
    if set == nil then
        local sf = rawget(_G, "StaticFindObject")
        local gf = rawget(_G, "GetObjectFunctions")
        if type(sf) ~= "function" or type(gf) ~= "function" then return nil end
        local ok, cls = pcall(sf, classPath)
        if not ok or not valid(cls) then return nil end
        local okF, list = pcall(gf, cls)
        if not okF or type(list) ~= "table" then return nil end
        set = {}
        for _, name in ipairs(list) do
            if type(name) == "string" then set[name] = true end
        end
        S.fnCache[classPath] = set
    end
    return set[fnName] == true
end

-- Candidate rule hooks: only register paths whose UFUNCTION actually exists on the class.
-- A missing candidate is expected on builds without that entry point, so it is not warned.
local function hookCandidate(path, pre, post)
    if S.hooked[path] == true then return true, true end
    local exists = probeFunction(path)
    if exists == false then return false, true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then S.hooked[path] = false; return false, exists end
    local ok, res = pcall(reg, path, pre or function() end, post)
    if ok and res == false then ok = false end
    S.hooked[path] = ok and true or false
    if not ok and exists == true then
        warnOnce("hook:" .. path, "cannot hook %s", path)
    end
    return ok, exists
end

local function installHooks()
    hookOnce("/Script/Bacchus.BCS_MainGameSubsystem:Start", nil, function()
        runSafe("fam start", function()
            S.levelTried = {}
            S.levelMap = nil
            S.ruleLoadTried = {}
            S.activeKnown = false
            S.activeIds, S.activeKey = {}, ""
            realizePending(false)
            refreshActive()
        end)
    end)
    hookOnce("/Script/Bacchus.BCS_MainGameSubsystem:SetupDrinkDeck", nil, function()
        runSafe("fam turn", onTurnAll)
    end)
    hookOnce("/Script/Bacchus.BCS_PlayerProgressSubsystem:SetCurrentGameLevel", nil, function()
        runSafe("fam level", function()
            realizePending(false)
            refreshActive()
        end)
    end)
    if S.ruleHookProbe == nil then
        local total = #PATHS.ruleHooks
        local present, registered, discoveryRan = 0, 0, true
        for _, path in ipairs(PATHS.ruleHooks) do
            local exists = probeFunction(path)
            if exists == nil then discoveryRan = false end
            if exists == true then present = present + 1 end
            if exists ~= false then
                local function check() runSafe("fam rule hook " .. path, refreshActive) end
                local ok = hookCandidate(path, check, check)
                if ok then registered = registered + 1 end
            end
        end
        S.ruleHookProbe = { total = total, present = present, registered = registered, discovery = discoveryRan }
        M.lastRuleHookProbe = S.ruleHookProbe
        log.info("[famRules] rule hook candidates: %d/%d present (%d registered)", present, total, registered)
        if not discoveryRan and registered == 0 then
            warnOnce("rule-hooks", "none of the %d rule-change hook candidates could be registered", total)
        end
    end
end

---------------------------------------------------------------------------------------------------
-- Femme glass-pick AI
---------------------------------------------------------------------------------------------------

local function collectObjects(c, kind)
    local out = collectContainer(c, kind)
    return out
end

local function collectGlasses(mg, ability)
    local list, seen = {}, {}
    local function add(v)
        v = deref(v)
        if not valid(v) then return end
        local ok, addr = pcall(function() return v:GetAddress() end)
        if ok and addr and seen[addr] then return end
        if ok and addr then seen[addr] = true end
        list[#list + 1] = v
    end
    local sources = {}
    if valid(mg) then sources[#sources + 1] = mg end
    if valid(ability) then sources[#sources + 1] = ability end
    for _, src in ipairs(sources) do
        if valid(src) and #list == 0 then
            for _, name in ipairs(PATHS.pickProps) do
                local v = prop(src, name)
                if v ~= nil then
                    local kind = containerKind(v)
                    if kind then
                        for _, item in ipairs(collectObjects(v, kind)) do add(item) end
                    else
                        add(v)
                    end
                end
                if #list > 0 then break end
            end
        end
    end
    if #list == 0 then
        for _, obj in ipairs(findAll(PATHS.glassClass)) do add(obj) end
    end
    local out = {}
    for i, obj in ipairs(list) do
        local glass = { index = i, obj = obj, object = obj }
        for _, name in ipairs(PATHS.glassProps) do
            local v = prop(obj, name)
            if v ~= nil then glass[name] = v end
        end
        local fn = prop(obj, "CanSelect")
        if type(fn) == "function" then
            local ok, can = pcall(fn, obj)
            if ok then glass.selectable = can end
        end
        out[i] = glass
    end
    return out
end

local function tryPick(sourceFn, stage, ability)
    if #S.pickers == 0 or S.picking then return false end
    local mg = mainGame()
    if not valid(mg) then return false end
    local glasses = collectGlasses(mg, ability)
    if #glasses == 0 then return false end
    local picked
    for _, picker in ipairs(S.pickers) do
        if not picker.enabled or picker.enabled() then
            local ok, res = pcall(picker.fn, glasses)
            if not ok then
                log.modError(picker.modId, "fam.onPick callback failed: %s", tostring(res))
            elseif isInt(res) and res >= 1 and res <= #glasses then
                picked = res
                break
            end
        end
    end
    if not picked then return false end
    local glass = glasses[picked].obj
    S.picking = true
    local done = false
    for _, name in ipairs(PATHS.selectFns) do
        if name ~= sourceFn then
            local fn = prop(mg, name)
            if type(fn) == "function" then
                local ok = pcall(fn, mg, glass)
                if ok then done = true; break end
            end
        end
    end
    if not done then
        for _, name in ipairs(PATHS.selectPropProps) do
            local value = glass
            if name:lower():find("index", 1, true) then value = picked end
            local ok = pcall(function() mg[name] = value end)
            if ok then done = true; break end
        end
    end
    S.picking = false
    if done then S.lastPick = { index = picked, glass = glass, stage = stage or "?" } end
    return done
end

local function schedule(fn)
    if type(ExecuteWithDelay) == "function" then
        ExecuteWithDelay(16, function()
            if type(ExecuteInGameThread) == "function" then ExecuteInGameThread(fn) else fn() end
        end)
    else
        fn()
    end
end

local function installPickHooks()
    for _, path in ipairs(PATHS.pickHooks) do
        local fname = path:match(":([^:]+)$")
        hookOnce(path, function()
            S.pickHandled[path] = callSafe("pick pre " .. path, tryPick, fname, "pre") == true
        end, function()
            if not S.pickHandled[path] then callSafe("pick post " .. path, tryPick, fname, "post") end
            S.pickHandled[path] = nil
        end)
    end
    local reg = rawget(_G, "NotifyOnNewObject")
    if type(reg) == "function" then
        for _, cls in ipairs(PATHS.pickClasses) do
            if S.notifiers[cls] ~= true then
                local ok = pcall(reg, cls, function(obj)
                    schedule(function() tryPick(nil, "object", obj) end)
                end)
                S.notifiers[cls] = ok and true or false
            end
        end
    end
end

---------------------------------------------------------------------------------------------------
-- public API
---------------------------------------------------------------------------------------------------

local function listRules()
    installHooks()
    realizePending(true)
    local pools = readAllPools()
    local activeIds = readActiveIds()
    local activeSet = {}
    for _, id in ipairs(activeIds or S.activeIds or {}) do activeSet[id] = true end
    local objs = discoverRuleObjects()
    local out, seen = {}, {}
    for id, obj in pairs(objs) do
        local entry = entryFromObject(id, obj)
        entry.levels = levelsFor(id, pools)
        entry.active = activeSet[id] == true
        out[#out + 1] = entry
        seen[id] = true
    end
    for id, entry in pairs(S.custom) do
        if not seen[id] then
            local e = entryFromDef(entry)
            e.levels = levelsFor(id, pools)
            e.active = activeSet[id] == true
            out[#out + 1] = e
            seen[id] = true
        end
    end
    for id, name in pairs(BUILTIN_NAMES) do
        if not seen[id] then
            out[#out + 1] = {
                id = id, name = name, description = "", category = nil, textKey = nil,
                custom = false, loaded = false, levels = levelsFor(id, pools), active = activeSet[id] == true,
            }
            seen[id] = true
        end
    end
    table.sort(out, function(a, b) return a.id < b.id end)
    return out
end

local function getRule(id)
    if not isInt(id) then return nil, "rule id must be an integer" end
    installHooks()
    realizePending(true)
    local entry = S.custom[id] and entryFromDef(S.custom[id]) or nil
    if not entry then
        local obj = findRuleObj(id)
        if obj then entry = entryFromObject(id, obj) end
    end
    if not entry and BUILTIN_NAMES[id] then
        entry = { id = id, name = BUILTIN_NAMES[id], description = "", custom = false, loaded = false }
    end
    if not entry then return nil, "unknown rule " .. tostring(id) end
    local pools = readAllPools()
    entry.levels = levelsFor(id, pools)
    local activeIds = readActiveIds()
    entry.active = contains(activeIds or S.activeIds or {}, id)
    return entry
end

local poolPatchSlots = {}

local function getPool(level, spec, registerPatch)
    if not (isInt(level) and level >= MIN_LEVEL and level <= MAX_LEVEL) then
        return nil, "level must be an integer 1..5"
    end
    installHooks()
    local normalised
    if spec ~= nil then
        normalised, spec = M.normalizePoolSpec(spec)
        if not normalised then return nil, spec end
    end
    realizePending(true)
    if normalised then return registerPatch(level, normalised) end
    local ids, err = readPool(level)
    if ids == nil then return nil, err end
    for rid, entry in pairs(S.custom) do
        if entry.enabled() and contains(entry.def.levels, level) and not contains(ids, rid) then
            ids[#ids + 1] = rid
        end
    end
    return ids
end

local function addRule(def, modInfo, Mod)
    installHooks()
    local d, err = M.normalizeAdd(def)
    if not d then return false, err end
    local previous = S.custom[d.id]
    if previous and previous.modId ~= modInfo.id then
        return false, string.format("id %d is already used by mod %s", d.id, tostring(previous.modId))
    end
    -- Custom ids start at 1000, so they cannot collide with the game's 1..19 rules.
    local entry = {
        def = d,
        modId = modInfo.id,
        modDir = modInfo.dir,
        pooled = {},
        errors = {},
        enabled = function() return modInfo.enabled ~= false end,
        game = Mod and Mod.game or nil,
        Mod = Mod,
    }
    if d.rerolls ~= nil and Mod and type(Mod.hook) == "function" and not S.rerollHookedMods[modInfo.id] then
        local okH = pcall(Mod.hook, PATHS.getRerollCost, {
            post = function(_self, rerollCount, ctx)
                if type(ctx) ~= "userdata" and type(ctx) ~= "table" then return end
                if type(ctx.setReturn) ~= "function" then return end
                local maxFree
                for _, rid in ipairs(S.activeIds or {}) do
                    local e = S.custom[rid]
                    if e and e.enabled() and e.def.rerolls ~= nil then
                        if maxFree == nil or e.def.rerolls > maxFree then
                            maxFree = e.def.rerolls
                        end
                    end
                end
                if maxFree ~= nil and (tonumber(rerollCount) or 0) < maxFree then
                    ctx:setReturn(0)
                end
            end,
        })
        if okH then S.rerollHookedMods[modInfo.id] = true end
    end
    if d.onTrigger then
        local stop, subErr = subscribeCadence(entry, Mod and Mod.run)
        if not stop then return false, subErr end
        entry.stopCadence = stop
    end
    S.custom[d.id] = entry
    local ok, realized, rerr = pcall(realizeOne, d.id, entry, false)
    if not ok or not realized then
        S.custom[d.id] = previous
        if entry.stopCadence then entry.stopCadence() end
        return false, ok and rerr or tostring(realized)
    end
    if previous and previous.stopCadence then
        local stopped, detail = previous.stopCadence()
        if not stopped then ownership.failed(modInfo, "femme rule cadence", detail) end
    end
    refreshActive()
    return true, nil, entry
end

local function triggerRule(id)
    if not isInt(id) then return false, "rule id must be an integer" end
    installHooks()
    realizePending(true)
    local obj = findRuleObj(id)
    if not obj then return false, "rule " .. tostring(id) .. " not found" end
    local mg = mainGame()
    if not valid(mg) then return false, "game not ready" end
    for _, name in ipairs({ "AddFamRule", "ApplyFamRule", "SetFamRule", "TriggerFamRule", "ChangeFamRule",
        "SelectFamRule", "StartFamRule", "AddFamSkillItem", "ApplyFamSkillItem", "SetFamSkillItem",
        "TriggerFamSkillItem" }) do
        local fn = prop(mg, name)
        if type(fn) == "function" then
            local ok = pcall(fn, mg, obj)
            if ok then
                refreshActive()
                return true
            end
        end
    end
    return false, "no known fam-rule trigger function exists on BCS_MainGameSubsystem (untested)"
end

function M.forMod(modInfo, api, Mod)
    -- hooks are installed lazily by the first public call that needs them (list/add/on/state/...).
    local id = modInfo.id
    local function registerPatch(level, spec)
        if modInfo.enabled == false then return nil, "mod is disabled" end
        local current, meta = readPool(level)
        if not current then return nil, meta end
        local nextIds = M.mergeIds(current, spec)
        local undo = {}
        ownership.defer(modInfo, "femme level " .. level .. " pool patch", function() return ownership.drain(undo) end)
        local ok, err = ownership.patch(undo, poolPatchSlots, level, function() return current end, function(ids)
            if not valid(meta.levelObj) then return true end
            local actual, currentMeta = readPool(level)
            if not actual then return false, currentMeta end
            local written, writeErr = writePool(currentMeta, ids)
            if not written then return false, writeErr end
            actual = readPool(level)
            if not actual or #actual ~= #ids then return false, "pool write read-back differs" end
            for _, rid in ipairs(ids) do
                if not contains(actual, rid) then return false, "pool write read-back differs" end
            end
            return true
        end, nextIds)
        if not ok then return nil, err end
        return nextIds
    end

    local famRules = {}
    famRules.events = { "ruleChanged" }
    famRules.builtin = copyList((function()
        local out = {}
        for rid in pairs(BUILTIN_NAMES) do out[#out + 1] = rid end
        table.sort(out)
        return out
    end)())

    function famRules.list()
        local ok, res = pcall(listRules)
        if not ok then
            log.modWarn(id, "[famRules] list failed: %s", tostring(res))
            return {}
        end
        return res
    end

    function famRules.get(rid)
        local ok, res, err = pcall(getRule, rid)
        if not ok then
            log.modWarn(id, "[famRules] get failed: %s", tostring(res))
            return nil, tostring(res)
        end
        if res == nil then log.modWarn(id, "[famRules] get: %s", tostring(err)) end
        return res, err
    end

    function famRules.pool(level, spec)
        local ok, res, err = pcall(getPool, level, spec, registerPatch)
        if not ok then
            log.modWarn(id, "[famRules] pool failed: %s", tostring(res))
            return nil, tostring(res)
        end
        if res == nil then log.modWarn(id, "[famRules] pool: %s", tostring(err)) end
        return res, err
    end

    function famRules.setPool(level, spec)
        local normalized, validation = M.normalizePoolSpec(spec)
        if not normalized then return false, validation end
        local ok, res, err = pcall(getPool, level, spec, registerPatch)
        if not ok then
            log.modWarn(id, "[famRules] setPool failed: %s", tostring(res))
            return false, tostring(res)
        end
        if not res then log.modWarn(id, "[famRules] setPool: %s", tostring(err)); return false, err end
        return true
    end

    function famRules.add(def)
        if modInfo.enabled == false then return false, "mod is disabled" end
        local conflicts = api and api.shared and api.shared.conflicts
        if conflicts and type(def) == "table" and def.id ~= nil then
            local claim = "fam:" .. tostring(def.id)
            conflicts.claim("rule", claim, id)
            ownership.defer(modInfo, "femme rule claim", function() conflicts.release("rule", claim, id) end)
        end
        local ok, res, err, entry = pcall(addRule, def, modInfo, Mod)
        if not ok then
            log.modWarn(id, "[famRules] add failed: %s", tostring(res))
            return false, tostring(res)
        end
        if not res then
            log.modWarn(id, "[famRules] add: %s", tostring(err))
        else
            local rid = entry.def.id
            ownership.defer(modInfo, "femme rule " .. rid, function()
                local undo = {}
                if entry.stopCadence then undo[#undo + 1] = entry.stopCadence end
                for _, level in ipairs(entry.def.levels) do
                    if entry.pooled[level] then
                        undo[#undo + 1] = function()
                            local ids, detail = applyPool(level, { remove = { rid } })
                            if not ids then return false, detail end
                            return true
                        end
                    end
                end
                if S.custom[rid] == entry then S.custom[rid] = nil end
                clearEntryTokens(entry)
                syncChallengeMultipliers(S.activeIds)
                if valid(entry.obj) then
                    undo[#undo + 1] = function()
                        if valid(entry.obj) then
                            local ok = pcall(function() entry.obj.bIsEnabled = false end)
                            if not ok then return false, "could not disable custom rule" end
                        end
                        return true
                    end
                end
                return ownership.drain(undo)
            end)
        end
        return res, err
    end

    function famRules.trigger(rid)
        local ok, res, err = pcall(triggerRule, rid)
        if not ok then
            log.modWarn(id, "[famRules] trigger failed: %s", tostring(res))
            return false, tostring(res)
        end
        if not res then log.modWarn(id, "[famRules] trigger: %s", tostring(err)) end
        return res, err
    end

    -- ruleChanged is emitted by this module (the loader has no native rule event yet); other names pass through to
    -- Mod.game.on when that event exists.
    function famRules.on(name, fn)
        if type(name) ~= "string" or name == "" then error("famRules.on: event name must be a string", 2) end
        if type(fn) ~= "function" then error("famRules.on: handler must be a function", 2) end
        if name == "ruleChanged" then
            if modInfo.enabled == false then return function() return false end end
            installHooks()
            return ownership.subscription(modInfo, "femme rule event", bus.on(name, fn, id))
        end
        if Mod and Mod.game and type(Mod.game.on) == "function" then return Mod.game.on(name, fn) end
        error("famRules.on: unknown event '" .. tostring(name) .. "'", 2)
    end

    -------------------------------- Femme AI / state
    local fam = {}

    function fam.state()
        installHooks()
        local ok, st = pcall(buildFamState)
        if not ok then
            log.modWarn(id, "[fam] state failed: %s", tostring(st))
            return nil, tostring(st)
        end
        return st
    end

    -- onPick(fn(glasses) -> index|nil): fn gets a 1-based array of { index, obj, selectable, DrinkID?, Alcohol? }.
    function fam.onPick(fn)
        if type(fn) ~= "function" then error("fam.onPick: handler must be a function", 2) end
        installPickHooks()
        local picker = {
            fn = fn,
            modId = id,
            enabled = function() return modInfo.enabled ~= false end,
        }
        S.pickers[#S.pickers + 1] = picker
        return ownership.subscription(modInfo, "femme picker", function()
            for i, p in ipairs(S.pickers) do
                if p == picker then table.remove(S.pickers, i); return true end
            end
            return false
        end)
    end

    return { famRules = famRules, fam = fam }
end

return M
