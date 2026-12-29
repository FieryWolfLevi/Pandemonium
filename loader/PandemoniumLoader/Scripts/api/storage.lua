-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.storage: Mod.storage, versioned persistent mod storage with saveNamespace isolation and
-- schema migration hooks.
local json = require("core.json")
local log = require("core.log")
local ownership = require("core.ownership")
local loaderPaths = require("core.paths")
local defaultFs = require("core.fs")

local S = {}

local NAME_PATTERN = "^[%w_.-]+$"

local function copy(v)
    if type(v) ~= "table" then return v end
    local o = {}
    for k, x in pairs(v) do o[k] = copy(x) end
    return o
end

local function isValidIdent(s)
    if type(s) ~= "string" or s == "" or #s > 64 then return false end
    if s == "." or s == ".." then return false end
    return s:match(NAME_PATTERN) ~= nil
end

local function slash(p)
    p = tostring(p):gsub("\\", "/")
    if p:sub(-1) ~= "/" then p = p .. "/" end
    return p
end

local function resolveStorageRoot(m, api)
    if type(api) == "table" and type(api.storageRoot) == "string" and api.storageRoot ~= "" then
        return slash(api.storageRoot)
    end
    local pStorage = loaderPaths.get("storage")
    if type(pStorage) == "string" and pStorage ~= "" then
        return slash(pStorage)
    end
    local pConfig = loaderPaths.get("config")
    if type(pConfig) == "string" and pConfig ~= "" then
        return slash(pConfig) .. "storage/"
    end
    return slash(m.dir or ".") .. ".storage/"
end

local function removeFile(fs, path)
    if type(fs.remove) == "function" then
        return fs.remove(path)
    end
    local ok, err = os.remove(path)
    if not ok then return nil, err end
    return true
end

function S.forMod(m, api, _Mod)
    local modId = m.id
    local fs = (type(api) == "table" and api.fs) or defaultFs
    local ns = (type(m.saveNamespace) == "string" and m.saveNamespace ~= "") and m.saveNamespace or modId
    local root = resolveStorageRoot(m, api)
    local nsDir = root .. ns .. "/"
    local openStores = {}
    local t = {}
    local activation = type(m) == "table" and m.activation or nil

    local function inactiveReason()
        if type(m) ~= "table" then return "mod is not active" end
        return ownership.inactiveReason(m, activation)
    end

    local function inactive() return inactiveReason() ~= nil end

    -- Only a retired activation is stale for save/reload/close; historical bare
    -- records with m.enabled=false keep their flush/retry and close behavior.
    local function staleReason()
        if type(m) ~= "table" then return "mod is not active" end
        local act = activation
        if act == nil then act = m.activation end
        if type(act) == "table" and not ownership.isLive(m, act) then
            return "mod '" .. tostring(modId) .. "' is not active"
        end
        return nil
    end

    local function logWarn(fmt, ...) log.modWarn(modId, "[storage] " .. fmt, ...) end

    function t.namespace()
        return ns
    end

    function t.list()
        local files = fs.listFiles and fs.listFiles(nsDir)
        if type(files) ~= "table" then return {} end
        local out = {}
        for _, name in ipairs(files) do
            local base = name:match("^(.+)%.json$")
            if base and isValidIdent(base) then
                out[#out + 1] = base
            end
        end
        table.sort(out)
        return out
    end

    function t.delete(name)
        local why = inactiveReason()
        if why then return nil, why end
        name = name == nil and "default" or name
        if not isValidIdent(name) then
            return nil, "delete: invalid store name '" .. tostring(name) .. "'"
        end
        local path = nsDir .. name .. ".json"
        local entry = openStores[name]
        if entry then
            local closeOk = entry.store:close()
            if not closeOk then entry.discard() end
            if openStores[name] == entry then openStores[name] = nil end
        end
        if type(fs.exists) == "function" and not fs.exists(path) then
            return true
        end
        local ok, err = removeFile(fs, path)
        if not ok then return nil, "delete: " .. tostring(err) end
        return true
    end

    function t.open(opts)
        local why = inactiveReason()
        if why then return nil, why end
        if type(opts) == "string" then
            opts = { name = opts }
        elseif opts == nil then
            opts = {}
        elseif type(opts) ~= "table" then
            return nil, "open: options table or store name expected"
        end

        local name = opts.name == nil and "default" or opts.name
        if not isValidIdent(name) then
            return nil, "open: name must be 1..64 safe characters (got '" .. tostring(name) .. "')"
        end
        if opts.namespace ~= nil and opts.namespace ~= ns then
            return nil, "open: saveNamespace mismatch (expected '" .. ns .. "', got '" .. tostring(opts.namespace) .. "')"
        end

        local targetVersion = opts.version == nil and 1 or opts.version
        if type(targetVersion) ~= "number" or targetVersion ~= math.floor(targetVersion) or targetVersion < 1 then
            return nil, "open: version must be a positive integer"
        end

        if opts.defaults ~= nil and type(opts.defaults) ~= "table" then
            return nil, "open: defaults must be a table"
        end
        if opts.migrations ~= nil and type(opts.migrations) ~= "table" then
            return nil, "open: migrations must be a table"
        end
        if opts.migrate ~= nil and type(opts.migrate) ~= "function" then
            return nil, "open: migrate must be a function"
        end

        local autoSave = opts.autoSave ~= false
        local path = nsDir .. name .. ".json"
        local data = {}
        local currentVersion = targetVersion
        local dirty = false
        local closed = false

        local function runMigrations(rawData, fromVersion)
            local working = copy(rawData)
            if type(opts.migrations) == "table" then
                for v = fromVersion + 1, targetVersion do
                    local fn = opts.migrations[v]
                    if fn ~= nil then
                        if type(fn) ~= "function" then
                            return nil, "migration for version " .. v .. " is not a function"
                        end
                        local ok, res, merr = pcall(fn, working, v - 1)
                        if not ok then
                            return nil, "migration to v" .. v .. " threw: " .. tostring(res)
                        end
                        if res == false or (res == nil and merr ~= nil) then
                            return nil, "migration to v" .. v .. " failed: " .. tostring(merr or "rejected")
                        end
                        if type(res) == "table" then
                            working = res
                        end
                    end
                end
            end
            if type(opts.migrate) == "function" then
                local ok, res, merr = pcall(opts.migrate, working, fromVersion, targetVersion)
                if not ok then
                    return nil, "migrate hook threw: " .. tostring(res)
                end
                if res == false or (res == nil and merr ~= nil) then
                    return nil, "migrate hook failed: " .. tostring(merr or "rejected")
                end
                if type(res) == "table" then
                    working = res
                end
            end
            return working
        end

        local function loadFromDisk()
            local text = fs.read(path)
            if not text then
                data = opts.defaults and copy(opts.defaults) or {}
                if opts.defaults ~= nil then
                    local ok, err = json.encode(data)
                    if not ok then return nil, "open: defaults not JSON-encodable: " .. tostring(err) end
                end
                currentVersion = targetVersion
                dirty = false
                return true
            end

            local decoded, derr = json.decode(text)
            if type(decoded) ~= "table" or getmetatable(decoded) ~= nil then
                return nil, "open: corrupt storage file '" .. path .. "': " .. tostring(derr or "not an object")
            end

            local sv = decoded.schemaVersion
            if sv == nil then sv = 1 end
            if type(sv) ~= "number" or sv ~= math.floor(sv) or sv < 1 then
                return nil, "open: invalid schemaVersion in '" .. path .. "'"
            end
            if type(decoded.data) ~= "table" then
                return nil, "open: missing data object in '" .. path .. "'"
            end

            if sv > targetVersion and opts.allowDowngrade ~= true then
                return nil, string.format("open: stored schema version %d is newer than requested version %d", sv, targetVersion)
            end

            if sv < targetVersion then
                local migrated, merr = runMigrations(decoded.data, sv)
                if not migrated then return nil, "open: " .. tostring(merr) end
                data = migrated
                currentVersion = targetVersion
                dirty = true
            else
                data = decoded.data
                currentVersion = sv
                dirty = false
            end
            return true
        end

        local okLoad, loadErr = loadFromDisk()
        if not okLoad then return nil, loadErr end

        local store = {}

        local function unwrap(first, ...)
            if first == store then return ... end
            return first, ...
        end

        local function writeToDisk()
            if closed then return false, "storage handle is closed" end
            local payload = {
                schemaVersion = currentVersion,
                namespace = ns,
                name = name,
                data = data,
            }
            local encOk, text, jerr = pcall(json.encode, payload)
            if not encOk then
                logWarn("encode failed for %s: %s", name, tostring(text))
                return false, "encode failed: " .. tostring(text)
            end
            if type(text) ~= "string" then
                local detail = jerr ~= nil and tostring(jerr) or "result is not a string"
                logWarn("encode failed for %s: %s", name, detail)
                return false, "encode failed: " .. detail
            end
            if type(fs.mkdirs) == "function" then
                local cok, mok, merr = pcall(fs.mkdirs, nsDir)
                if not cok then return false, "mkdirs failed: " .. tostring(mok) end
                if not mok then return false, "mkdirs failed: " .. tostring(merr) end
            end
            if type(fs.write) ~= "function" then return false, "write failed: filesystem write unavailable" end
            local callOk, wok, werr = pcall(fs.write, path, text .. "\n")
            if not callOk then
                logWarn("write failed for %s: %s", path, tostring(wok))
                return false, "write failed: " .. tostring(wok)
            end
            if not wok then
                local detail = werr ~= nil and tostring(werr) or "write failed"
                logWarn("write failed for %s: %s", path, detail)
                return false, detail
            end
            dirty = false
            return true
        end

        -- Persist immediately if a migration ran.
        if dirty then
            local wok, werr = writeToDisk()
            if not wok then return nil, "open: failed to persist migration: " .. tostring(werr) end
        end

        function store.get(...)
            local key, default = unwrap(...)
            if closed then return default end
            local v = data[key]
            if v == nil then return default end
            return copy(v)
        end

        function store.has(...)
            local key = unwrap(...)
            if closed then return false end
            return data[key] ~= nil
        end

        function store.set(...)
            local key, value = unwrap(...)
            if closed then return false, "storage handle is closed" end
            local why = inactiveReason()
            if why then return false, why end
            if type(key) ~= "string" or key == "" then
                return false, "set: key must be a non-empty string"
            end
            if value ~= nil then
                local encOk, ok, err = pcall(json.encode, value)
                if not encOk then return false, "set: value is not JSON-encodable: " .. tostring(ok) end
                if not ok then return false, "set: value is not JSON-encodable: " .. tostring(err) end
            end
            data[key] = value == nil and nil or copy(value)
            dirty = true
            if autoSave then return writeToDisk() end
            return true
        end

        function store.delete(...)
            local key = unwrap(...)
            return store.set(key, nil)
        end

        function store.all()
            if closed then return {} end
            return copy(data)
        end

        function store.clear()
            if closed then return false, "storage handle is closed" end
            local why = inactiveReason()
            if why then return false, why end
            data = {}
            dirty = true
            if autoSave then return writeToDisk() end
            return true
        end

        function store.save()
            -- A closed clean handle keeps its historical no-op flush; an open stale
            -- handle must not write its old generation over a replacement.
            if not closed then
                local why = staleReason()
                if why then return false, why end
            end
            if not dirty then
                if type(fs.exists) ~= "function" then return writeToDisk() end
                local eok, exists = pcall(fs.exists, path)
                if not eok then return false, "write failed: " .. tostring(exists) end
                if exists then return true end
            end
            return writeToDisk()
        end
        store.flush = store.save

        function store.reload()
            if closed then return false, "storage handle is closed" end
            local why = staleReason()
            if why then return false, why end
            if dirty then return false, "reload: storage has unsaved changes" end
            local ok, err = loadFromDisk()
            if not ok then return false, err end
            if dirty then return writeToDisk() end
            return true
        end

        function store.version() return currentVersion end
        function store.namespace() return ns end
        function store.path() return path end
        function store.isOpen() return not closed and not inactive() end

        local function closeStore(skipWrite)
            if closed then return true end
            if dirty and not skipWrite then
                local ok, err = writeToDisk()
                if not ok then return false, err end
            end
            closed = true
            local entry = openStores[name]
            if entry and entry.store == store then openStores[name] = nil end
            return true
        end

        function store.close()
            if closed then return true end
            local why = staleReason()
            if why then return false, why end
            return closeStore(false)
        end

        local entry = { store = store }
        function entry.discard() return closeStore(true) end
        openStores[name] = entry
        ownership.defer(m, "storage " .. name, function()
            if closed then return true end
            if dirty then
                local ok, err = writeToDisk()
                if not ok then return false, err end
            end
            return closeStore(true)
        end, { retryable = true })

        return store
    end

    return t
end

return S
