---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.net` and the native `PndmNet` global.
-- Guide: docs/api/net.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.LobbyType "private"|"friends"|"public"|"invisible"

---@alias Pndm.NetEventName
---| "lobbyCreated"
---| "lobbyJoined"
---| "memberJoined"
---| "memberLeft"
---| "lobbyDataUpdated"
---| "sessionFailed"

---@class Pndm.CreateLobbyOptions
---@field type? Pndm.LobbyType lobby visibility (default `"friends"`)
---@field maxMembers? integer lobby member limit in `2..250` (default `4`)

---@class Pndm.NetSendOptions
---@field reliable? boolean true for reliable ordered delivery (default `true`), false for unreliable
---@field noNagle? boolean disable Nagle batching for low-latency packets
---@field noDelay? boolean drop immediately instead of queueing when unreliable

---@class Pndm.LobbyMember
---@field id string SteamID64 as a decimal string
---@field name string Steam persona name (or SteamID64 fallback)
---@field isOwner boolean true if this member owns the lobby
---@field isLocal boolean true if this member is the local user

---@class Pndm.NetStatus
---@field available boolean true when Steamworks is attached and the user is logged on
---@field reason? string human-readable reason when `available` is false
---@field dllLoaded boolean true when `steam_api64.dll` is loaded in the game process
---@field pipeActive boolean true when the game has initialized a Steam pipe and user handle
---@field loggedOn boolean true when `ISteamUser::BLoggedOn` reports true
---@field steamId? string local user's SteamID64 as a decimal string
---@field personaName? string local user's Steam persona name
---@field appId? integer active Steam AppID
---@field lobbyId? string current lobby SteamID64 if joined
---@field overlayEnabled boolean true when the Steam overlay is available
---@field relayStatus? integer Valve SDR relay availability code (`ESteamNetworkingAvailability`)

---@class Pndm.NetEvent
---@field type Pndm.NetEventName
---@field ok? boolean present on `lobbyCreated` and `lobbyJoined`
---@field lobbyId? string lobby SteamID64
---@field ownerId? string lobby owner SteamID64
---@field memberId? string member SteamID64 on `memberJoined` / `memberLeft`
---@field name? string member persona name on `memberJoined` / `memberLeft`
---@field key? string updated metadata key on `lobbyDataUpdated`
---@field value? string|nil updated metadata value (`nil` when deleted) on `lobbyDataUpdated`
---@field locked? boolean present on `lobbyJoined`
---@field result? integer Steam `EResult` on `lobbyCreated`
---@field response? integer Steam `EChatRoomEnterResponse` on `lobbyJoined`
---@field peerId? string remote peer SteamID64 on `sessionFailed`
---@field reason? string failure description when `ok == false` or on `sessionFailed`

---@class Pndm.NetMessageMeta
---@field channel string mod-local channel name
---@field reliable boolean whether the packet arrived with reliable delivery
---@field receivedUsec? integer Steam networking receive timestamp in microseconds

---Per-mod Steamworks Lobbies and P2P packet transport (`Mod.net`).
---Channels are automatically namespaced per mod; lobbies and listeners clean up
---automatically on mod disable or hot reload.
---@class Pndm.Net
---@field maxPayloadBytes integer maximum user payload size per message (65536 bytes)
---@field available fun(): boolean, string|nil true when Steam networking is ready; otherwise false and a reason
---@field status fun(): Pndm.NetStatus detailed diagnostic status of the Steamworks attachment
---@field localId fun(): string|nil local user's SteamID64 string, or nil when unavailable
---@field personaName fun(peerId?: string|integer): string|nil local user or friend Steam persona name
---@field createLobby fun(opts?: Pndm.CreateLobbyOptions): boolean, string|nil start creating a Steam lobby (result arrives on `lobbyCreated`)
---@field joinLobby fun(lobbyId: string|integer): boolean, string|nil start joining a Steam lobby by SteamID64 (result arrives on `lobbyJoined`)
---@field leaveLobby fun(): boolean, string|nil leave the current Steam lobby and close peer sessions
---@field currentLobby fun(): string|nil current lobby SteamID64 string, or nil
---@field inviteOverlay fun(): boolean, string|nil open Steam's lobby invite overlay for the current lobby
---@field getLobbyMembers fun(): Pndm.LobbyMember[], string|nil list current lobby members
---@field getLobbyOwner fun(): string|nil SteamID64 string of the current lobby owner, or nil
---@field setLobbyData fun(key: string, val: string|number|boolean|nil): boolean, string|nil set or delete (`val = nil`) a lobby metadata entry
---@field getLobbyData fun(key: string): string|nil read a lobby metadata entry
---@field on fun(event: Pndm.NetEventName, fn: fun(ev: Pndm.NetEvent)): fun() subscribe to a lobby or session event; returns an unsubscribe function
---@field send fun(peerId: string|integer, channel: string|integer, payload: string, opts?: Pndm.NetSendOptions): boolean, string|nil send a bounded payload on a mod-namespaced P2P channel
---@field broadcast fun(channel: string|integer, payload: string, opts?: Pndm.NetSendOptions): integer, string|nil send a payload to every other member in the current lobby; returns peers reached
---@field onMessage fun(channel: string|integer, fn: fun(peerId: string, payload: string, meta: Pndm.NetMessageMeta)): fun() receive packets on a mod-namespaced P2P channel; returns an unsubscribe function
---@field closeSession fun(peerId: string|integer): boolean close the P2P session with one peer
---@field poll fun(): integer pump pending Steam events and packets immediately; returns items delivered

---Low-level native Steamworks bridge shared across all mods.
---Prefer `Mod.net` for automatic channel namespacing and automatic cleanup.
---@class Pndm.NetNative
---@field maxWirePayloadBytes integer hard native wire payload cap
---@field available fun(): boolean, string|nil
---@field status fun(): Pndm.NetStatus
---@field localId fun(): string|nil
---@field personaName fun(steamId?: string|integer): string|nil
---@field createLobby fun(opts?: Pndm.CreateLobbyOptions): boolean, string|nil
---@field joinLobby fun(lobbyId: string|integer): boolean, string|nil
---@field leaveLobby fun(): boolean, string|nil
---@field currentLobby fun(): string|nil
---@field inviteOverlay fun(lobbyId?: string|integer): boolean, string|nil
---@field getLobbyMembers fun(lobbyId?: string|integer): Pndm.LobbyMember[]|nil, string|nil
---@field getLobbyOwner fun(lobbyId?: string|integer): string|nil
---@field setLobbyData fun(key: string, val: string|number|boolean|nil): boolean, string|nil
---@field getLobbyData fun(key: string, lobbyId?: string|integer): string|nil
---@field send fun(peerId: string|integer, channel: integer, payload: string, opts?: Pndm.NetSendOptions): boolean, string|nil
---@field closeSession fun(peerId: string|integer): boolean
---@field poll fun(channels?: integer[]): { events: Pndm.NetEvent[], messages: table[] }
---@field setAcceptSessions fun(enabled: boolean): boolean
---@field setPumpCallback fun(fn?: fun(batch: { events: Pndm.NetEvent[], messages: table[] })): boolean

---@type Pndm.NetNative
---@diagnostic disable-next-line: missing-fields
PndmNet = {}
