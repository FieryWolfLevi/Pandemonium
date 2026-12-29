# Localhost Event Bridge (`Mod.bridge`)

Runnable example: [LocalBridgeOverlay](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/LocalBridgeOverlay).

`Mod.bridge` is an **opt-in, localhost-only** event bridge for external overlays, stream tools and
chat-integration helpers running on the same machine. The game broadcasts structured JSON events to
connected local clients and delivers bounded JSON messages from those clients back to Lua on the game
thread. It uses newline-delimited JSON (NDJSON) over a TCP socket bound strictly to `127.0.0.1`.

The bridge is **disabled by default**. Nothing listens unless `config/state.json` explicitly opts in:

```json
{
  "localBridge": {
    "enabled": true,
    "port": 17321
  }
}
```

- `enabled` must be the JSON boolean `true`; missing, `false`, `"true"`, `1` or any other value keeps
  the bridge off.
- `port` is optional and defaults to `17321`. When present it must be an integer in `1..65535`;
  an invalid port keeps the bridge disabled (it does not fall back to another port).
- The loader reads `config/state.json` at startup. Changing the setting takes effect on the next
  launch. Saving `state.json` from the mods menu preserves the `localBridge` object and its values.
- A bind failure (for example the port is already in use) fails soft: `Mod.bridge.available()` returns
  `false, reason`, no listener exists, and the game keeps running without a bridge.

## Security notes

- **Loopback only.** The native server binds `127.0.0.1` and never `0.0.0.0` or a LAN interface.
  Accepted peers are also checked for a loopback address.
- **No authentication.** Loopback TCP has no user or process authentication. Any process on the local
  machine that can connect to `127.0.0.1:<port>` can subscribe to events and send messages. Treat every
  incoming message as untrusted input and validate `data` before acting on it. Do not expose
  destructive actions, file access, shell execution or credentials through bridge commands.
- **Bounded frames.** A JSON frame is limited to `Mod.bridge.maxFrameBytes` (65,536 bytes, excluding
  the newline). Oversized or malformed incoming frames are rejected with an error frame and that
  connection is closed; the bridge and other clients keep running. Outgoing events that would exceed
  the frame limit are rejected.
- **Bounded clients and queues.** At most 32 clients connect at once (`PndmBridge.maxClients`).
  Incoming messages wait in a bounded queue (1,024) and a slow client whose outgoing queue exceeds
  256 KiB is disconnected rather than growing memory without limit.
- **Bounded per-tick game-thread work.** One shared weighted work allowance (deterministic units,
  not wall time) belongs to the live Lua host/game thread and is reset once at the start of each
  game-thread tick, before deferred/timer callbacks, `pump_net()` and `pump_bridge()`. Accept/read/
  write/framing and outgoing event fan-out are resumable round-robin phases: one bounded quantum
  per eligible client/phase, and the cursor resumes on the next tick instead of at client zero.
  At most 4 KiB is read or written per syscall. While any allowance remains one bounded item may
  be consumed atomically (a 4 KiB read/write, one frame up to `maxFrameBytes`, or one bounded JSON
  frame); at zero allowance remaining work stays pending for the next tick. Calls outside a tick
  (direct `PndmBridge.emit`/`poll`, `Mod.bridge.emit`/`poll`, callbacks or nested polls) consume
  the current epoch without resetting it. `Mod.bridge.poll()` never resets the allowance.
  When Lua handlers are deferred into the router's pending FIFO, the production
  game-thread tick pump invokes the Lua pump callback even when the native
  batch is empty (a quiescent dispatch call), charging that callback start
  against the current epoch and preserving FIFO/deferral when the allowance
  stops. It does not require a new native client message or an explicit
  `Mod.bridge.poll()` to resume pending handlers.
- **Framing and backpressure.** The frame cap is enforced before blank classification at every
  chunk boundary: whitespace-only frames within the cap are ignored, whitespace-only frames above
  the cap are rejected as oversized, and blank/oversized counters follow the final classification.
  Complete content of exactly `maxFrameBytes` bytes plus a trailing `\r` is neither accepted nor
  rejected until the next byte or EOF: following `\n` accepts, any other byte rejects, and EOF
  discards the incomplete tail without synthesizing a newline. Buffered complete lines are framed
  and delivered without another socket read (all complete buffered lines are drained before the
  next read attempt). EOF reads are draining input until buffered complete lines are handled and
  output is flushed/failed; only then is that client removed. A client ID is
  never reused and pending event recipient IDs are not retargeted after a disconnect.
- **Deferral is not loss.** Exhausting the allowance for an explicit `emit` returns
  `false, reason` before accepting or queueing the event. With a positive allowance an event may
  be accepted while its fan-out or socket write waits for the next tick. Budget deferral leaves
  `messagesDropped` and `clientsRejected` unchanged and adds explicit `messagesDeferred`,
  `pollDeferred`, `eventFramesDeferred` and `callbacksDeferred` counters. `messagesDeferred`
  counts unique incoming messages left queued by budget exhaustion (counted once while they remain
  pending, not re-counted by a second internal inbox drain or a later zero-budget poll);
  `pollDeferred` counts poll calls that left native inbox work for the next tick once per poll
  call; `eventFramesDeferred` counts unique accepted recipient frames deferred at least once;
  `callbacksDeferred` counts each pending Lua handler start once while deferred (repeated
  zero-budget polls do not recount it). `messagesDelivered` counts incoming messages removed from
  the native inbox for the Lua pump, not Lua handler invocations; use `callbacksStarted`,
  `callbacksFailed`, `callbacksRetiredSkipped`, `callbacksDeferred` and the other measured counters
  in `Mod.bridge.status()` for Lua dispatch accounting. A handler that is unsubscribed or disabled
  before its snapshot turn is counted as retired-skipped even when the allowance is exhausted,
  distinct from budget deferral.
- **Retired handlers.** Each subscription has a permanent identity, and each queued message
  captures its handler snapshot when it enters the router FIFO. `off()` and mod disable/reload
  retire snapshot entries immediately; a snapshot handler skipped later is counted in
  `callbacksRetiredSkipped` without charging an exhausted handler-start allowance. Disabling and
  re-enabling a mod does not revive old snapshot entries, and a new generation never receives a
  message already queued for the old one. A nested `Mod.bridge.poll()` from a handler appends its
  messages after the already pending batch and shares the same epoch allowance.
- **Topics are bounded and validated.** Local topics are 1..128 bytes (`maxTopicBytes`), namespaced
  topics are at most 192 bytes (`maxNamespaceBytes`), and control characters (including NUL and
  newlines) are rejected.
- **Bounded isolates external access.** This is not a network service, has no TLS and must not be
  exposed through port forwarding, reverse proxies or firewall rules.

## Wire Protocol (NDJSON)

Both directions use one compact JSON object per line, terminated by `\n`.

Game to client (`Mod.bridge.emit`):

```json
{"type":"event","topic":"MyMod:state","data":{"coins":42,"round":3}}
```

Client to game (`Mod.bridge.onMessage`):

```json
{"type":"message","topic":"MyMod:command","data":{"kind":"pause"}}
```

- `type` is required and must be `"message"` from clients. `data` is optional and defaults to `null`.
- `topic` is a string. Incoming topics use the same `<Mod.id>:<topic>` namespace as outgoing events.
- Blank lines are ignored; `\r\n` line endings are accepted.
- Invalid JSON, unsupported frame types, missing/invalid topics and oversized frames receive
  `{"type":"error","error":"..."}` and close that client connection. Other clients are unaffected.
- The server handles socket I/O non-blockingly on the game thread; incoming messages are delivered to
  Lua by the existing deferred tick pump, and callbacks run on the game thread.

## Availability & Diagnostics

- `Mod.bridge.available()` — returns `true, nil` when the bridge is enabled and listening on
  `127.0.0.1`; otherwise returns `false, reason`. It also fails soft (`false, reason`) in unit tests
  or when `PndmBridge` is absent.
- `Mod.bridge.status()` — returns a diagnostic table: `{ available, enabled, listening, address, port,
  clients, framesReceived, messagesReceived, messagesDelivered, eventsEmitted, eventFramesQueued,
  oversizedRejected, invalidRejected, clientsRejected, messagesDropped, blankFrames,
  framingScannedBytes, jsonParses, jsonEncodes, jsonConversions, acceptAttempts, acceptRetries,
  readAttempts, readRetries, readBytes, writeAttempts, writeRetries, writeBytes, setupFailures,
  messagesDeferred, pollDeferred, eventFramesDeferred, tickEpoch, budgetLimit, budgetRemaining,
  budgetTicks, budgetDenials, budgetExhaustions, callbacksStarted, callbacksDeferred,
  callbacksRetiredSkipped, callbacksFailed, subscriptions, reason }`.
  `subscriptions` is this mod's active `onMessage` count. `callbacksStarted`,
  `callbacksDeferred`, `callbacksRetiredSkipped` and `callbacksFailed` are router-wide (shared
  by mods using the same router).

```lua
-- run
local ok, reason = Mod.bridge.available()
if not ok then
    Mod.log.info("Local bridge off: %s", tostring(reason))
end
local st = Mod.bridge.status()
assert(type(st) == "table" and st.available == ok)
```

## Emitting Events

- `Mod.bridge.emit(topic, data?)` — JSON-encodes `data` (tables, strings, numbers, booleans; `nil`
  becomes `null`) and broadcasts `{"type":"event","topic":"<Mod.id>:<topic>","data":...}` to every
  connected client. Returns `true, nil` when accepted (including when no client is connected, or
  when a positive allowance accepts the event and its fan-out/socket write is deferred), or
  `false, reason` when the mod is disabled, the topic/data is invalid, the frame is too large or
  the shared work allowance is already exhausted before acceptance (backpressure, not an invalid
  frame). Encoding and dispatch are charged against the same per-tick allowance; a partially
  encoded payload is not emitted.

```lua
if Mod.bridge.available() then
    Mod.bridge.emit("state", { round = 3, coins = 42 })
end
```

## Receiving Client Messages

- `Mod.bridge.onMessage(topic, fn)` — subscribes to incoming `{"type":"message","topic":"<Mod.id>:<topic>",
  "data":...}` frames. `fn(data, meta)` runs on the game thread with:
  - `data`: decoded JSON value (`nil` when the client sent `null` or omitted `data`).
  - `meta`: `{ modId, topic, namespacedTopic, clientId, frameBytes }`.
  Returns an idempotent `off()` unsubscribe function. Calling `onMessage` with a non-function callback
  or invalid topic raises an argument error.

```lua
local off = Mod.bridge.onMessage("command", function(data, meta)
    if type(data) == "table" and data.kind == "ping" then
        Mod.bridge.emit("pong", { seq = data.seq, clientId = meta.clientId })
    end
end)
-- later: off()
```

- Handler errors are logged and isolated; sibling handlers and other mods still receive the message.
- `Mod.bridge.poll()` — pumps pending incoming messages immediately using the current shared
  allowance and returns the number of Lua callbacks delivered. At zero allowance it returns `0`
  without resetting the epoch; a positive allowance may deliver fewer callbacks and leave the rest
  pending for the next tick. Normally unnecessary because the loader pumps on every game tick.
  Nested polls append their batch after already pending messages; the outer dispatch delivers in
  FIFO order.

## Namespacing & Lifecycle Cleanup

- Every `Mod.bridge.emit` topic becomes `<Mod.id>:<topic>`, and `onMessage` matches only frames whose
  `topic` is `<Mod.id>:<topic>`. Two mods can both use `"command"` or `"state"` without colliding.
- Every `onMessage` subscription is tracked under mod ownership. When a mod is disabled or
  hot-reloaded, its subscriptions are removed automatically and later client messages do not reach its
  handlers. Removing one subscription explicitly leaves the mod's other subscriptions and unrelated
  mods untouched.

## Low-Level `PndmBridge`

`PndmBridge` is the process-wide native table behind `Mod.bridge`. Prefer `Mod.bridge` so topics stay
namespaced and cleanup stays automatic. Low-level code can call `PndmBridge.available()`,
`PndmBridge.status()`, `PndmBridge.emit(namespacedTopic, dataJson)`, `PndmBridge.poll()`,
`PndmBridge.setPumpCallback(fn)`, and the diagnostic `PndmBridge.threadId()`. Constants:
`maxFrameBytes`, `maxTopicBytes`, `maxNamespaceBytes`, `maxClients`, `defaultPort`.

Raw `PndmBridge.poll()` keeps its consumption contract: it removes bounded messages from the
native inbox (and any earlier polled-but-deferred batch) and returns `{ messages = ... }`
immediately without running `Mod.bridge` handlers. It shares the same allowance and does not
reset it; pending-batch delivery/conversion is charged to the current epoch, and at zero
allowance it returns an empty batch and leaves messages queued. Calling raw poll from a script
handler can therefore consume messages before a later `Mod.bridge` dispatch.

`PndmBridge._spend(units)` and `PndmBridge._setPendingWork(pending)` are internal
accounting hooks used by `Mod.bridge` and offline tests to share the tick allowance
and the pending-handler hint; they are not public mod APIs.
