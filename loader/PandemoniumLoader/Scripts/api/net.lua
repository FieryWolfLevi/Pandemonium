-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.net: Mod.net — Steamworks Lobbies & P2P packet transport over Valve SDR relay.
-- Wraps the native `PndmNet` global with per-mod channel namespacing, A5 lifecycle
-- cleanup (auto-leave lobby and unregister handlers on mod disable/reload), and
-- full offline mockability for unit tests.
local log = require("core.log")
local ownership = require("core.ownership")

local N = {}

local MAX_PAYLOAD_BYTES = 65536
local MAX_CHANNEL_BYTES = 64
local MAX_NAMESPACE_BYTES = 192
local WIRE_MAGIC = "PNDM\1"
local STEAM_CHANNEL = 0

local VALID_EVENTS = {
    lobbyCreated = true,
    lobbyJoined = true,
    memberJoined = true,
    memberLeft = true,
    lobbyDataUpdated = true,
    sessionFailed = true,
}

local OFFLINE_REASON = "Steam networking backend (PndmNet) is not installed"

local OFFLINE_BACKEND = {
    available = function() return false, OFFLINE_REASON end,
    status = function()
        return {
            available = false,
            reason = OFFLINE_REASON,
            dllLoaded = false,
            pipeActive = false,
            loggedOn = false,
            overlayEnabled = false,
        }
    end,
    localId = function() return nil end,
    personaName = function() return nil end,
    createLobby = function() return false, OFFLINE_REASON end,
    joinLobby = function() return false, OFFLINE_REASON end,
    leaveLobby = function() return true, nil end,
    currentLobby = function() return nil end,
    inviteOverlay = function() return false, OFFLINE_REASON end,
    getLobbyMembers = function() return nil, OFFLINE_REASON end,
    getLobbyOwner = function() return nil end,
    setLobbyData = function() return false, OFFLINE_REASON end,
    getLobbyData = function() return nil end,
    send = function() return false, OFFLINE_REASON end,
    closeSession = function() return false end,
    poll = function() return { events = {}, messages = {} } end,
    setAcceptSessions = function() return true end,
    setPumpCallback = function() return true end,
}

local function encodeFrame(namespace, payload)
    local n = #namespace
    local hi = math.floor(n / 256)
    local lo = n % 256
    return WIRE_MAGIC .. string.char(hi, lo) .. namespace .. payload
end

local function decodeFrame(wire)
    if type(wire) ~= "string" or #wire < 7 then return nil end
    if wire:sub(1, 5) ~= WIRE_MAGIC then return nil end
    local hi, lo = wire:byte(6, 7)
    local n = hi * 256 + lo
    if n <= 0 or n > MAX_NAMESPACE_BYTES or #wire < 7 + n then return nil end
    local namespace = wire:sub(8, 7 + n)
    local payload = wire:sub(8 + n)
    return namespace, payload
end

N._encodeFrame = encodeFrame
N._decodeFrame = decodeFrame

local function normalizeChannel(channel)
    local t = type(channel)
    if t == "number" then
        if channel ~= channel or channel == math.huge or channel == -math.huge
            or math.floor(channel) ~= channel or channel < 0 then
            return nil, "channel number must be a non-negative integer"
        end
        channel = tostring(math.floor(channel))
    elseif t ~= "string" then
        return nil, "channel must be a string or non-negative integer"
    end
    if channel == "" then
        return nil, "channel must be non-empty"
    end
    if #channel > MAX_CHANNEL_BYTES then
        return nil, "channel name exceeds " .. tostring(MAX_CHANNEL_BYTES) .. " bytes"
    end
    if channel:find("%z") then
        return nil, "channel name cannot contain NUL bytes"
    end
    return channel, nil
end

local function normalizeSteamId(id)
    local t = type(id)
    if t == "string" then
        local trimmed = id:match("^%s*(.-)%s*$")
        if trimmed:match("^%d+$") and trimmed ~= "0" then
            return trimmed
        end
        return nil
    elseif t == "number" then
        if id > 0 and id == id and id ~= math.huge and math.floor(id) == id then
            return string.format("%.0f", id)
        end
        return nil
    end
    return nil
end

local function newRouter()
    return {
        eventHandlers = {},   -- eventName -> { { modId, fn, alive }, ... }
        msgHandlers = {},     -- "modId:channel" -> { { modId, channel, fn, alive }, ... }
        lobbyOwners = {},     -- modId -> true
        msgCount = 0,
        pumpAttached = nil,   -- backend table currently wired with setPumpCallback
        dispatchBatch = nil,
    }
end

local function resolveBackend(api)
    if type(api) == "table" and type(api.netBackend) == "table" then
        return api.netBackend
    end
    local native = rawget(_G, "PndmNet")
    if type(native) == "table" then
        return native
    end
    return OFFLINE_BACKEND
end

local function syncSessionAcceptance(router, backend)
    if type(backend.setAcceptSessions) == "function" then
        pcall(backend.setAcceptSessions, router.msgCount > 0)
    end
end

local function ensurePump(router, backend)
    if router.pumpAttached == backend then return end
    if type(backend.setPumpCallback) ~= "function" then return end
    if not router.dispatchBatch then
        router.dispatchBatch = function(batch)
            return N._dispatchBatch(router, batch)
        end
    end
    local ok = pcall(backend.setPumpCallback, router.dispatchBatch)
    if ok then
        router.pumpAttached = backend
    end
end

function N._dispatchBatch(router, batch)
    if type(batch) ~= "table" then return 0 end
    local delivered = 0

    if type(batch.events) == "table" then
        for _, ev in ipairs(batch.events) do
            if type(ev) == "table" and type(ev.type) == "string" then
                local list = router.eventHandlers[ev.type]
                if list and #list > 0 then
                    local snapshot = { table.unpack(list) }
                    for _, entry in ipairs(snapshot) do
                        if entry.alive() then
                            delivered = delivered + 1
                            local ok, err = pcall(entry.fn, ev)
                            if not ok then
                                log.modError(entry.modId, "Mod.net event '%s' handler failed: %s",
                                    ev.type, tostring(err))
                            end
                        end
                    end
                end
            end
        end
    end

    if type(batch.messages) == "table" then
        for _, msg in ipairs(batch.messages) do
            if type(msg) == "table" and type(msg.payload) == "string" then
                local namespace, payload = decodeFrame(msg.payload)
                if namespace then
                    local list = router.msgHandlers[namespace]
                    if list and #list > 0 then
                        local snapshot = { table.unpack(list) }
                        for _, entry in ipairs(snapshot) do
                            if entry.alive() then
                                delivered = delivered + 1
                                local meta = {
                                    channel = entry.channel,
                                    reliable = msg.reliable == true,
                                    receivedUsec = msg.receivedUsec,
                                }
                                local ok, err = pcall(entry.fn, msg.peerId, payload, meta)
                                if not ok then
                                    log.modError(entry.modId, "Mod.net message '%s' handler failed: %s",
                                        entry.channel, tostring(err))
                                end
                            end
                        end
                    end
                end
            end
        end
    end

    return delivered
end

function N.forMod(m, api)
    local modId = m.id
    local function alive() return m.enabled ~= false end
    local router
    if type(api) == "table" and type(api.shared) == "table" then
        api.shared.net = api.shared.net or newRouter()
        router = api.shared.net
    else
        router = newRouter()
    end

    local function backend()
        return resolveBackend(api)
    end

    local lobbyCleanupEntry = nil

    local function releaseLobbyOwnership(forceLeave)
        local hadClaim = router.lobbyOwners[modId] ~= nil
        router.lobbyOwners[modId] = nil
        if lobbyCleanupEntry then
            ownership.removeCleanup(m, lobbyCleanupEntry)
            lobbyCleanupEntry = nil
        end
        local b = backend()
        if forceLeave or (hadClaim and next(router.lobbyOwners) == nil) then
            if type(b.leaveLobby) == "function" then
                return b.leaveLobby()
            end
        end
        return true, nil
    end

    local function claimLobbyOwnership()
        router.lobbyOwners[modId] = true
        if not lobbyCleanupEntry then
            lobbyCleanupEntry = ownership.defer(m, "net lobby", function()
                return releaseLobbyOwnership(false)
            end)
        end
    end

    local facade = {
        maxPayloadBytes = MAX_PAYLOAD_BYTES,
    }

    function facade.available()
        local b = backend()
        if type(b.available) ~= "function" then
            return false, OFFLINE_REASON
        end
        return b.available()
    end

    function facade.status()
        local b = backend()
        if type(b.status) ~= "function" then
            return OFFLINE_BACKEND.status()
        end
        return b.status()
    end

    function facade.localId()
        local b = backend()
        if type(b.localId) ~= "function" then return nil end
        return b.localId()
    end

    function facade.personaName(peerId)
        local b = backend()
        if type(b.personaName) ~= "function" then return nil end
        if peerId == nil then
            return b.personaName()
        end
        local norm = normalizeSteamId(peerId)
        if not norm then return nil end
        return b.personaName(norm)
    end

    function facade.createLobby(opts)
        if not alive() then return false, "mod is disabled" end
        if opts ~= nil and type(opts) ~= "table" then
            return false, "createLobby: opts must be a table"
        end
        local b = backend()
        ensurePump(router, b)
        local ok, err = b.createLobby(opts)
        if ok then
            claimLobbyOwnership()
        end
        return ok, err
    end

    function facade.joinLobby(lobbyId)
        if not alive() then return false, "mod is disabled" end
        local norm = normalizeSteamId(lobbyId)
        if not norm then
            return false, "joinLobby: lobbyId must be a valid SteamID64"
        end
        local b = backend()
        ensurePump(router, b)
        local ok, err = b.joinLobby(norm)
        if ok then
            claimLobbyOwnership()
        end
        return ok, err
    end

    function facade.leaveLobby()
        return releaseLobbyOwnership(true)
    end

    function facade.currentLobby()
        local b = backend()
        if type(b.currentLobby) ~= "function" then return nil end
        return b.currentLobby()
    end

    function facade.inviteOverlay()
        if not alive() then return false, "mod is disabled" end
        local b = backend()
        if type(b.inviteOverlay) ~= "function" then
            return false, OFFLINE_REASON
        end
        return b.inviteOverlay()
    end

    function facade.getLobbyMembers()
        local b = backend()
        if type(b.getLobbyMembers) ~= "function" then
            return {}, OFFLINE_REASON
        end
        local list, err = b.getLobbyMembers()
        if type(list) ~= "table" then
            return {}, err
        end
        return list, nil
    end

    function facade.getLobbyOwner()
        local b = backend()
        if type(b.getLobbyOwner) ~= "function" then return nil end
        return b.getLobbyOwner()
    end

    function facade.setLobbyData(key, val)
        if not alive() then return false, "mod is disabled" end
        if type(key) ~= "string" or key == "" then
            return false, "setLobbyData: key must be a non-empty string"
        end
        local b = backend()
        if type(b.setLobbyData) ~= "function" then
            return false, OFFLINE_REASON
        end
        return b.setLobbyData(key, val)
    end

    function facade.getLobbyData(key)
        if type(key) ~= "string" or key == "" then return nil end
        local b = backend()
        if type(b.getLobbyData) ~= "function" then return nil end
        return b.getLobbyData(key)
    end

    function facade.on(event, fn)
        if type(event) ~= "string" or not VALID_EVENTS[event] then
            error("Mod.net.on: unknown event '" .. tostring(event) .. "'", 2)
        end
        if type(fn) ~= "function" then
            error("Mod.net.on: callback must be a function", 2)
        end
        if not alive() then
            return function() return false end
        end
        local b = backend()
        ensurePump(router, b)
        local list = router.eventHandlers[event]
        if not list then
            list = {}
            router.eventHandlers[event] = list
        end
        local entry = { modId = modId, fn = fn, alive = alive }
        list[#list + 1] = entry
        return ownership.subscription(m, "net event " .. event, function()
            for i = #list, 1, -1 do
                if list[i] == entry then
                    table.remove(list, i)
                    break
                end
            end
            if #list == 0 and router.eventHandlers[event] == list then
                router.eventHandlers[event] = nil
            end
            return true
        end)
    end

    function facade.send(peerId, channel, payload, opts)
        if not alive() then return false, "mod is disabled" end
        local normPeer = normalizeSteamId(peerId)
        if not normPeer then
            return false, "send: peerId must be a valid SteamID64"
        end
        local ch, chErr = normalizeChannel(channel)
        if not ch then
            return false, "send: " .. chErr
        end
        if type(payload) ~= "string" then
            return false, "send: payload must be a string"
        end
        if #payload > MAX_PAYLOAD_BYTES then
            return false, "send: payload exceeds max size (" .. tostring(MAX_PAYLOAD_BYTES) .. " bytes)"
        end
        if opts ~= nil and type(opts) ~= "table" then
            return false, "send: opts must be a table"
        end
        local namespace = modId .. ":" .. ch
        if #namespace > MAX_NAMESPACE_BYTES then
            return false, "send: namespaced channel exceeds maximum length"
        end
        local b = backend()
        ensurePump(router, b)
        return b.send(normPeer, STEAM_CHANNEL, encodeFrame(namespace, payload), opts)
    end

    function facade.broadcast(channel, payload, opts)
        if not alive() then return 0, "mod is disabled" end
        local members, err = facade.getLobbyMembers()
        if err then return 0, err end
        local selfId = facade.localId()
        local sent = 0
        local lastErr = nil
        for _, member in ipairs(members) do
            if type(member) == "table" and member.id and not member.isLocal and member.id ~= selfId then
                local ok, sendErr = facade.send(member.id, channel, payload, opts)
                if ok then
                    sent = sent + 1
                else
                    lastErr = sendErr
                end
            end
        end
        return sent, lastErr
    end

    function facade.onMessage(channel, fn)
        local ch, chErr = normalizeChannel(channel)
        if not ch then
            error("Mod.net.onMessage: " .. chErr, 2)
        end
        if type(fn) ~= "function" then
            error("Mod.net.onMessage: callback must be a function", 2)
        end
        local namespace = modId .. ":" .. ch
        if #namespace > MAX_NAMESPACE_BYTES then
            error("Mod.net.onMessage: namespaced channel exceeds maximum length", 2)
        end
        if not alive() then
            return function() return false end
        end
        local b = backend()
        ensurePump(router, b)
        local list = router.msgHandlers[namespace]
        if not list then
            list = {}
            router.msgHandlers[namespace] = list
        end
        local entry = { modId = modId, channel = ch, fn = fn, alive = alive }
        list[#list + 1] = entry
        router.msgCount = router.msgCount + 1
        syncSessionAcceptance(router, b)
        return ownership.subscription(m, "net message " .. ch, function()
            local removed = false
            for i = #list, 1, -1 do
                if list[i] == entry then
                    table.remove(list, i)
                    removed = true
                    break
                end
            end
            if #list == 0 and router.msgHandlers[namespace] == list then
                router.msgHandlers[namespace] = nil
            end
            if removed then
                router.msgCount = math.max(0, router.msgCount - 1)
                syncSessionAcceptance(router, backend())
            end
            return true
        end)
    end

    function facade.closeSession(peerId)
        local norm = normalizeSteamId(peerId)
        if not norm then return false end
        local b = backend()
        if type(b.closeSession) ~= "function" then return false end
        return b.closeSession(norm)
    end

    function facade.poll()
        local b = backend()
        if type(b.poll) ~= "function" then return 0 end
        local batch = b.poll({ STEAM_CHANNEL })
        return N._dispatchBatch(router, batch)
    end

    return facade
end

-- In-memory multi-peer Steam mock network for deterministic offline unit tests.
-- Not exposed on `Mod.net`; tests obtain it via `require("api.net").createMockNetwork()`.
function N.createMockNetwork()
    local nextLobby = 109775241000000000
    local lobbies = {} -- lobbyId -> { owner, type, maxMembers, members = { id -> name }, data = {} }
    local peers = {}   -- steamId -> peerObj

    local net = { lobbies = lobbies, peers = peers }

    function net.addPeer(steamId, personaName, opts)
        opts = opts or {}
        steamId = tostring(steamId)
        personaName = personaName or ("Player_" .. steamId)
        local peer = {
            id = steamId,
            name = personaName,
            online = opts.online ~= false,
            offlineReason = opts.reason or "Steam user is offline or not logged on",
            overlayEnabled = opts.overlayEnabled ~= false,
            currentLobby = nil,
            events = {},
            inbox = {},
            invites = {},
            closedSessions = {},
            acceptSessions = false,
            pumpCb = nil,
        }

        local function pushEvent(target, ev)
            target.events[#target.events + 1] = ev
        end

        local function broadcastLobbyEvent(lobbyId, ev, excludeId)
            local l = lobbies[lobbyId]
            if not l then return end
            for memberId in pairs(l.members) do
                if memberId ~= excludeId and peers[memberId] then
                    pushEvent(peers[memberId], ev)
                end
            end
        end

        local backend = {}

        function backend.available()
            if not peer.online then return false, peer.offlineReason end
            return true, nil
        end

        function backend.status()
            return {
                available = peer.online,
                reason = peer.online and nil or peer.offlineReason,
                dllLoaded = peer.online,
                pipeActive = peer.online,
                loggedOn = peer.online,
                steamId = peer.online and peer.id or nil,
                personaName = peer.online and peer.name or nil,
                appId = peer.online and 123456 or nil,
                lobbyId = peer.currentLobby,
                overlayEnabled = peer.online and peer.overlayEnabled,
                relayStatus = peer.online and 100 or nil,
            }
        end

        function backend.localId()
            return peer.online and peer.id or nil
        end

        function backend.personaName(id)
            if not peer.online then return nil end
            if id == nil or id == peer.id then return peer.name end
            return peers[tostring(id)] and peers[tostring(id)].name or tostring(id)
        end

        function backend.createLobby(createOpts)
            if not peer.online then return false, peer.offlineReason end
            createOpts = createOpts or {}
            local maxM = createOpts.maxMembers or 4
            if type(maxM) ~= "number" or maxM < 2 or maxM > 250 then
                return false, "maxMembers must be between 2 and 250"
            end
            if peer.currentLobby then backend.leaveLobby() end
            nextLobby = nextLobby + 1
            local lid = tostring(nextLobby)
            lobbies[lid] = {
                owner = peer.id,
                type = createOpts.type or "friends",
                maxMembers = maxM,
                members = { [peer.id] = peer.name },
                data = {},
            }
            peer.currentLobby = lid
            pushEvent(peer, {
                type = "lobbyCreated",
                ok = true,
                lobbyId = lid,
                ownerId = peer.id,
                result = 1,
            })
            return true, nil
        end

        function backend.joinLobby(lobbyId)
            if not peer.online then return false, peer.offlineReason end
            lobbyId = tostring(lobbyId)
            local l = lobbies[lobbyId]
            if not l then
                pushEvent(peer, {
                    type = "lobbyJoined",
                    ok = false,
                    lobbyId = lobbyId,
                    locked = false,
                    response = 2,
                    reason = "lobby does not exist",
                })
                return true, nil
            end
            local count = 0
            for _ in pairs(l.members) do count = count + 1 end
            if count >= l.maxMembers and not l.members[peer.id] then
                pushEvent(peer, {
                    type = "lobbyJoined",
                    ok = false,
                    lobbyId = lobbyId,
                    locked = false,
                    response = 4,
                    reason = "lobby is full",
                })
                return true, nil
            end
            if peer.currentLobby and peer.currentLobby ~= lobbyId then
                backend.leaveLobby()
            end
            l.members[peer.id] = peer.name
            peer.currentLobby = lobbyId
            pushEvent(peer, {
                type = "lobbyJoined",
                ok = true,
                lobbyId = lobbyId,
                ownerId = l.owner,
                locked = false,
                response = 1,
            })
            broadcastLobbyEvent(lobbyId, {
                type = "memberJoined",
                lobbyId = lobbyId,
                memberId = peer.id,
                name = peer.name,
            }, peer.id)
            return true, nil
        end

        function backend.leaveLobby()
            local lid = peer.currentLobby
            peer.currentLobby = nil
            if not lid then return true, nil end
            local l = lobbies[lid]
            if l then
                l.members[peer.id] = nil
                broadcastLobbyEvent(lid, {
                    type = "memberLeft",
                    lobbyId = lid,
                    memberId = peer.id,
                    name = peer.name,
                }, peer.id)
                local nextOwner = next(l.members)
                if not nextOwner then
                    lobbies[lid] = nil
                elseif l.owner == peer.id then
                    l.owner = nextOwner
                end
            end
            return true, nil
        end

        function backend.currentLobby()
            return peer.currentLobby
        end

        function backend.inviteOverlay(lobbyId)
            if not peer.online then return false, peer.offlineReason end
            local target = lobbyId or peer.currentLobby
            if not target then return false, "not currently in a lobby" end
            peer.invites[#peer.invites + 1] = tostring(target)
            return true, nil
        end

        function backend.getLobbyMembers(lobbyId)
            if not peer.online then return nil, peer.offlineReason end
            local target = lobbyId or peer.currentLobby
            if not target or not lobbies[target] then return {}, nil end
            local l = lobbies[target]
            local ids = {}
            for id in pairs(l.members) do ids[#ids + 1] = id end
            table.sort(ids)
            local out = {}
            for _, id in ipairs(ids) do
                out[#out + 1] = {
                    id = id,
                    name = l.members[id],
                    isOwner = id == l.owner,
                    isLocal = id == peer.id,
                }
            end
            return out, nil
        end

        function backend.getLobbyOwner(lobbyId)
            if not peer.online then return nil end
            local target = lobbyId or peer.currentLobby
            return target and lobbies[target] and lobbies[target].owner or nil
        end

        function backend.setLobbyData(key, val)
            if not peer.online then return false, peer.offlineReason end
            local lid = peer.currentLobby
            if not lid or not lobbies[lid] then return false, "not currently in a lobby" end
            local l = lobbies[lid]
            if val == nil then
                l.data[key] = nil
            else
                l.data[key] = tostring(val)
            end
            broadcastLobbyEvent(lid, {
                type = "lobbyDataUpdated",
                lobbyId = lid,
                key = key,
                value = l.data[key],
            }, nil)
            return true, nil
        end

        function backend.getLobbyData(key, lobbyId)
            if not peer.online then return nil end
            local target = lobbyId or peer.currentLobby
            return target and lobbies[target] and lobbies[target].data[key] or nil
        end

        function backend.send(targetId, channel, payload, sendOpts)
            if not peer.online then return false, peer.offlineReason end
            local remote = peers[tostring(targetId)]
            if not remote or not remote.online then
                return false, "remote peer is offline"
            end
            remote.inbox[#remote.inbox + 1] = {
                peerId = peer.id,
                channel = channel,
                payload = payload,
                reliable = (not sendOpts) or (sendOpts.reliable ~= false),
                receivedUsec = 1000,
            }
            return true, nil
        end

        function backend.closeSession(targetId)
            if not peer.online then return false end
            peer.closedSessions[#peer.closedSessions + 1] = tostring(targetId)
            return true
        end

        function backend.poll()
            local batch = { events = peer.events, messages = peer.inbox }
            peer.events = {}
            peer.inbox = {}
            return batch
        end

        function backend.setAcceptSessions(enabled)
            peer.acceptSessions = enabled == true
            return true
        end

        function backend.setPumpCallback(cb)
            peer.pumpCb = cb
            return true
        end

        peer.backend = backend
        peers[steamId] = peer
        return peer
    end

    function net.pumpAll()
        for _, peer in pairs(peers) do
            if type(peer.pumpCb) == "function" and (#peer.events > 0 or #peer.inbox > 0) then
                local batch = peer.backend.poll()
                peer.pumpCb(batch)
            end
        end
    end

    return net
end

return N
