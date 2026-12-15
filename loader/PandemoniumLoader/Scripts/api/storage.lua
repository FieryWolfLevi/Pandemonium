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
        if m.enabled == false then return nil, "mod is disabled" end
        name = name == nil and "default" or name
        if not isValidIdent(name) then
            return nil, "delete: invalid store name '" .. tostring(name) .. "'"
        end
        local path = nsDir .. name .. ".json"
        if openStores[name] then
            openStores[name]:close()
            openStores[name] = nil
        end
        if type(fs.exists) == "function" and not fs.exists(path) then
            return true
        end
        local ok, err = removeFile(fs, path)
        if not ok then return nil, "delete: " .. tostring(err) end
        return true
    end

    function t.open(opts)
        if m.enabled == false then return nil, "mod is disabled" end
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
            local text, jerr = json.encode(payload)
            if not text then
                logWarn("encode failed for %s: %s", name, tostring(jerr))
                return false, tostring(jerr)
            end
            if type(fs.mkdirs) == "function" then
                local mok, merr = fs.mkdirs(nsDir)
                if not mok then return false, "mkdirs failed: " .. tostring(merr) end
            end
            local wok, werr = fs.write(path, text .. "\n")
            if not wok then
                logWarn("write failed for %s: %s", path, tostring(werr))
                return false, tostring(werr)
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
            if m.enabled == false then return false, "mod is disabled" end
            if type(key) ~= "string" or key == "" then
                return false, "set: key must be a non-empty string"
            end
            if value ~= nil then
                local ok, err = json.encode(value)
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
            if m.enabled == false then return false, "mod is disabled" end
            data = {}
            dirty = true
            if autoSave then return writeToDisk() end
            return true
        end

        function store.save()
            if not dirty and type(fs.exists) == "function" and fs.exists(path) then return true end
            return writeToDisk()
        end
        store.flush = store.save

        function store.reload()
            if closed then return false, "storage handle is closed" end
            local ok, err = loadFromDisk()
            if not ok then return false, err end
            if dirty then return writeToDisk() end
            return true
        end

        function store.version() return currentVersion end
        function store.namespace() return ns end
        function store.path() return path end
        function store.isOpen() return not closed and m.enabled ~= false end

        function store.close()
            if closed then return true end
            local ok, err = true, nil
            if dirty then ok, err = writeToDisk() end
            closed = true
            if openStores[name] == store then openStores[name] = nil end
            return ok, err
        end

        openStores[name] = store
        ownership.defer(m, "storage " .. name, function()
            if not closed then
                if dirty then pcall(writeToDisk) end
                closed = true
                if openStores[name] == store then openStores[name] = nil end
            end
        end)

        return store
    end

    return t
end

return S
