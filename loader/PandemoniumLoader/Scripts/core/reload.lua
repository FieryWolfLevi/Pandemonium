-- core.reload: pre-activation validation and irreversible-change detection for Ctrl+R hot reload.
local json = require("core.json")
local manifestMod = require("core.manifest")
local paksMod = require("core.paks")
local semver = require("core.semver")

local M = {}

local MAX_JSON_DEPTH = 4
local MAX_JSON_FILES = 200

local function cleanupFailureDetail(prev)
    local detail = prev and (prev.cleanupFailureMessage or prev.error) or nil
    if detail == nil or tostring(detail) == "" then return "" end
    return ": " .. tostring(detail)
end

local function setsEqual(a, b)
    for k in pairs(a or {}) do if not (b and b[k]) then return false end end
    for k in pairs(b or {}) do if not (a and a[k]) then return false end end
    return true
end

local function desiredPakSet(enabled, manifestError, pakEntries)
    local set = {}
    if enabled and not manifestError then
        for _, e in ipairs(pakEntries or {}) do
            set[e.dst] = e.size or true
        end
    end
    return set
end

local function pakSetsMatch(a, b)
    if not setsEqual(a, b) then return false end
    for k, v in pairs(a or {}) do
        if b[k] ~= v then return false end
    end
    return true
end

local function validateJsonTree(fs, dir, depth, state, errors, id, cooperate)
    if depth > MAX_JSON_DEPTH or state.count >= MAX_JSON_FILES then return end
    local files = fs.listFiles and fs.listFiles(dir)
    if type(files) == "table" then
        for _, name in ipairs(files) do
            if cooperate then cooperate() end
            state.count = state.count + 1
            if state.count > MAX_JSON_FILES then return end
            local lower = name:lower()
            if lower:sub(-5) == ".json" and not (depth == 0 and (name == "config.json" or name == "data.json" or name == "mod.json")) then
                local path = dir .. name
                local text, rerr = fs.read(path)
                if not text then
                    errors[#errors + 1] = { id = id, kind = "json", message = "cannot read " .. name .. ": " .. tostring(rerr) }
                else
                    local data, jerr = json.decode(text)
                    if data == nil then
                        errors[#errors + 1] = { id = id, kind = "json", message = name .. ": " .. tostring(jerr or "invalid JSON") }
                    end
                end
            end
        end
    end
    local dirs = fs.listDirs and fs.listDirs(dir)
    if type(dirs) == "table" then
        for _, sub in ipairs(dirs) do
            if cooperate then cooperate() end
            if sub:sub(1, 1) ~= "." and sub:sub(1, 1) ~= "_" then
                validateJsonTree(fs, dir .. sub .. "/", depth + 1, state, errors, id, cooperate)
            end
        end
    end
end

local function validatePreScannedJson(fs, dir, relFiles, errors, id, cooperate)
    local count = 0
    for _, rel in ipairs(relFiles) do
        if cooperate then cooperate() end
        count = count + 1
        if count > MAX_JSON_FILES then return end
        local lower = rel:lower()
        local _, slashes = rel:gsub("/", "/")
        if slashes <= MAX_JSON_DEPTH and lower:sub(-5) == ".json" then
            local skip = false
            if slashes == 0 and (rel == "config.json" or rel == "data.json" or rel == "mod.json") then
                skip = true
            else
                for seg in rel:gmatch("([^/]+)/") do
                    if seg:sub(1, 1) == "." or seg:sub(1, 1) == "_" then skip = true; break end
                end
            end
            if not skip then
                local path = dir .. rel
                local text, rerr = fs.read(path)
                if not text then
                    errors[#errors + 1] = { id = id, kind = "json", message = "cannot read " .. rel .. ": " .. tostring(rerr) }
                else
                    local data, jerr = json.decode(text)
                    if data == nil then
                        errors[#errors + 1] = { id = id, kind = "json", message = rel .. ": " .. tostring(jerr or "invalid JSON") }
                    end
                end
            end
        end
    end
end

-- Validates candidate mods on disk before any live teardown occurs.
-- Returns { ok = bool, status = "ok"|"validation_failed"|"restart_required",
--           restartRequired = bool, reason = string|nil, errors = {}, irreversible = {}, candidates = {} }
function M.validate(opts)
    local fs = opts.fs
    local modsRoot = opts.modsRoot
    local pakDir = opts.pakDir
    local state = opts.state
    local currentMods = opts.currentMods or {}
    local bootPaks = opts.bootPaks or {}
    local apiVersion = opts.apiVersion
    local cooperate = type(opts.cooperate) == "function" and opts.cooperate or nil

    local validationErrors = {}
    local irreversible = {}
    local candidates = {}

    local ids = {}
    local preScannedJson = nil -- id -> sorted array of mod-relative .json paths
    local nativeScan = type(fs.scanReloadFiles) == "function" and fs.scanReloadFiles(modsRoot, "") or nil
    if type(nativeScan) == "table" then
        local seen = {}
        preScannedJson = {}
        for rel in pairs(nativeScan) do
            local modId, inner = rel:match("^([^/]+)/(.+)$")
            if modId and modId:sub(1, 1) ~= "_" and modId:sub(1, 1) ~= "." then
                if not seen[modId] then
                    seen[modId] = true
                    ids[#ids + 1] = modId
                end
                local list = preScannedJson[modId]
                if not list then list = {}; preScannedJson[modId] = list end
                list[#list + 1] = inner
            end
        end
        for id in pairs(currentMods) do
            if not seen[id] and id:sub(1, 1) ~= "_" and id:sub(1, 1) ~= "." then
                if type(fs.dirExists) == "function" and fs.dirExists(modsRoot .. id) == true then
                    seen[id] = true
                    ids[#ids + 1] = id
                    preScannedJson[id] = {}
                end
            end
        end
        if state and type(state.order) == "table" then
            for _, id in ipairs(state.order) do
                if not seen[id] and id:sub(1, 1) ~= "_" and id:sub(1, 1) ~= "."
                    and fs.exists(modsRoot .. id .. "/mod.json") then
                    seen[id] = true
                    ids[#ids + 1] = id
                    preScannedJson[id] = {}
                end
            end
        end
        table.sort(ids)
        for _, list in pairs(preScannedJson) do table.sort(list) end
        if type(fs.cacheLiveDirs) == "function" then
            fs.cacheLiveDirs(modsRoot, ids)
        end
    else
        local dirs = fs.listDirs and fs.listDirs(modsRoot)
        if type(dirs) == "table" then
            for _, d in ipairs(dirs) do
                if d:sub(1, 1) ~= "_" and d:sub(1, 1) ~= "." then ids[#ids + 1] = d end
            end
        elseif state and type(state.order) == "table" then
            for _, id in ipairs(state.order) do
                if fs.exists(modsRoot .. id .. "/mod.json") then ids[#ids + 1] = id end
            end
        end
        table.sort(ids)
    end

    local idSet = {}
    for _, id in ipairs(ids) do
        if cooperate then cooperate() end
        idSet[id] = true
        local dir = modsRoot .. id .. "/"
        local prev = currentMods[id]
        local enabled = true
        if state and state.enabled and state.enabled[id] ~= nil then
            enabled = state.enabled[id]
        elseif prev then
            enabled = prev.enabled ~= false
        end

        local c = { id = id, dir = dir, enabled = enabled }
        local text, rerr = fs.read(dir .. "mod.json")
        if not text then
            c.manifestError = "mod.json not found"
            if enabled or (prev and not prev.manifestError) then
                validationErrors[#validationErrors + 1] = {
                    id = id, kind = "manifest",
                    message = "mod '" .. id .. "': mod.json not found (" .. tostring(rerr or "missing") .. ")",
                }
            end
        else
            c.manifestText = text
            local mf, merr = manifestMod.parse(text, id)
            if not mf then
                c.manifestError = merr
                if enabled or (prev and not prev.manifestError) then
                    validationErrors[#validationErrors + 1] = {
                        id = id, kind = "manifest",
                        message = "mod '" .. id .. "' invalid mod.json: " .. tostring(merr),
                    }
                end
            else
                c.manifest = mf
                c.loadStage = mf.loadStage or "ready"
                c.dependencies = mf.dependencies or {}
                c.loadAfter = mf.loadAfter or {}
                c.api = mf.api
                c.luaFile = mf.lua
                if not c.luaFile and fs.exists(dir .. "main.lua") then c.luaFile = "main.lua" end
                if c.luaFile and not fs.exists(dir .. c.luaFile) then
                    if enabled then
                        validationErrors[#validationErrors + 1] = {
                            id = id, kind = "missing_lua",
                            message = "mod '" .. id .. "': lua file '" .. tostring(c.luaFile) .. "' not found",
                        }
                    end
                    c.luaFile = nil
                end
                if mf.paks ~= false then
                    c.pakEntries = paksMod.expected(fs, dir, id)
                else
                    c.pakEntries = {}
                end
            end
        end

        -- Check irreversible conditions on existing mod state
        if prev then
            local function sameNativeList(a, b)
                a = type(a) == "table" and a or {}
                b = type(b) == "table" and b or {}
                if #a ~= #b then return false end
                for i = 1, #a do if a[i] ~= b[i] then return false end end
                return true
            end
            if prev.nativeRestart then
                irreversible[#irreversible + 1] = {
                    id = id, kind = "native_entry",
                    message = "mod '" .. id .. "' native plugin enablement changed; restart required (no live unload/reload)",
                }
            end
            local prevNative = prev.native
            local nextNative = c.manifest and c.manifest.nativeEntry
            local nativeChanged = false
            if (prevNative == nil) ~= (nextNative == nil) then
                nativeChanged = true
            elseif prevNative and nextNative then
                if prevNative.path ~= nextNative.path or prevNative.sha256 ~= nextNative.sha256
                    or prevNative.role ~= nextNative.role or prevNative.architecture ~= nextNative.architecture
                    or not sameNativeList(prevNative.settings, nextNative.settings)
                    or tostring(prevNative.gameBuildSha256 or "") ~= tostring(nextNative.gameBuildSha256 or "") then
                    nativeChanged = true
                end
            end
            if nativeChanged then
                irreversible[#irreversible + 1] = {
                    id = id, kind = "native_entry",
                    message = "mod '" .. id .. "' nativeEntry metadata changed; restart required (no live unload/reload)",
                }
            end
            if prev.cleanupFailed then
                irreversible[#irreversible + 1] = {
                    id = id, kind = "cleanup_failed",
                    message = "mod '" .. id .. "' had a previous cleanup failure"
                        .. cleanupFailureDetail(prev) .. "; restart required",
                }
            end
            if prev.reloadBlocked then
                irreversible[#irreversible + 1] = {
                    id = id, kind = "irreversible_state",
                    message = "mod '" .. id .. "' registered irreversible state: " .. tostring(prev.reloadBlocked),
                }
            end
        end

        -- Pak changes cannot be hot-reloaded
        local prevPaks = bootPaks[id] or {}
        local nextPaks = desiredPakSet(enabled, c.manifestError, c.pakEntries)
        if not pakSetsMatch(prevPaks, nextPaks) then
            irreversible[#irreversible + 1] = {
                id = id, kind = "pak_changed",
                message = "mod '" .. id .. "' pak files changed; restart required",
            }
        end

        -- Early-stage mod changes cannot be hot-reloaded
        local prevEarly = (prev and prev.enabled and not prev.manifestError and (prev.loadStage or "ready") == "early") == true
        local nextEarly = (enabled and not c.manifestError and (c.loadStage or "ready") == "early") == true
        if prevEarly ~= nextEarly then
            irreversible[#irreversible + 1] = {
                id = id, kind = "early_stage",
                message = "early-stage mod '" .. id .. "' was added, removed, or toggled; restart required",
            }
        elseif prevEarly and nextEarly then
            local luaText = c.luaFile and fs.read(dir .. c.luaFile) or nil
            if c.manifestText ~= prev.manifestText or luaText ~= prev.luaText or c.luaFile ~= prev.luaFile then
                irreversible[#irreversible + 1] = {
                    id = id, kind = "early_stage",
                    message = "early-stage mod '" .. id .. "' changed on disk; restart required",
                }
            end
        end

        -- Lua syntax + JSON data validation for enabled ready-stage mods
        if enabled and not c.manifestError then
            if apiVersion and c.api and not semver.satisfies(apiVersion, c.api) then
                validationErrors[#validationErrors + 1] = {
                    id = id, kind = "compat",
                    message = string.format("mod '%s' needs mod API %s, loader has %s", id, tostring(c.api), tostring(apiVersion)),
                }
            end
            if c.luaFile then
                local src, lerr = fs.read(dir .. c.luaFile)
                if not src then
                    validationErrors[#validationErrors + 1] = {
                        id = id, kind = "read_error",
                        message = "mod '" .. id .. "': cannot read " .. c.luaFile .. ": " .. tostring(lerr),
                    }
                else
                    c.luaText = src
                    local chunk, cerr = load(src, "@" .. dir .. c.luaFile, "t", {})
                    if not chunk then
                        validationErrors[#validationErrors + 1] = {
                            id = id, kind = "syntax",
                            message = "mod '" .. id .. "' syntax error: " .. tostring(cerr),
                        }
                    end
                end
            end
            if preScannedJson ~= nil then
                validatePreScannedJson(fs, dir, preScannedJson[id] or {}, validationErrors, id, cooperate)
            else
                validateJsonTree(fs, dir, 0, { count = 0 }, validationErrors, id, cooperate)
            end
        end

        candidates[id] = c
    end

    -- Removed mods that were early-stage, had boot paks, or had failed cleanup
    for id, prev in pairs(currentMods) do
        if cooperate then cooperate() end
        if not idSet[id] then
            if prev.cleanupFailed then
                irreversible[#irreversible + 1] = {
                    id = id, kind = "cleanup_failed",
                    message = "removed mod '" .. id .. "' had a cleanup failure"
                        .. cleanupFailureDetail(prev) .. "; restart required",
                }
            end
            if prev.enabled and (prev.loadStage or "ready") == "early" then
                irreversible[#irreversible + 1] = {
                    id = id, kind = "early_stage",
                    message = "early-stage mod '" .. id .. "' was removed; restart required",
                }
            end
            if next(bootPaks[id] or {}) ~= nil then
                irreversible[#irreversible + 1] = {
                    id = id, kind = "pak_changed",
                    message = "mod '" .. id .. "' with mounted paks was removed; restart required",
                }
            end
        end
    end

    -- Case-insensitive mod id collision check
    local seenLower = {}
    for _, id in ipairs(ids) do
        if cooperate then cooperate() end
        local low = id:lower()
        local firstId = seenLower[low]
        if firstId then
            validationErrors[#validationErrors + 1] = {
                id = id, kind = "collision",
                message = string.format("mod '%s': id collides (case-insensitive) with '%s'", id, firstId),
            }
        else
            seenLower[low] = id
        end
    end

    -- Dependency validation (missing, disabled, stage mismatch, cycles)
    local visitState = {}
    local function checkDeps(id)
        if cooperate then cooperate() end
        local st = visitState[id]
        if st == "visiting" then
            validationErrors[#validationErrors + 1] = {
                id = id, kind = "dependency",
                message = "mod '" .. id .. "': circular dependency",
            }
            return
        elseif st == "done" then
            return
        end
        visitState[id] = "visiting"
        local c = candidates[id]
        if c and c.enabled and not c.manifestError then
            for _, depId in ipairs(c.dependencies or {}) do
                local d = candidates[depId]
                if not d then
                    validationErrors[#validationErrors + 1] = {
                        id = id, kind = "dependency",
                        message = "mod '" .. id .. "': missing dependency '" .. depId .. "'",
                    }
                elseif d.manifestError then
                    validationErrors[#validationErrors + 1] = {
                        id = id, kind = "dependency",
                        message = "mod '" .. id .. "': dependency '" .. depId .. "' has invalid mod.json",
                    }
                elseif not d.enabled then
                    validationErrors[#validationErrors + 1] = {
                        id = id, kind = "dependency",
                        message = "mod '" .. id .. "': dependency '" .. depId .. "' is disabled",
                    }
                elseif (c.loadStage or "ready") == "early" and (d.loadStage or "ready") ~= "early" then
                    validationErrors[#validationErrors + 1] = {
                        id = id, kind = "dependency",
                        message = "early-stage mod '" .. id .. "' cannot depend on ready-stage mod '" .. depId .. "'",
                    }
                else
                    checkDeps(depId)
                end
            end
            for _, afterId in ipairs(c.loadAfter or {}) do
                local d = candidates[afterId]
                if d and not d.manifestError and d.enabled then
                    if (c.loadStage or "ready") == "early" and (d.loadStage or "ready") ~= "early" then
                        validationErrors[#validationErrors + 1] = {
                            id = id, kind = "dependency",
                            message = "early-stage mod '" .. id .. "' cannot loadAfter ready-stage mod '" .. afterId .. "'",
                        }
                    else
                        checkDeps(afterId)
                    end
                end
            end
        end
        visitState[id] = "done"
    end
    for _, id in ipairs(ids) do checkDeps(id) end

    if #irreversible > 0 then
        local msgs = {}
        for _, item in ipairs(irreversible) do msgs[#msgs + 1] = item.message end
        return {
            ok = false,
            status = "restart_required",
            restartRequired = true,
            reason = table.concat(msgs, "; "),
            errors = irreversible,
            candidates = candidates,
        }
    end

    if #validationErrors > 0 then
        local msgs = {}
        for _, item in ipairs(validationErrors) do msgs[#msgs + 1] = item.message end
        return {
            ok = false,
            status = "validation_failed",
            restartRequired = false,
            reason = table.concat(msgs, "; "),
            errors = validationErrors,
            candidates = candidates,
        }
    end

    return {
        ok = true,
        status = "ok",
        restartRequired = false,
        errors = {},
        candidates = candidates,
    }
end

return M
