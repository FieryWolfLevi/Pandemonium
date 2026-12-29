-- tests/test_net.lua: unit tests for Mod.net (Steamworks Lobbies & P2P transport).
local fs = require("core.fs")
local modenv = require("core.modenv")
local ownership = require("core.ownership")
local netMod = require("api.net")

local function makeMod(id, extraApi, shared)
    local m = {
        id = id,
        name = id,
        version = "1.0.0",
        dir = "/tmp/pndm-net-" .. id .. "/",
        enabled = true,
        dependencies = {},
        cleanups = {},
        handlers = { config = {}, title = {} },
    }
    local api = {
        fs = fs,
        shared = shared,
        getSetting = function() return nil end,
        setSetting = function() return true end,
    }
    if extraApi then
        for k, v in pairs(extraApi) do api[k] = v end
    end
    local env, Mod = modenv.create(m, api)
    return m, Mod, env
end

local function disableMod(m)
    m.enabled = false
    return ownership.drain(m.cleanups)
end

T.test("net: fails soft when PndmNet is absent", function()
    local prev = rawget(_G, "PndmNet")
    _G.PndmNet = nil
    local _, Mod = makeMod("OfflineMod")
    local ok, reason = Mod.net.available()
    T.eq(ok, false)
    T.contains(reason, "PndmNet")
    local st = Mod.net.status()
    T.eq(st.available, false)
    T.eq(st.dllLoaded, false)
    T.eq(Mod.net.localId(), nil)
    T.eq(Mod.net.currentLobby(), nil)
    local okC, errC = Mod.net.createLobby({ type = "friends", maxMembers = 2 })
    T.eq(okC, false)
    T.truthy(type(errC) == "string")
    local members = Mod.net.getLobbyMembers()
    T.eq(type(members), "table")
    T.eq(#members, 0)
    local okS, errS = Mod.net.send("76561198000000002", "ping", "hi")
    T.eq(okS, false)
    T.truthy(type(errS) == "string")
    T.eq(Mod.net.leaveLobby(), true)
    T.eq(Mod.net.poll(), 0)
    _G.PndmNet = prev
end)

T.test("net: wire frame encodes binary payloads safely and rejects corrupt data", function()
    local payload = "abc\0\1\255def"
    local wire = netMod._encodeFrame("MyMod:sync", payload)
    local ns, body = netMod._decodeFrame(wire)
    T.eq(ns, "MyMod:sync")
    T.eq(body, payload)

    local ns2, body2 = netMod._decodeFrame("BAD!" .. wire)
    T.eq(ns2, nil)
    T.eq(body2, nil)
    T.eq(netMod._decodeFrame("PNDM\1\0"), nil)
    T.eq(netMod._decodeFrame("PNDM\1\0\20short"), nil)
end)

T.test("net: two-peer lobby lifecycle, metadata, invite overlay, and events", function()
    local mockNet = netMod.createMockNetwork()
    local peerA = mockNet.addPeer("76561198000000001", "Alice")
    local peerB = mockNet.addPeer("76561198000000002", "Bob")

    local _, modA = makeMod("CoopMod", { netBackend = peerA.backend })
    local _, modB = makeMod("CoopMod", { netBackend = peerB.backend })

    T.eq(modA.net.available(), true)
    T.eq(modA.net.localId(), "76561198000000001")
    T.eq(modA.net.personaName(), "Alice")
    T.eq(modA.net.personaName("76561198000000002"), "Bob")

    local eventsA, eventsB = {}, {}
    modA.net.on("lobbyCreated", function(ev) eventsA[#eventsA + 1] = ev end)
    modB.net.on("lobbyCreated", function(ev) eventsB[#eventsB + 1] = ev end)
    modA.net.on("lobbyJoined", function(ev) eventsA[#eventsA + 1] = ev end)
    modB.net.on("lobbyJoined", function(ev) eventsB[#eventsB + 1] = ev end)
    modA.net.on("memberJoined", function(ev) eventsA[#eventsA + 1] = ev end)
    modB.net.on("memberJoined", function(ev) eventsB[#eventsB + 1] = ev end)
    modA.net.on("memberLeft", function(ev) eventsA[#eventsA + 1] = ev end)
    modB.net.on("memberLeft", function(ev) eventsB[#eventsB + 1] = ev end)
    modA.net.on("lobbyDataUpdated", function(ev) eventsA[#eventsA + 1] = ev end)
    modB.net.on("lobbyDataUpdated", function(ev) eventsB[#eventsB + 1] = ev end)
    modA.net.on("sessionFailed", function(ev) eventsA[#eventsA + 1] = ev end)
    modB.net.on("sessionFailed", function(ev) eventsB[#eventsB + 1] = ev end)

    local ok, err = modA.net.createLobby({ type = "friends", maxMembers = 2 })
    T.eq(ok, true, tostring(err))
    mockNet.pumpAll()

    T.eq(#eventsA, 1)
    T.eq(eventsA[1].type, "lobbyCreated")
    T.eq(eventsA[1].ok, true)
    local lobbyId = eventsA[1].lobbyId
    T.truthy(type(lobbyId) == "string" and #lobbyId > 0)
    T.eq(modA.net.currentLobby(), lobbyId)
    T.eq(modA.net.getLobbyOwner(), "76561198000000001")

    T.eq(modA.net.inviteOverlay(), true)
    T.eq(#peerA.invites, 1)
    T.eq(peerA.invites[1], lobbyId)

    T.eq(modA.net.setLobbyData("seed", "4242"), true)
    T.eq(modA.net.getLobbyData("seed"), "4242")
    mockNet.pumpAll()
    T.eq(eventsA[#eventsA].type, "lobbyDataUpdated")
    T.eq(eventsA[#eventsA].key, "seed")
    T.eq(eventsA[#eventsA].value, "4242")

    T.eq(modB.net.joinLobby(lobbyId), true)
    mockNet.pumpAll()
    T.eq(eventsB[1].type, "lobbyJoined")
    T.eq(eventsB[1].ok, true)
    T.eq(eventsB[1].lobbyId, lobbyId)
    T.eq(modB.net.getLobbyData("seed"), "4242")

    T.eq(eventsA[#eventsA].type, "memberJoined")
    T.eq(eventsA[#eventsA].memberId, "76561198000000002")
    T.eq(eventsA[#eventsA].name, "Bob")

    local members = modA.net.getLobbyMembers()
    T.eq(#members, 2)
    T.eq(members[1].id, "76561198000000001")
    T.eq(members[1].isOwner, true)
    T.eq(members[1].isLocal, true)
    T.eq(members[2].id, "76561198000000002")
    T.eq(members[2].isOwner, false)
    T.eq(members[2].isLocal, false)

    -- Lobby data updates propagate to both members
    T.eq(modA.net.setLobbyData("round", "3"), true)
    mockNet.pumpAll()
    T.eq(eventsB[#eventsB].type, "lobbyDataUpdated")
    T.eq(eventsB[#eventsB].key, "round")
    T.eq(eventsB[#eventsB].value, "3")

    -- Leaving fires memberLeft on remaining member
    T.eq(modB.net.leaveLobby(), true)
    mockNet.pumpAll()
    T.eq(eventsA[#eventsA].type, "memberLeft")
    T.eq(eventsA[#eventsA].memberId, "76561198000000002")
    T.eq(modB.net.currentLobby(), nil)
end)

T.test("net: per-mod channel namespacing isolates mods and enforces payload bounds", function()
    local mockNet = netMod.createMockNetwork()
    local peerA = mockNet.addPeer("76561198000000001", "Alice")
    local peerB = mockNet.addPeer("76561198000000002", "Bob")

    -- Two distinct mods running on each peer share one router per peer.
    local sharedA, sharedB = {}, {}
    local _, alphaA = makeMod("ModAlpha", { netBackend = peerA.backend }, sharedA)
    local _, betaA  = makeMod("ModBeta",  { netBackend = peerA.backend }, sharedA)
    local _, alphaB = makeMod("ModAlpha", { netBackend = peerB.backend }, sharedB)
    local _, betaB  = makeMod("ModBeta",  { netBackend = peerB.backend }, sharedB)

    local gotAlpha, gotBeta = {}, {}
    alphaB.net.onMessage("ping", function(from, body, meta)
        gotAlpha[#gotAlpha + 1] = { from = from, body = body, ch = meta.channel, reliable = meta.reliable }
    end)
    betaB.net.onMessage("ping", function(from, body, meta)
        gotBeta[#gotBeta + 1] = { from = from, body = body, ch = meta.channel, reliable = meta.reliable }
    end)

    T.eq(peerB.acceptSessions, true)
    T.eq(alphaA.net.send("76561198000000002", "ping", "from-alpha", { reliable = true }), true)
    T.eq(betaA.net.send("76561198000000002", "ping", "from-beta", { reliable = false }), true)
    mockNet.pumpAll()

    T.eq(#gotAlpha, 1)
    T.eq(gotAlpha[1].from, "76561198000000001")
    T.eq(gotAlpha[1].body, "from-alpha")
    T.eq(gotAlpha[1].ch, "ping")
    T.eq(gotAlpha[1].reliable, true)

    T.eq(#gotBeta, 1)
    T.eq(gotBeta[1].body, "from-beta")
    T.eq(gotBeta[1].reliable, false)

    -- Payload bounds and validation
    local maxOk = alphaA.net.send("76561198000000002", "ping", string.rep("x", alphaA.net.maxPayloadBytes))
    T.eq(maxOk, true)
    local overOk, overErr = alphaA.net.send("76561198000000002", "ping", string.rep("x", alphaA.net.maxPayloadBytes + 1))
    T.eq(overOk, false)
    T.contains(overErr, "max size")
    local badPeer, peerErr = alphaA.net.send("not-a-steam-id", "ping", "hi")
    T.eq(badPeer, false)
    T.contains(peerErr, "SteamID64")
    local badCh, chErr = alphaA.net.send("76561198000000002", "", "hi")
    T.eq(badCh, false)
    T.contains(chErr, "non-empty")

    -- Broadcast reaches other lobby members only
    T.eq(alphaA.net.createLobby({ maxMembers = 2 }), true)
    mockNet.pumpAll()
    local lid = alphaA.net.currentLobby()
    T.eq(alphaB.net.joinLobby(lid), true)
    mockNet.pumpAll()
    local sentCount = alphaA.net.broadcast("ping", "hello-lobby")
    T.eq(sentCount, 1)
    mockNet.pumpAll()
    T.eq(gotAlpha[#gotAlpha].body, "hello-lobby")
    T.eq(alphaA.net.closeSession("76561198000000002"), true)
    T.eq(#peerA.closedSessions, 1)
end)

T.test("net: automatic cleanup leaves lobby and unregisters listeners on mod disable", function()
    local mockNet = netMod.createMockNetwork()
    local peerA = mockNet.addPeer("76561198000000001", "Alice")
    local peerB = mockNet.addPeer("76561198000000002", "Bob")

    local sharedA = {}
    local rec1, mod1 = makeMod("OwnerOne", { netBackend = peerA.backend }, sharedA)
    local rec2, mod2 = makeMod("OwnerTwo", { netBackend = peerA.backend }, sharedA)
    local _, remote = makeMod("OwnerOne", { netBackend = peerB.backend })

    local hits1, evHits1 = 0, 0
    mod1.net.on("lobbyDataUpdated", function() evHits1 = evHits1 + 1 end)
    mod1.net.onMessage("chat", function() hits1 = hits1 + 1 end)
    T.eq(peerA.acceptSessions, true)

    T.eq(mod1.net.createLobby({ maxMembers = 4 }), true)
    mockNet.pumpAll()
    local lid = mod1.net.currentLobby()
    T.truthy(lid ~= nil)
    -- Second mod also claims the same lobby
    T.eq(mod2.net.joinLobby(lid), true)
    mockNet.pumpAll()

    -- Disabling mod1 unregisters its handlers, turns off session acceptance, but keeps lobby alive for mod2
    local okClean1, err1 = disableMod(rec1)
    T.eq(okClean1, true, tostring(err1))
    T.eq(peerA.acceptSessions, false)
    T.eq(mod2.net.currentLobby(), lid)

    -- Incoming packets for mod1 are dropped cleanly after disable
    T.eq(remote.net.send("76561198000000001", "chat", "after-disable"), true)
    T.eq(mod2.net.setLobbyData("k", "v"), true)
    mockNet.pumpAll()
    T.eq(hits1, 0)
    T.eq(evHits1, 0)

    -- Disabling the last lobby owner automatically leaves the lobby
    local okClean2, err2 = disableMod(rec2)
    T.eq(okClean2, true, tostring(err2))
    T.eq(peerA.currentLobby, nil)
end)

T.test("net: handler errors are isolated and do not break sibling listeners", function()
    local mockNet = netMod.createMockNetwork()
    local peerA = mockNet.addPeer("76561198000000001", "Alice")
    local peerB = mockNet.addPeer("76561198000000002", "Bob")

    local _, modA = makeMod("IsoMod", { netBackend = peerA.backend })
    local _, modB = makeMod("IsoMod", { netBackend = peerB.backend })

    local okRan = false
    modB.net.onMessage("chan", function() error("boom in listener 1") end)
    modB.net.onMessage("chan", function(_, body)
        if body == "hi" then okRan = true end
    end)

    T.eq(modA.net.send("76561198000000002", "chan", "hi"), true)
    modB.net.poll()
    T.eq(okRan, true)
end)

T.test("net: 2-peer lobby ping/pong and state broadcast cycle", function()
    local mockNet = netMod.createMockNetwork()
    local peerA = mockNet.addPeer("76561198000000001", "Host")
    local peerB = mockNet.addPeer("76561198000000002", "Guest")

    local _, modA = makeMod("PingSyncTest", { netBackend = peerA.backend })
    local _, modB = makeMod("PingSyncTest", { netBackend = peerB.backend })

    local pongs = {}
    local function wire(Mod)
        local seq = 0
        Mod.net.on("lobbyCreated", function(ev)
            if ev.ok then Mod.net.setLobbyData("mod", Mod.id .. "@" .. Mod.version) end
        end)
        Mod.net.on("memberJoined", function(ev)
            seq = seq + 1
            Mod.net.send(ev.memberId, "ping", Mod.util.json.encode({ kind = "ping", seq = seq }), { reliable = true })
        end)
        Mod.net.onMessage("ping", function(peerId, payload)
            local msg = Mod.util.json.decode(payload)
            if msg.kind == "ping" then
                Mod.net.send(peerId, "ping", Mod.util.json.encode({ kind = "pong", seq = msg.seq }), { reliable = true })
            elseif msg.kind == "pong" then
                pongs[#pongs + 1] = { from = Mod.net.personaName(peerId), seq = msg.seq }
            end
        end)
    end
    wire(modA)
    wire(modB)

    T.eq(modA.net.createLobby({ type = "friends", maxMembers = 2 }), true)
    mockNet.pumpAll()
    local lid = modA.net.currentLobby()
    T.truthy(lid ~= nil)
    T.eq(modA.net.getLobbyData("mod"), "PingSyncTest@1.0.0")

    T.eq(modB.net.joinLobby(lid), true)
    mockNet.pumpAll()
    mockNet.pumpAll()
    mockNet.pumpAll()

    T.eq(#pongs, 1)
    T.eq(pongs[1].from, "Guest")
    T.eq(pongs[1].seq, 1)
end)
