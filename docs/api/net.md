# Steamworks Lobbies & P2P Networking (`Mod.net`)

`Mod.net` exposes the game's already-initialized Steamworks runtime (`steam_api64.dll`) to Lua mods for Steam Lobbies and peer-to-peer packet transport over Valve's Steam Datagram Relay (SDR). Mods can build online co-op, spectator, or shared-seed multiplayer experiences without shipping custom native DLLs.

The native bridge (`PndmNet`) attaches dynamically to `steam_api64.dll` via `GetModuleHandleA` and flat C API exports and never calls `SteamAPI_Init` a second time. When Steam is absent, offline, uninitialized, or running in unit tests, every call fails soft without raising or crashing.

## Availability & Diagnostics

- `Mod.net.available()` — returns `true, nil` when `steam_api64.dll` is loaded, the game's Steam pipe is initialized, and the user is logged on; otherwise `false, reason`.
- `Mod.net.status()` — returns a diagnostic table `{ available, reason, dllLoaded, pipeActive, loggedOn, steamId, personaName, appId, lobbyId, overlayEnabled, relayStatus }`.
- `Mod.net.localId()` — returns the local user's SteamID64 as a decimal string, or `nil` when unavailable.
- `Mod.net.personaName(peerId?)` — returns the local user's Steam display name, or a peer's persona name when `peerId` is passed.

All SteamIDs (`lobbyId`, `peerId`, `ownerId`, `localId`) are returned as decimal strings to avoid 53-bit IEEE-754 precision loss in JSON or numeric conversions. Functions accept either decimal strings or integers.

```lua
-- run
local ok, reason = Mod.net.available()
if not ok then
    Mod.log.info("Steam networking offline: %s", tostring(reason))
end
local st = Mod.net.status()
assert(type(st) == "table" and st.available == ok)
```

## Steam Lobbies

- `Mod.net.createLobby(opts?)` — queues creation of a Steam lobby (`opts = { type = "private"|"friends"|"public"|"invisible", maxMembers = 2..250 }`; defaults to `"friends"`, `4`). Completion arrives on the `"lobbyCreated"` event.
- `Mod.net.joinLobby(lobbyId)` — queues joining an existing lobby by SteamID64. Completion arrives on `"lobbyJoined"`.
- `Mod.net.leaveLobby()` — leaves the current lobby and closes active P2P sessions with lobby peers.
- `Mod.net.currentLobby()` — returns the active lobby SteamID64 string, or `nil`.
- `Mod.net.inviteOverlay()` — opens the Steam overlay invite dialog for the current lobby.
- `Mod.net.getLobbyMembers()` — returns an array of `{ id, name, isOwner, isLocal }` entries for the active lobby (empty table when not in a lobby).
- `Mod.net.getLobbyOwner()` — returns the lobby owner's SteamID64 string, or `nil`.
- `Mod.net.setLobbyData(key, val)` — sets a lobby metadata key/value pair (pass `nil` to delete the key). Only the lobby owner can update lobby metadata on Steam.
- `Mod.net.getLobbyData(key)` — reads a lobby metadata string, or `nil` if unset.

### Lobby Events

Subscribe with `Mod.net.on(event, fn)`, which returns an `off()` unsubscribe function:

| Event | Payload fields |
|---|---|
| `"lobbyCreated"` | `{ type, ok, lobbyId?, ownerId?, result, reason? }` |
| `"lobbyJoined"` | `{ type, ok, lobbyId?, ownerId?, locked, response, reason? }` |
| `"memberJoined"` | `{ type, lobbyId, memberId, name }` |
| `"memberLeft"` | `{ type, lobbyId, memberId, name }` |
| `"lobbyDataUpdated"` | `{ type, lobbyId, key?, value? }` (`value == nil` when deleted) |
| `"sessionFailed"` | `{ type, peerId, reason }` |

```lua
local offCreated = Mod.net.on("lobbyCreated", function(ev)
    if not ev.ok then
        Mod.log.warn("CreateLobby failed: %s", tostring(ev.reason))
        return
    end
    Mod.log.info("Lobby ready: %s (owner=%s)", ev.lobbyId, tostring(Mod.net.getLobbyOwner()))
    Mod.net.setLobbyData("mode", "coop")
    Mod.net.inviteOverlay()
end)

Mod.net.on("memberJoined", function(ev)
    Mod.log.info("%s (%s) joined lobby %s", ev.name, ev.memberId, ev.lobbyId)
    Mod.log.info("Current mode: %s", tostring(Mod.net.getLobbyData("mode")))
end)

Mod.net.createLobby({ type = "friends", maxMembers = 2 })
```

## P2P Packet Messaging

Packets use `ISteamNetworkingMessages` over Valve's SDR relay (no port forwarding required) and are pumped on the game thread automatically every frame.

- `Mod.net.send(peerId, channel, payload, opts?)` — sends a string/byte `payload` (bounded to `Mod.net.maxPayloadBytes`, 65,536 bytes) to `peerId` on a mod-namespaced `channel` (string or non-negative integer).
  - `opts.reliable` (default `true`): reliable ordered delivery (`true`) or unreliable datagram (`false`).
  - `opts.noNagle` (default `false`): disable Nagle buffering.
  - `opts.noDelay` (default `false`): drop immediately instead of buffering when unreliable.
- `Mod.net.broadcast(channel, payload, opts?)` — sends a payload to every other member in the current lobby; returns `(sentCount, lastErr)`.
- `Mod.net.onMessage(channel, fn)` — registers `fn(peerId, payload, meta)` for packets on this mod's `channel` (`meta = { channel, reliable, receivedUsec }`). Returns an `off()` unsubscribe function.
- `Mod.net.closeSession(peerId)` — closes the P2P session with one peer.
- `Mod.net.poll()` — immediately pumps pending native events and messages on the current tick and returns the number of callbacks delivered. Normally unnecessary in live gameplay because the loader pumps on every tick, but useful in unit tests or tight synchronization loops.

### Channel Namespacing & Lifecycle Cleanup

- Every `Mod.net.send` / `Mod.net.broadcast` / `Mod.net.onMessage` channel is automatically namespaced to `<Mod.id>:<channel>` in a binary-safe wire frame. Two mods can both use channel `"sync"` or `"ping"` without colliding.
- Every `Mod.net.on`, `Mod.net.onMessage`, `Mod.net.createLobby`, and `Mod.net.joinLobby` call is tracked under mod ownership: when a mod is disabled or hot-reloaded, its event/message handlers are unregistered and the lobby is automatically left if no other enabled mod holds it.

```lua
local offPing = Mod.net.onMessage("ping", function(peerId, payload, meta)
    local msg = Mod.util.json.decode(payload)
    if msg and msg.kind == "ping" then
        Mod.net.send(peerId, "ping", Mod.util.json.encode({ kind = "pong", seq = msg.seq }), { reliable = true })
    end
end)

Mod.net.broadcast("ping", Mod.util.json.encode({ kind = "ping", seq = 1 }), { reliable = false })
```

## Offline Testing & `PndmNet`

In unit tests (without the game or Steam), `Mod.net` fails soft automatically (`Mod.net.available()` returns `false, reason`). To test multi-peer flows offline, `require("api.net").createMockNetwork()` provides an in-memory Steam lobby and P2P router that can be injected via `api.netBackend` or `_G.PndmNet`.

Low-level code can also access the process-wide `PndmNet` global directly, though mods should prefer `Mod.net` so channel namespacing and automatic cleanup stay enforced.
