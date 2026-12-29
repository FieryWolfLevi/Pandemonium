-- core.manifest: validation of mod.json.
local json = require("core.json")
local settings = require("core.settings")
local semver = require("core.semver")

local manifest = {}

manifest.FORMAT = 1

local function isString(v) return type(v) == "string" end

local function badPath(p)
    return p:find("^[/\\]") or p:find("%.%.") or p:find("^%a:") or p:find('[<>|"?*]')
end

-- Reserved capability names. Unknown names stay valid (forward compatible), but tools can use this list.
manifest.PERMISSIONS = { network = true }

local PERMISSION_PATTERN = "^[a-z][a-z0-9_.-]*$"

local function isHttpsUrl(v)
    if not isString(v) or v:find("%s") then return false end
    local rest = v:match("^https://(.+)$")
    if not rest then return false end
    local host = rest:match("^([^/?#]+)")
    if not host or host == "" or host:find("@", 1, true) then return false end
    return true
end

local function isGithubRepo(v)
    if not isString(v) then return false end
    local owner, repo = v:match("^([^/]+)/([^/]+)$")
    if not owner then return false end
    if #owner > 39 or not owner:match("^[A-Za-z0-9][A-Za-z0-9-]*$") or owner:sub(-1) == "-" then
        return false
    end
    if #repo > 100 or not repo:match("^[A-Za-z0-9._-]+$") or repo == "." or repo == ".." then
        return false
    end
    return true
end

-- Validates the explicit nativeEntry object. Shared by manifest.validate and
-- Registry/panel recovery for an otherwise-invalid mod.json so metadata/status
-- stay aligned instead of dropping the native entry row.
function manifest.validateNativeEntry(raw)
    local ne = raw
        if type(ne) ~= "table" or getmetatable(ne) ~= nil then
            return nil, "'nativeEntry' must be an object"
        end
        local function normRel(value)
            return tostring(value):gsub("\\", "/")
        end
        local function validRel(value, needDllExt)
            if not isString(value) or value == "" then return false end
            local n = normRel(value)
            if n:sub(1, 1) == "/" or n:find(":", 1, true) then return false end
            if value:find('[<>|"?*]') or value:find("%z") then return false end
            for seg in n:gmatch("[^/]+") do
                if seg == "." or seg == ".." then return false end
            end
            if n:find("//", 1, true) or n:sub(-1) == "/" then return false end
            if needDllExt then
                local ext = n:match("%.([^%.]+)$")
                ext = ext and ext:lower() or ""
                if ext ~= "dll" and ext ~= "asi" then return false end
            end
            return true, n
        end
        local function hex64(v)
            return isString(v) and #v == 64 and v:match("^[0-9a-fA-F]+$") ~= nil
        end
        local allowed = { path = true, sha256 = true, architecture = true, role = true, settings = true, gameBuildSha256 = true }
        for key in pairs(ne) do
            if not allowed[key] then return nil, "unknown 'nativeEntry' field '" .. tostring(key) .. "'" end
        end
        local pathOk, pathNorm = validRel(ne.path, true)
        if not pathOk then return nil, "'nativeEntry.path' must be a relative .dll/.asi file path inside the mod folder" end
        if not hex64(ne.sha256) then return nil, "'nativeEntry.sha256' must be 64 hex characters" end
        if ne.architecture ~= "x64" and ne.architecture ~= "x86" and ne.architecture ~= "arm64" then
            return nil, "'nativeEntry.architecture' must be \"x64\", \"x86\" or \"arm64\""
        end
        if ne.role ~= "standalone" and ne.role ~= "proxy" then
            return nil, "'nativeEntry.role' must be \"standalone\" or \"proxy\""
        end
        local settingsOut = {}
        if ne.settings ~= nil then
            if type(ne.settings) ~= "table" then return nil, "'nativeEntry.settings' must be an array" end
            if #ne.settings > 16 then return nil, "'nativeEntry.settings' has too many entries" end
            local seenS = {}
            for i, item in ipairs(ne.settings) do
                local okS, normS = validRel(item, false)
                if not okS then
                    return nil, "'nativeEntry.settings' entry #" .. i .. " must be a relative path inside the mod folder"
                end
                local low = normS:lower()
                if seenS[low] then return nil, "'nativeEntry.settings' has duplicate entry '" .. normS .. "'" end
                seenS[low] = true
                settingsOut[#settingsOut + 1] = normS
            end
        end
        local native = {
            path = pathNorm,
            sha256 = ne.sha256:lower(),
            architecture = ne.architecture,
            role = ne.role,
            settings = settingsOut,
        }
        if ne.gameBuildSha256 ~= nil then
            if not hex64(ne.gameBuildSha256) then
                return nil, "'nativeEntry.gameBuildSha256' must be 64 hex characters"
            end
            native.gameBuildSha256 = ne.gameBuildSha256:lower()
        end
        return native
end

-- Validates an already-decoded manifest table. folderName is the mod's directory name.
-- Returns normalized manifest, or nil, errorMessage.
function manifest.validate(m, folderName)
    if type(m) ~= "table" or (getmetatable(m) ~= nil) then
        return nil, "mod.json must contain a JSON object"
    end
    if m.format ~= manifest.FORMAT then
        return nil, "'format' must be " .. manifest.FORMAT .. " (got " .. tostring(m.format) .. ")"
    end
    if not isString(m.id) or not m.id:match("^[%w_]+$") then
        return nil, "'id' is required and may only contain letters, digits and underscores"
    end
    if folderName and m.id ~= folderName then
        return nil, "'id' (" .. m.id .. ") must equal the folder name (" .. folderName .. ")"
    end
    if not isString(m.name) or m.name == "" then return nil, "'name' is required (non-empty text)" end
    if not isString(m.version) or m.version == "" then return nil, "'version' is required (text such as \"1.0.0\")" end
    for _, f in ipairs({ "author", "description" }) do
        if m[f] ~= nil and not isString(m[f]) then return nil, "'" .. f .. "' must be text" end
    end
    for _, f in ipairs({ "homepage", "issues" }) do
        if m[f] ~= nil and not isHttpsUrl(m[f]) then
            return nil, "'" .. f .. "' must be an https:// URL"
        end
    end
    if m.license ~= nil and (not isString(m.license) or m.license == "") then
        return nil, "'license' must be text"
    end
    if m.authors ~= nil then
        if type(m.authors) ~= "table" then return nil, "'authors' must be an array of names" end
        for i, a in ipairs(m.authors) do
            if not isString(a) or a == "" then
                return nil, "'authors' entry #" .. i .. " must be non-empty text"
            end
        end
    end
    if m.touchesSave ~= nil and type(m.touchesSave) ~= "boolean" then
        return nil, "'touchesSave' must be true or false"
    end
    if m.permissions ~= nil then
        if type(m.permissions) ~= "table" then
            return nil, "'permissions' must be an array of permission names"
        end
        local seen = {}
        for i, p in ipairs(m.permissions) do
            if not isString(p) or not p:match(PERMISSION_PATTERN) then
                return nil, "'permissions' entry #" .. i
                    .. " must be a lowercase name such as \"network\""
            end
            if seen[p] then return nil, "duplicate permission '" .. p .. "'" end
            seen[p] = true
        end
    end
    local out = {
        format = m.format, id = m.id, name = m.name, version = m.version,
        author = m.author or "", description = m.description or "",
        dependencies = {}, loadAfter = {}, settings = {}, authors = {},
        touchesSave = false, permissions = {},
    }
    if m.homepage ~= nil then out.homepage = m.homepage end
    if m.issues ~= nil then out.issues = m.issues end
    if m.license ~= nil then out.license = m.license end
    if m.authors ~= nil then
        for _, a in ipairs(m.authors) do out.authors[#out.authors + 1] = a end
    end
    out.touchesSave = m.touchesSave == true
    if m.permissions ~= nil then
        for _, p in ipairs(m.permissions) do out.permissions[#out.permissions + 1] = p end
    end
    if m.update ~= nil then
        if type(m.update) ~= "table" then return nil, "'update' must be an object" end
        local hasGithub = m.update.github ~= nil
        local hasUrl = m.update.url ~= nil
        if hasGithub == hasUrl then
            return nil, "'update' must have either 'github' or 'url' (not both)"
        end
        local u = {}
        if hasGithub then
            if not isGithubRepo(m.update.github) then
                return nil, "'update.github' must look like \"owner/repo\""
            end
            if m.update.asset ~= nil then
                local asset = m.update.asset
                if not isString(asset) or asset == "" or asset:find("[/\\]") or asset:find("%.%.") then
                    return nil, "'update.asset' must be a file-name glob such as \"" .. m.id .. "-*.zip\""
                end
                u.asset = asset
            else
                u.asset = m.id .. "-*.zip"
            end
            u.github = m.update.github
        else
            if not isHttpsUrl(m.update.url) then
                return nil, "'update.url' must be an https:// URL"
            end
            u.url = m.update.url
        end
        for k in pairs(m.update) do
            if k ~= "github" and k ~= "asset" and k ~= "url" then
                return nil, "unknown 'update' field '" .. tostring(k) .. "'"
            end
        end
        out.update = u
    end
    if m.api ~= nil then
        if not isString(m.api) then return nil, "'api' must be a version range such as \"^1.0\"" end
        local r, rerr = semver.parseRange(m.api)
        if not r then return nil, "'api' is not a valid version range: " .. tostring(rerr) end
        out.api = m.api
    end
    if m.apiVersion ~= nil then
        if not isString(m.apiVersion) then
            return nil, "'apiVersion' must be a version or range such as \"1.0.0\" or \"^1.0\""
        end
        local r, rerr = semver.parseRange(m.apiVersion)
        if not r then return nil, "'apiVersion' is not a valid version or range: " .. tostring(rerr) end
        if out.api ~= nil and out.api ~= m.apiVersion then
            return nil, "'api' and 'apiVersion' cannot disagree"
        end
        out.api = out.api or m.apiVersion
        out.apiVersion = m.apiVersion
    end
    if m.game ~= nil then
        if not isString(m.game) or not semver.parse(m.game) then
            return nil, "'game' must be a version such as \"1.0.0\""
        end
        out.game = semver.format(semver.parse(m.game))
    end
    if m.lua ~= nil then
        if not isString(m.lua) or m.lua == "" or badPath(m.lua) then
            return nil, "'lua' must be a relative file path inside the mod folder"
        end
        out.lua = m.lua
    end
    if m.icon ~= nil then
        if not isString(m.icon) or m.icon == "" or badPath(m.icon) then
            return nil, "'icon' must be a relative file path inside the mod folder (PNG)"
        end
        out.icon = m.icon
    end
    if m.paks ~= nil then
        if type(m.paks) ~= "boolean" then return nil, "'paks' must be true or false" end
        out.paks = m.paks
    end
    if m.loadStage ~= nil then
        if m.loadStage ~= "ready" and m.loadStage ~= "early" then
            return nil, "'loadStage' must be \"ready\" or \"early\""
        end
        out.loadStage = m.loadStage
    else
        out.loadStage = "ready"
    end
    if m.nativeEntry ~= nil then
        local native, nerr = manifest.validateNativeEntry(m.nativeEntry)
        if not native then return nil, nerr end
        out.nativeEntry = native
    end
    if m.saveNamespace ~= nil then
        if not isString(m.saveNamespace) or m.saveNamespace == "" or #m.saveNamespace > 64
            or m.saveNamespace == "." or m.saveNamespace == ".."
            or not m.saveNamespace:match("^[%w_.-]+$") then
            return nil, "'saveNamespace' must be 1..64 characters of letters, digits, '_', '-', or '.'"
        end
        out.saveNamespace = m.saveNamespace
    end
    if m.luaCompat ~= nil then
        if not isString(m.luaCompat) or m.luaCompat ~= "extlua-4.0-subset-v1" then
            return nil, "'luaCompat' must be \"extlua-4.0-subset-v1\""
        end
        out.luaCompat = m.luaCompat
    end
    if m.dependencies ~= nil then
        if type(m.dependencies) ~= "table" then return nil, "'dependencies' must be an array of mod ids" end
        local seenDeps = {}
        for i, d in ipairs(m.dependencies) do
            if not isString(d) or not d:match("^[%w_]+$") then
                return nil, "'dependencies' entry #" .. i .. " is not a valid mod id"
            end
            if d == m.id then return nil, "a mod cannot depend on itself" end
            if seenDeps[d] then return nil, "duplicate dependency '" .. d .. "'" end
            seenDeps[d] = true
            out.dependencies[#out.dependencies + 1] = d
        end
    end
    if m.loadAfter ~= nil then
        if type(m.loadAfter) ~= "table" then return nil, "'loadAfter' must be an array of mod ids" end
        local seenAfter = {}
        for i, d in ipairs(m.loadAfter) do
            if not isString(d) or not d:match("^[%w_]+$") then
                return nil, "'loadAfter' entry #" .. i .. " is not a valid mod id"
            end
            if d == m.id then return nil, "a mod cannot loadAfter itself" end
            if seenAfter[d] then return nil, "duplicate loadAfter entry '" .. d .. "'" end
            seenAfter[d] = true
            out.loadAfter[#out.loadAfter + 1] = d
        end
    end
    if m.settings ~= nil then
        if type(m.settings) ~= "table" then return nil, "'settings' must be an array" end
        local seen = {}
        for i, raw in ipairs(m.settings) do
            local def, err = settings.validateDef(raw)
            if not def then return nil, "settings[" .. i .. "]: " .. err end
            if seen[def.key] then return nil, "duplicate setting key '" .. def.key .. "'" end
            seen[def.key] = true
            out.settings[#out.settings + 1] = def
        end
    end
    return out
end

-- Parses JSON text then validates. Returns manifest or nil, err.
function manifest.parse(text, folderName)
    local data, err = json.decode(text)
    if data == nil then return nil, "mod.json is not valid JSON: " .. tostring(err) end
    return manifest.validate(data, folderName)
end

return manifest
