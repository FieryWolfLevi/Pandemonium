-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.game_levels_ext: Character Level >20, XP cap extensions, and Story Level extensions.
-- Merges into Mod.game.levels and Mod.game.player.
local log = require("core.log")
local ownership = require("core.ownership")

local M = {}

local VANILLA_MAX_PLAYER_LEVEL = 20
local VANILLA_MAX_STORY_LEVEL = 3

local PATHS = {
    progressClass = "BCS_PlayerProgressSubsystem",
    getMaxPlayerLevel = "/Script/Bacchus.BCS_PlayerProgressSubsystem:GetMaxPlayerLevel",
    setPlayerLevel = "/Script/Bacchus.BCS_PlayerProgressSubsystem:SetPlayerLevel",
    addPlayerLevel = "/Script/Bacchus.BCS_PlayerProgressSubsystem:AddPlayerLevel",
    addBattleXP = "/Script/Bacchus.BCS_PlayerProgressSubsystem:AddBattleXP",
    getMaxGameLevel = "/Script/Bacchus.BCS_PlayerProgressSubsystem:GetMaxGameLevel",
    setCurrentGameLevel = "/Script/Bacchus.BCS_PlayerProgressSubsystem:SetCurrentGameLevel",
    getGameLevelData = "/Script/Bacchus.BCS_PlayerProgressSubsystem:GetGameLevelData",
}

---------------------------------------------------------------------------------------------------
-- pure helpers
---------------------------------------------------------------------------------------------------
local P = {}

local function isInt(v)
    return type(v) == "number" and v == math.floor(v) and v ~= math.huge and v ~= -math.huge
end

function P.defaultCurveRow(lv, baseRow)
    local b = type(baseRow) == "table" and baseRow or {}
    local over = math.max(0, lv - VANILLA_MAX_PLAYER_LEVEL)
    local baseXP = tonumber(b.xp) or 10000
    local baseXPHard = tonumber(b.xpHard) or math.floor(baseXP * 1.25)
    local stepXP = 1500
    return {
        level = lv,
        xp = baseXP + over * stepXP + over * (over - 1) * 125,
        xpHard = baseXPHard + over * math.floor(stepXP * 1.25) + over * (over - 1) * 150,
        alcoholMax = (tonumber(b.alcoholMax) or 100) + over * 5,
        handLimit = tonumber(b.handLimit) or 5,
        lives = (tonumber(b.lives) or 3) + math.floor(over / 10),
        soulCapacity = (tonumber(b.soulCapacity) or 5) + math.floor(over / 5),
        soulVariety = tonumber(b.soulVariety) or 3,
        trickCount = tonumber(b.trickCount) or 3,
    }
end

function P.normalizeExtendOpts(opts)
    if type(opts) ~= "table" then return nil, "extend expects a table" end
    local maxLevel = opts.maxLevel
    if maxLevel ~= nil then
        if not isInt(maxLevel) or maxLevel < VANILLA_MAX_PLAYER_LEVEL then
            return nil, "maxLevel must be an integer >= " .. VANILLA_MAX_PLAYER_LEVEL
        end
    end
    local xpCap = opts.xpCap
    if xpCap ~= nil then
        if not isInt(xpCap) or xpCap < 0 then
            return nil, "xpCap must be a non-negative integer"
        end
    end
    if maxLevel == nil and xpCap == nil and opts.levels == nil and opts.curve == nil then
        return nil, "extend requires maxLevel, xpCap, levels, or curve"
    end
    if opts.curve ~= nil and type(opts.curve) ~= "function" then
        return nil, "curve must be a function(level) -> table"
    end
    if opts.levels ~= nil and type(opts.levels) ~= "table" then
        return nil, "levels must be a table mapping level -> row"
    end
    return {
        maxLevel = maxLevel,
        xpCap = xpCap,
        levels = opts.levels,
        curve = opts.curve,
    }
end

function P.normalizeStoryExtendOpts(opts)
    if type(opts) ~= "table" then return nil, "extendStory expects a table" end
    local maxStory = opts.maxStoryLevel
    if not isInt(maxStory) or maxStory < VANILLA_MAX_STORY_LEVEL then
        return nil, "maxStoryLevel must be an integer >= " .. VANILLA_MAX_STORY_LEVEL
    end
    if opts.levels ~= nil and type(opts.levels) ~= "table" then
        return nil, "levels must be a table"
    end
    return {
        maxStoryLevel = maxStory,
        levels = opts.levels or {},
    }
end

function P.computeLevelForXP(xp, currentMax, rowLookup)
    local lv = 1
    for i = 2, currentMax do
        local row = rowLookup(i)
        if row and type(row.xp) == "number" and xp >= row.xp then
            lv = i
        elseif row and type(row.xp) == "number" and xp < row.xp then
            break
        end
    end
    return lv
end

M.pure = P

---------------------------------------------------------------------------------------------------
-- shared state
---------------------------------------------------------------------------------------------------
local S = {
    extEntries = {},       -- list of active character level / xp extensions
    storyEntries = {},     -- list of active story level extensions
    hooksInstalled = false,
    nextSeq = 0,
}

local function valid(o)
    if o == nil then return false end
    local ok, v = pcall(function() return o:IsValid() end)
    return ok and v == true
end

local function progress()
    local f = rawget(_G, "FindFirstOf")
    if type(f) ~= "function" then return nil end
    local ok, pp = pcall(f, PATHS.progressClass)
    return (ok and valid(pp)) and pp or nil
end

local function effectiveMaxPlayerLevel()
    local best = VANILLA_MAX_PLAYER_LEVEL
    for _, e in ipairs(S.extEntries) do
        if e.active and e.alive() and e.maxLevel and e.maxLevel > best then
            best = e.maxLevel
        end
    end
    return best
end

local function effectiveXPCap()
    local best = nil
    for _, e in ipairs(S.extEntries) do
        if e.active and e.alive() and e.xpCap then
            if not best or e.xpCap > best then best = e.xpCap end
        end
    end
    return best
end

local function effectiveMaxStoryLevel()
    local best = VANILLA_MAX_STORY_LEVEL
    for _, e in ipairs(S.storyEntries) do
        if e.active and e.alive() and e.maxStoryLevel and e.maxStoryLevel > best then
            best = e.maxStoryLevel
        end
    end
    return best
end

local function resolveExtendedRow(lv)
    if lv <= VANILLA_MAX_PLAYER_LEVEL then return nil end
    local maxLv = effectiveMaxPlayerLevel()
    if lv > maxLv then return nil end
    -- Latest active registration with an explicit row or curve wins; otherwise defaultCurveRow.
    for i = #S.extEntries, 1, -1 do
        local e = S.extEntries[i]
        if e.active and e.alive() then
            if e.levels and type(e.levels[lv]) == "table" then
                local r = {}
                for k, v in pairs(e.levels[lv]) do r[k] = v end
                r.level = lv
                return r
            end
            if e.curve then
                local ok, r = pcall(e.curve, lv)
                if ok and type(r) == "table" then
                    r.level = lv
                    return r
                end
            end
        end
    end
    return P.defaultCurveRow(lv)
end

local function applyLevelStats(pp, lv)
    if not valid(pp) then return end
    local row = resolveExtendedRow(lv)
    if not row then return end
    if type(row.alcoholMax) == "number" then
        pcall(function() pp:SetAlcoholMax(math.floor(row.alcoholMax)) end)
    end
    if type(row.lives) == "number" then
        pcall(function() pp.CurrentMaxLP = math.floor(row.lives) end)
    end
    if type(row.soulCapacity) == "number" then
        pcall(function() pp.CurrentSoulCapacity = math.floor(row.soulCapacity) end)
    end
end

local function ensureHooks()
    if S.hooksInstalled then return true end
    local reg = rawget(_G, "RegisterHook")
    if type(reg) ~= "function" then return false end
    S.hooksInstalled = true

    pcall(reg, PATHS.getMaxPlayerLevel, function(self, ctx)
        local maxLv = effectiveMaxPlayerLevel()
        if maxLv > VANILLA_MAX_PLAYER_LEVEL and ctx and type(ctx.setReturn) == "function" then
            pcall(function() ctx:setReturn(maxLv) end)
        end
    end)

    pcall(reg, PATHS.setPlayerLevel, function(self, valParam)
        local pp = self and self.get and self:get() or self
        local val = tonumber(valParam and valParam.get and valParam:get() or valParam)
        local maxLv = effectiveMaxPlayerLevel()
        if valid(pp) and val and val > VANILLA_MAX_PLAYER_LEVEL and val <= maxLv then
            local target = math.floor(val)
            pcall(function() pp.CurrentPlayerLevel = target end)
            applyLevelStats(pp, target)
        end
    end)

    pcall(reg, PATHS.addPlayerLevel, function(self, deltaParam)
        local pp = self and self.get and self:get() or self
        local delta = tonumber(deltaParam and deltaParam.get and deltaParam:get() or deltaParam)
        local maxLv = effectiveMaxPlayerLevel()
        if valid(pp) and delta and maxLv > VANILLA_MAX_PLAYER_LEVEL then
            local ok, cur = pcall(function() return pp.CurrentPlayerLevel end)
            if ok and type(cur) == "number" then
                local target = math.max(1, math.min(maxLv, cur + math.floor(delta)))
                if target > VANILLA_MAX_PLAYER_LEVEL then
                    pcall(function() pp.CurrentPlayerLevel = target end)
                    applyLevelStats(pp, target)
                end
            end
        end
    end)

    pcall(reg, PATHS.addBattleXP, function(self)
        local pp = self and self.get and self:get() or self
        if not valid(pp) then return end
        local cap = effectiveXPCap()
        local maxLv = effectiveMaxPlayerLevel()
        if not cap and maxLv <= VANILLA_MAX_PLAYER_LEVEL then return end
        local okX, xp = pcall(function() return pp.CurrentTotalXP end)
        if not okX or type(xp) ~= "number" then return end
        if cap and xp > cap then
            xp = cap
            pcall(function() pp.CurrentTotalXP = xp end)
        end
        if maxLv > VANILLA_MAX_PLAYER_LEVEL then
            local targetLv = P.computeLevelForXP(xp, maxLv, resolveExtendedRow)
            local okL, curLv = pcall(function() return pp.CurrentPlayerLevel end)
            if okL and type(curLv) == "number" and targetLv > curLv then
                pcall(function() pp.CurrentPlayerLevel = targetLv end)
                applyLevelStats(pp, targetLv)
            end
        end
    end)

    pcall(reg, PATHS.getMaxGameLevel, function(self, ctx)
        local maxStory = effectiveMaxStoryLevel()
        if maxStory > VANILLA_MAX_STORY_LEVEL and ctx and type(ctx.setReturn) == "function" then
            pcall(function() ctx:setReturn(maxStory) end)
        end
    end)

    pcall(reg, PATHS.setCurrentGameLevel, function(self, valParam)
        local pp = self and self.get and self:get() or self
        local val = tonumber(valParam and valParam.get and valParam:get() or valParam)
        local maxStory = effectiveMaxStoryLevel()
        if valid(pp) and val and val > VANILLA_MAX_STORY_LEVEL and val <= maxStory then
            pcall(function() pp.CurrentGameLevel = math.floor(val) end)
        end
    end)

    pcall(reg, PATHS.getGameLevelData, function(self, lvParam, ctx)
        local pp = self and self.get and self:get() or self
        local lv = tonumber(lvParam and lvParam.get and lvParam:get() or lvParam)
        local maxStory = effectiveMaxStoryLevel()
        if valid(pp) and lv and lv > VANILLA_MAX_STORY_LEVEL and lv <= maxStory
            and ctx and type(ctx.getReturn) == "function" and type(ctx.setReturn) == "function" then
            local okR, ret = pcall(function() return ctx:getReturn() end)
            if okR and ret == nil then
                local okF, fallback = pcall(function() return pp:GetGameLevelData(VANILLA_MAX_STORY_LEVEL) end)
                if okF and valid(fallback) then
                    pcall(function() ctx:setReturn(fallback) end)
                end
            end
        end
    end)

    return true
end

---------------------------------------------------------------------------------------------------
-- per-mod facade
---------------------------------------------------------------------------------------------------
function M.forMod(m, api, Mod)
    local id = m.id
    local alive = function() return m.enabled ~= false end

    local levels = {}
    local player = {}

    function levels.extend(opts)
        if not alive() then return false, "mod is disabled" end
        local clean, err = P.normalizeExtendOpts(opts)
        if not clean then return false, err end
        S.nextSeq = S.nextSeq + 1
        local rec = {
            seq = S.nextSeq,
            modId = id,
            alive = alive,
            active = true,
            maxLevel = clean.maxLevel,
            xpCap = clean.xpCap,
            levels = clean.levels,
            curve = clean.curve,
        }
        S.extEntries[#S.extEntries + 1] = rec
        ensureHooks()

        local handle = { active = true }
        function handle:off()
            if not self.active then return false end
            self.active, rec.active = false, false
            for i = #S.extEntries, 1, -1 do
                if S.extEntries[i] == rec then table.remove(S.extEntries, i); break end
            end
            return true
        end
        function handle:isActive() return self.active end
        ownership.defer(m, "level extension", function()
            if handle.active then return handle:off() end
        end)
        return true, handle
    end

    function levels.setMaxLevel(maxLevel, curveOrTable)
        local opts = { maxLevel = maxLevel }
        if type(curveOrTable) == "function" then
            opts.curve = curveOrTable
        elseif type(curveOrTable) == "table" then
            opts.levels = curveOrTable
        end
        return levels.extend(opts)
    end

    function levels.setXPCap(cap)
        return levels.extend({ xpCap = cap })
    end

    function levels.getExtended(lv)
        if not isInt(lv) or lv <= VANILLA_MAX_PLAYER_LEVEL then return nil end
        return resolveExtendedRow(lv)
    end

    function levels.extendStory(opts)
        if not alive() then return false, "mod is disabled" end
        local clean, err = P.normalizeStoryExtendOpts(opts)
        if not clean then return false, err end
        S.nextSeq = S.nextSeq + 1
        local rec = {
            seq = S.nextSeq,
            modId = id,
            alive = alive,
            active = true,
            maxStoryLevel = clean.maxStoryLevel,
            levels = clean.levels,
        }
        S.storyEntries[#S.storyEntries + 1] = rec
        ensureHooks()

        local handle = { active = true }
        function handle:off()
            if not self.active then return false end
            self.active, rec.active = false, false
            for i = #S.storyEntries, 1, -1 do
                if S.storyEntries[i] == rec then table.remove(S.storyEntries, i); break end
            end
            return true
        end
        function handle:isActive() return self.active end
        ownership.defer(m, "story level extension", function()
            if handle.active then return handle:off() end
        end)
        return true, handle
    end

    function levels.getStoryLevel()
        local pp = progress()
        if not pp then return nil end
        local ok, v = pcall(function() return pp:GetCurrentGameLevel() end)
        if ok and type(v) == "number" then return v end
        local okP, vp = pcall(function() return pp.CurrentGameLevel end)
        return (okP and type(vp) == "number") and vp or nil
    end

    function levels.setStoryLevel(lv)
        if not alive() then return false, "mod is disabled" end
        if not isInt(lv) or lv < 1 then return false, "story level must be a positive integer" end
        local maxStory = effectiveMaxStoryLevel()
        if lv > maxStory then
            return false, "story level " .. lv .. " exceeds max story level " .. maxStory
        end
        local pp = progress()
        if not pp then return false, "game not ready" end
        local ok, err = pcall(function()
            pp:SetCurrentGameLevel(lv)
            if lv > VANILLA_MAX_STORY_LEVEL then
                pp.CurrentGameLevel = lv
            end
        end)
        return ok, (not ok) and tostring(err) or nil
    end

    function levels.getMaxStoryLevel()
        local pp = progress()
        if pp then
            local ok, v = pcall(function() return pp:GetMaxGameLevel() end)
            if ok and type(v) == "number" then
                return math.max(v, effectiveMaxStoryLevel())
            end
        end
        return effectiveMaxStoryLevel()
    end

    ---------------- player level / xp / story helpers
    function player.getLevel()
        local pp = progress()
        if not pp then return nil end
        local ok, v = pcall(function() return pp:GetPlayerLevel() end)
        if ok and type(v) == "number" then return v end
        local okP, vp = pcall(function() return pp.CurrentPlayerLevel end)
        return (okP and type(vp) == "number") and vp or nil
    end

    function player.getMaxLevel()
        local pp = progress()
        if pp then
            local ok, v = pcall(function() return pp:GetMaxPlayerLevel() end)
            if ok and type(v) == "number" then
                return math.max(v, effectiveMaxPlayerLevel())
            end
        end
        return effectiveMaxPlayerLevel()
    end

    function player.setLevel(lv)
        if not alive() then return false, "mod is disabled" end
        if not isInt(lv) or lv < 1 then return false, "level must be a positive integer" end
        local maxLv = effectiveMaxPlayerLevel()
        if lv > maxLv then
            return false, "level " .. lv .. " exceeds max player level " .. maxLv
        end
        local pp = progress()
        if not pp then return false, "game not ready" end
        local ok, err = pcall(function()
            pp:SetPlayerLevel(lv)
            if lv > VANILLA_MAX_PLAYER_LEVEL then
                pp.CurrentPlayerLevel = lv
                applyLevelStats(pp, lv)
            end
        end)
        return ok, (not ok) and tostring(err) or nil
    end

    function player.addLevel(delta)
        if not alive() then return false, "mod is disabled" end
        if not isInt(delta) then return false, "addLevel expects an integer" end
        local cur = player.getLevel()
        if not cur then return false, "game not ready" end
        local target = math.max(1, math.min(effectiveMaxPlayerLevel(), cur + delta))
        return player.setLevel(target)
    end

    function player.getXP()
        local pp = progress()
        if not pp then return nil end
        local ok, v = pcall(function() return pp:GetTotalXP() end)
        if ok and type(v) == "number" then return v end
        local okP, vp = pcall(function() return pp.CurrentTotalXP end)
        return (okP and type(vp) == "number") and vp or nil
    end

    function player.getXPCap()
        return effectiveXPCap()
    end

    function player.setXP(xp)
        if not alive() then return false, "mod is disabled" end
        if not isInt(xp) or xp < 0 then return false, "xp must be a non-negative integer" end
        local cap = effectiveXPCap()
        if cap and xp > cap then xp = cap end
        local pp = progress()
        if not pp then return false, "game not ready" end
        local ok, err = pcall(function()
            pp.CurrentTotalXP = xp
            local maxLv = effectiveMaxPlayerLevel()
            if maxLv > VANILLA_MAX_PLAYER_LEVEL then
                local lv = P.computeLevelForXP(xp, maxLv, resolveExtendedRow)
                local cur = pp.CurrentPlayerLevel or 1
                if lv > cur then
                    pp.CurrentPlayerLevel = lv
                    applyLevelStats(pp, lv)
                end
            end
        end)
        return ok, (not ok) and tostring(err) or nil
    end

    function player.addXP(delta)
        if not alive() then return false, "mod is disabled" end
        if not isInt(delta) then return false, "addXP expects an integer" end
        local cur = player.getXP()
        if cur == nil then return false, "game not ready" end
        return player.setXP(math.max(0, cur + delta))
    end

    player.getStoryLevel = levels.getStoryLevel
    player.setStoryLevel = levels.setStoryLevel
    player.getMaxStoryLevel = levels.getMaxStoryLevel

    return { levels = levels, player = player }
end

function M._reset()
    S.extEntries = {}
    S.storyEntries = {}
    S.hooksInstalled = false
    S.nextSeq = 0
end

return M
