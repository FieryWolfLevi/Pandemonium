-- Public PandemoniumAPI - semver + deprecation policy apply.
-- api.bridge: Mod.bridge - opt-in localhost event bridge (newline-delimited JSON).
-- Wraps the native `PndmBridge` global with per-mod topic namespacing,
-- game-thread message delivery and A5 cleanup on mod disable/reload.
local log = require("core.log")
local ownership = require("core.ownership")
local json = require("core.json")

local B = {}

local MAX_FRAME_BYTES = 65536
local MAX_TOPIC_BYTES = 128
local MAX_NAMESPACE_BYTES = 192

local OFFLINE_REASON = "local bridge is disabled or unavailable (PndmBridge)"
local BUDGET_REASON = "local bridge work budget exhausted; retry on the next tick"
local DEFAULT_TICK_BUDGET = 1048576

local function chargeBackend(backend, units)
    if type(backend) ~= "table" then return true end
    local spend = backend._spend
    if type(spend) ~= "function" then return true end
    local ok, result = pcall(spend, units or 1)
    if not ok then return true end
    return result ~= false
end

local function offlineStatus()
    return {
        available = false, enabled = false, listening = false,
        address = nil, port = nil, clients = 0,
        framesReceived = 0, messagesReceived = 0, messagesDelivered = 0,
        eventsEmitted = 0, eventFramesQueued = 0,
        oversizedRejected = 0, invalidRejected = 0, clientsRejected = 0,
        messagesDropped = 0, blankFrames = 0, framingScannedBytes = 0,
        jsonParses = 0, jsonEncodes = 0, jsonConversions = 0,
        acceptAttempts = 0, acceptRetries = 0, readAttempts = 0, readRetries = 0,
        readBytes = 0, writeAttempts = 0, writeRetries = 0, writeBytes = 0,
        setupFailures = 0, messagesDeferred = 0, pollDeferred = 0,
        eventFramesDeferred = 0, tickEpoch = 0, budgetLimit = 0,
        budgetRemaining = 0, budgetTicks = 0, budgetDenials = 0,
        budgetExhaustions = 0, callbacksStarted = 0, callbacksDeferred = 0,
        callbacksRetiredSkipped = 0, callbacksFailed = 0, subscriptions = 0,
        reason = OFFLINE_REASON,
    }
end

local OFFLINE_BACKEND = {
    available = function() return false, OFFLINE_REASON end,
    status = offlineStatus,
    emit = function() return false, OFFLINE_REASON end,
    poll = function() return { messages = {} } end,
    setPumpCallback = function() return true end,
}

local function validateTopic(topic, prefix)
    if type(topic) ~= "string" then
        return nil, prefix .. ": topic must be a string"
    end
    if topic == "" then
        return nil, prefix .. ": topic must be non-empty"
    end
    if #topic > MAX_TOPIC_BYTES then
        return nil, prefix .. ": topic exceeds maximum size (" .. tostring(MAX_TOPIC_BYTES) .. " bytes)"
    end
    if topic:find("%c") then
        return nil, prefix .. ": topic cannot contain control characters"
    end
    return topic, nil
end

local function namespaceTopic(modId, topic, prefix)
    local namespaced = modId .. ":" .. topic
    if #namespaced > MAX_NAMESPACE_BYTES then
        return nil, prefix .. ": namespaced topic exceeds maximum length (" ..
            tostring(MAX_NAMESPACE_BYTES) .. " bytes)"
    end
    return namespaced, nil
end

local function newRouter()
    return {
        handlers = {},      -- namespacedTopic -> { entry, ... }
        pumpAttached = nil,
        dispatchBatch = nil,
        backend = nil,
        pending = {},
        pendingHead = 1,
        draining = false,
        callbacksStarted = 0,
        callbacksDeferred = 0,
        callbacksRetiredSkipped = 0,
        callbacksFailed = 0,
    }
end

local function compactPending(router)
    local head = router.pendingHead
    local count = #router.pending
    if head > count then
        router.pending = {}
        router.pendingHead = 1
    elseif head > 64 and head * 2 > count then
        local rest = {}
        local n = 0
        for i = head, count do
            n = n + 1
            rest[n] = router.pending[i]
        end
        router.pending = rest
        router.pendingHead = 1
    end
end

local pendingByBackend = setmetatable({}, { __mode = "k" })

local function updatePending(router, backend)
    backend = backend or router.backend
    if type(backend) ~= "table" then return end
    local map = pendingByBackend[backend]
    if not map then
        map = setmetatable({}, { __mode = "k" })
        pendingByBackend[backend] = map
    end
    if router.pendingHead <= #router.pending then
        map[router] = true
    else
        map[router] = nil
    end
    local any = next(map) ~= nil
    local setter = backend._setPendingWork
    if type(setter) == "function" then
        pcall(setter, any)
    end
end

local function resolveBackend(api)
    if type(api) == "table" and type(api.bridgeBackend) == "table" then
        return api.bridgeBackend
    end
    local native = rawget(_G, "PndmBridge")
    if type(native) == "table" then
        return native
    end
    return OFFLINE_BACKEND
end

local function ensurePump(router, backend)
    router.backend = backend
    updatePending(router, backend)
    if router.pumpAttached == backend then return end
    if type(backend.setPumpCallback) ~= "function" then return end
    if not router.dispatchBatch then
        router.dispatchBatch = function(batch)
            return B._dispatchBatch(router, batch)
        end
    end
    local ok = pcall(backend.setPumpCallback, router.dispatchBatch)
    if ok then
        router.pumpAttached = backend
    end
end

local function snapshotHandlers(router, topic)
    local list = router.handlers[topic]
    if list and #list > 0 then
        return { table.unpack(list) }
    end
    return {}
end

function B._dispatchBatch(router, batch, backend)
    if type(batch) == "table" and type(batch.messages) == "table" then
        for _, msg in ipairs(batch.messages) do
            if type(msg) == "table" and type(msg.topic) == "string" then
                -- Resolve the handler snapshot when the message enters the
                -- router FIFO. A later reload/new generation cannot receive a
                -- message that was already queued for the previous one.
                router.pending[#router.pending + 1] = {
                    msg = msg,
                    snapshot = snapshotHandlers(router, msg.topic),
                    cursor = 1,
                }
            end
        end
    end
    updatePending(router, backend)
    -- Nested poll (for example from a handler) only appends to the FIFO;
    -- the outer dispatch loop delivers it after the messages already pending.
    if router.draining then return 0 end
    router.draining = true
    local spender = backend or router.backend
    local delivered = 0
    while router.pendingHead <= #router.pending do
        local item = router.pending[router.pendingHead]
        local snapshot = item.snapshot
        while item.cursor <= #snapshot do
            local entry = snapshot[item.cursor]
            local aliveOk, aliveRes = pcall(entry.alive)
            if not aliveOk or not aliveRes then
                entry.revoked = true
                router.callbacksRetiredSkipped = router.callbacksRetiredSkipped + 1
                item.cursor = item.cursor + 1
            else
                if not chargeBackend(spender, 1) then
                    -- Count each deferred handler start once while it remains
                    -- pending, even across repeated zero-budget poll calls.
                    if item.deferredCursor ~= item.cursor then
                        item.deferredCursor = item.cursor
                        router.callbacksDeferred = router.callbacksDeferred + 1
                    end
                    router.draining = false
                    compactPending(router)
                    updatePending(router, backend)
                    return delivered
                end
                local meta = {
                    modId = entry.modId,
                    topic = entry.topic,
                    namespacedTopic = item.msg.topic,
                    clientId = item.msg.clientId,
                    frameBytes = item.msg.frameBytes,
                }
                item.cursor = item.cursor + 1
                delivered = delivered + 1
                router.callbacksStarted = router.callbacksStarted + 1
                local ok, err = pcall(entry.fn, item.msg.data, meta)
                if not ok then
                    router.callbacksFailed = router.callbacksFailed + 1
                    log.modError(entry.modId,
                        "Mod.bridge message '%s' handler failed: %s",
                        entry.topic, tostring(err))
                end
            end
        end
        router.pending[router.pendingHead] = nil
        router.pendingHead = router.pendingHead + 1
    end
    router.draining = false
    compactPending(router)
    updatePending(router, backend)
    return delivered
end
function B.forMod(m, api)
    local modId = m.id
    local alive = ownership.aliveFn(m)
    local router
    if type(api) == "table" and type(api.shared) == "table" then
        api.shared.bridge = api.shared.bridge or newRouter()
        router = api.shared.bridge
    else
        router = newRouter()
    end

    local function backend()
        return resolveBackend(api)
    end

    local facade = {
        maxFrameBytes = MAX_FRAME_BYTES,
        maxTopicBytes = MAX_TOPIC_BYTES,
        maxNamespaceBytes = MAX_NAMESPACE_BYTES,
    }

    function facade.available()
        local b = backend()
        if type(b.available) ~= "function" then
            return false, OFFLINE_REASON
        end
        local ok, reason = b.available()
        if ok then return true, nil end
        return false, reason or OFFLINE_REASON
    end

    function facade.status()
        local b = backend()
        if type(b.status) ~= "function" then
            return offlineStatus()
        end
        local st = b.status()
        if type(st) ~= "table" then
            return offlineStatus()
        end
        local copy = {}
        for k, v in pairs(st) do copy[k] = v end
        local count = 0
        for _, list in pairs(router.handlers) do
            for _, entry in ipairs(list) do
                if entry.modId == modId and entry.alive() then count = count + 1 end
            end
        end
        copy.subscriptions = count
        copy.callbacksStarted = router.callbacksStarted or 0
        copy.callbacksDeferred = router.callbacksDeferred or 0
        copy.callbacksRetiredSkipped = router.callbacksRetiredSkipped or 0
        copy.callbacksFailed = router.callbacksFailed or 0
        return copy
    end

    function facade.emit(topic, data)
        if not alive() then return false, "mod is disabled" end
        local localTopic, err = validateTopic(topic, "emit")
        if not localTopic then return false, err end
        local namespaced, nsErr = namespaceTopic(modId, localTopic, "emit")
        if not namespaced then return false, nsErr end
        local b = backend()
        if not chargeBackend(b, 1) then
            return false, BUDGET_REASON
        end
        local exhausted = false
        local function use(units)
            if exhausted then return false end
            if chargeBackend(b, units or 1) then return true end
            exhausted = true
            return false
        end
        local encoded, jerr
        if data == nil then
            encoded = "null"
        else
            encoded, jerr = json.encode(data, false, use)
            if not encoded then
                if exhausted then return false, BUDGET_REASON end
                return false, "emit: data is not JSON-encodable: " .. tostring(jerr)
            end
        end
        if exhausted then return false, BUDGET_REASON end
        if #encoded > MAX_FRAME_BYTES then
            return false, "emit: event frame exceeds maximum size (" ..
                tostring(MAX_FRAME_BYTES) .. " bytes)"
        end
        ensurePump(router, b)
        if type(b.emit) ~= "function" then
            return false, OFFLINE_REASON
        end
        local ok, reason = b.emit(namespaced, encoded)
        if ok then return true, nil end
        return false, reason or OFFLINE_REASON
    end
    function facade.onMessage(topic, fn)
        local localTopic, err = validateTopic(topic, "Mod.bridge.onMessage")
        if not localTopic then error(err, 2) end
        if type(fn) ~= "function" then
            error("Mod.bridge.onMessage: callback must be a function", 2)
        end
        local namespaced, nsErr = namespaceTopic(modId, localTopic, "Mod.bridge.onMessage")
        if not namespaced then error(nsErr, 2) end
        if not alive() then
            return function() return false end
        end
        local b = backend()
        ensurePump(router, b)
        local list = router.handlers[namespaced]
        if not list then
            list = {}
            router.handlers[namespaced] = list
        end
        local entry = { modId = modId, topic = localTopic, fn = fn, mod = m, revoked = false }
        function entry.alive()
            if entry.revoked then return false end
            if entry.mod.enabled == false then
                entry.revoked = true
                return false
            end
            return true
        end
        list[#list + 1] = entry
        return ownership.subscription(m, "bridge message " .. localTopic, function()
            entry.revoked = true
            local removed = false
            for i = #list, 1, -1 do
                if list[i] == entry then
                    table.remove(list, i)
                    removed = true
                    break
                end
            end
            if #list == 0 and router.handlers[namespaced] == list then
                router.handlers[namespaced] = nil
            end
            return removed
        end)
    end

    function facade.poll()
        local b = backend()
        if type(b.poll) ~= "function" then return 0 end
        ensurePump(router, b)
        local batch = b.poll()
        return B._dispatchBatch(router, batch, b)
    end

    return facade
end

-- In-memory local bridge backend for deterministic offline unit tests.
-- Not exposed on `Mod.bridge`; tests obtain it via `require("api.bridge").createMockBridge()`.
function B.createMockBridge(opts)
    opts = opts or {}
    local state = {
        enabled = opts.enabled ~= false,
        port = type(opts.port) == "number" and opts.port or 17321,
        clients = type(opts.clients) == "number" and opts.clients or 0,
        failure = type(opts.failure) == "string" and opts.failure or nil,
        inbox = {},
        emitted = {},
        pumpCb = nil,
        inboxDeferredPrefix = 0,
        pendingEventFrames = {},
        budgetLimit = type(opts.budgetLimit) == "number" and math.max(1, math.floor(opts.budgetLimit))
            or DEFAULT_TICK_BUDGET,
        budgetRemaining = type(opts.budgetLimit) == "number" and math.max(1, math.floor(opts.budgetLimit))
            or DEFAULT_TICK_BUDGET,
        epoch = 0,
        stats = {
            framesReceived = 0, messagesReceived = 0, messagesDelivered = 0,
            eventsEmitted = 0, eventFramesQueued = 0,
            oversizedRejected = 0, invalidRejected = 0, clientsRejected = 0,
            messagesDropped = 0, blankFrames = 0, framingScannedBytes = 0,
            jsonParses = 0, jsonEncodes = 0, jsonConversions = 0,
            acceptAttempts = 0, acceptRetries = 0, readAttempts = 0, readRetries = 0,
            readBytes = 0, writeAttempts = 0, writeRetries = 0, writeBytes = 0,
            setupFailures = 0, messagesDeferred = 0, pollDeferred = 0,
            eventFramesDeferred = 0, budgetTicks = 0,
            budgetDenials = 0, budgetExhaustions = 0,
        },
    }
    local backend = { emittedEvents = state.emitted }

    local function serviceEventFrames()
        while #state.pendingEventFrames > 0 do
            if not backend._spend(1) then
                for i = 1, #state.pendingEventFrames do
                    local pending = state.pendingEventFrames[i]
                    if not pending.deferred then
                        pending.deferred = true
                        state.stats.eventFramesDeferred = state.stats.eventFramesDeferred + 1
                    end
                end
                return
            end
            table.remove(state.pendingEventFrames, 1)
            state.stats.eventFramesQueued = state.stats.eventFramesQueued + 1
        end
    end

    function backend._setPendingWork(pending)
        state.pendingWork = pending == true
        return true
    end

    function backend._spend(units)
        local cost = type(units) == "number" and units or 1
        if cost < 1 then cost = 1 end
        if state.budgetRemaining == 0 then
            state.stats.budgetDenials = state.stats.budgetDenials + 1
            return false
        end
        state.budgetRemaining = state.budgetRemaining - cost
        if state.budgetRemaining < 0 then state.budgetRemaining = 0 end
        if state.budgetRemaining == 0 then
            state.stats.budgetExhaustions = state.stats.budgetExhaustions + 1
        end
        return true
    end

    function backend.beginTick(limit)
        if type(limit) == "number" and limit >= 1 then
            state.budgetLimit = math.floor(limit)
        end
        state.budgetRemaining = state.budgetLimit
        state.epoch = state.epoch + 1
        state.stats.budgetTicks = state.stats.budgetTicks + 1
        return state.epoch
    end

    function backend.setBudgetLimit(limit)
        if type(limit) == "number" and limit >= 1 then
            state.budgetLimit = math.floor(limit)
            state.budgetRemaining = state.budgetLimit
        end
        return true
    end

    function backend.available()
        if state.failure then return false, state.failure end
        if not state.enabled then return false, "local bridge is disabled" end
        return true, nil
    end

    function backend.status()
        local available = state.enabled and state.failure == nil
        return {
            available = available,
            enabled = state.enabled,
            listening = available,
            address = available and "127.0.0.1" or nil,
            port = state.port,
            clients = state.clients,
            framesReceived = state.stats.framesReceived,
            messagesReceived = state.stats.messagesReceived,
            messagesDelivered = state.stats.messagesDelivered,
            eventsEmitted = state.stats.eventsEmitted,
            eventFramesQueued = state.stats.eventFramesQueued,
            oversizedRejected = state.stats.oversizedRejected,
            invalidRejected = state.stats.invalidRejected,
            clientsRejected = state.stats.clientsRejected,
            messagesDropped = state.stats.messagesDropped,
            blankFrames = state.stats.blankFrames,
            framingScannedBytes = state.stats.framingScannedBytes,
            jsonParses = state.stats.jsonParses,
            jsonEncodes = state.stats.jsonEncodes,
            jsonConversions = state.stats.jsonConversions,
            acceptAttempts = state.stats.acceptAttempts,
            acceptRetries = state.stats.acceptRetries,
            readAttempts = state.stats.readAttempts,
            readRetries = state.stats.readRetries,
            readBytes = state.stats.readBytes,
            writeAttempts = state.stats.writeAttempts,
            writeRetries = state.stats.writeRetries,
            writeBytes = state.stats.writeBytes,
            setupFailures = state.stats.setupFailures,
            messagesDeferred = state.stats.messagesDeferred,
            pollDeferred = state.stats.pollDeferred,
            eventFramesDeferred = state.stats.eventFramesDeferred,
            tickEpoch = state.epoch,
            budgetLimit = state.budgetLimit,
            budgetRemaining = state.budgetRemaining,
            budgetTicks = state.stats.budgetTicks,
            budgetDenials = state.stats.budgetDenials,
            budgetExhaustions = state.stats.budgetExhaustions,
            callbacksStarted = 0, callbacksDeferred = 0,
            callbacksRetiredSkipped = 0, callbacksFailed = 0,
            reason = state.failure,
        }
    end

    function backend.emit(topic, dataJson)
        if state.failure then return false, state.failure end
        if not state.enabled then return false, "local bridge is disabled" end
        if not backend._spend(1) then
            return false, BUDGET_REASON
        end
        if type(topic) ~= "string" or topic == "" then
            return false, "topic must be non-empty"
        end
        if #topic > MAX_NAMESPACE_BYTES then
            return false, "topic exceeds maximum size (" .. tostring(MAX_NAMESPACE_BYTES) .. " bytes)"
        end
        if topic:find("%c") then
            return false, "topic cannot contain control characters"
        end
        if type(dataJson) ~= "string" then
            return false, "data must be JSON text"
        end
        state.stats.jsonParses = state.stats.jsonParses + 1
        local decoded, derr = json.decode(dataJson)
        if decoded == nil then
            return false, "data is not valid JSON: " .. tostring(derr or "invalid JSON")
        end
        local dataText = json.encode(decoded, false)
        if not dataText then
            return false, "cannot encode data as JSON"
        end
        state.stats.jsonEncodes = state.stats.jsonEncodes + 1
        local line = '{"type":"event","topic":' .. json.encode(topic, false) ..
            ',"data":' .. tostring(dataText) .. "}"
        if #line > MAX_FRAME_BYTES then
            return false, "event frame exceeds maximum size (" .. tostring(MAX_FRAME_BYTES) .. " bytes)"
        end
        state.emitted[#state.emitted + 1] = {
            topic = topic, dataJson = dataText, frameBytes = #line,
        }
        state.stats.eventsEmitted = state.stats.eventsEmitted + 1
        for _ = 1, state.clients do
            state.pendingEventFrames[#state.pendingEventFrames + 1] = { deferred = false }
        end
        serviceEventFrames()
        return true, nil
    end

    function backend.pushMessage(topic, data, clientId, frameBytes)
        if #state.inbox >= 1024 then
            state.stats.messagesDropped = state.stats.messagesDropped + 1
            state.stats.messagesReceived = state.stats.messagesReceived + 1
            return false
        end
        state.inbox[#state.inbox + 1] = {
            topic = topic,
            data = data,
            clientId = clientId or 1,
            frameBytes = frameBytes or 0,
        }
        state.stats.messagesReceived = state.stats.messagesReceived + 1
        return true
    end

    local function markInboxDeferred()
        local pending = #state.inbox
        if pending > state.inboxDeferredPrefix then
            state.stats.messagesDeferred = state.stats.messagesDeferred +
                (pending - state.inboxDeferredPrefix)
            state.inboxDeferredPrefix = pending
        end
    end

    function backend.poll()
        if state.budgetRemaining == 0 then
            if #state.inbox > 0 then
                state.stats.pollDeferred = state.stats.pollDeferred + 1
                markInboxDeferred()
            end
            return { messages = {} }
        end
        serviceEventFrames()
        local inbox = state.inbox
        state.inbox = {}
        local prefix = state.inboxDeferredPrefix
        state.inboxDeferredPrefix = 0
        local out = {}
        local deferred = false
        for i = 1, #inbox do
            if not backend._spend(1) then
                local rest = {}
                for j = i, #inbox do rest[#rest + 1] = inbox[j] end
                state.inbox = rest
                if prefix > #rest then prefix = #rest end
                state.inboxDeferredPrefix = prefix
                deferred = true
                break
            end
            if prefix > 0 then prefix = prefix - 1 end
            out[#out + 1] = inbox[i]
            state.stats.messagesDelivered = state.stats.messagesDelivered + 1
            state.stats.jsonConversions = state.stats.jsonConversions + 1
        end
        if deferred then
            state.stats.pollDeferred = state.stats.pollDeferred + 1
            markInboxDeferred()
        end
        return { messages = out }
    end

    function backend.setPumpCallback(cb)
        state.pumpCb = cb
        return true
    end

    function backend.pumpAll()
        if type(state.pumpCb) ~= "function" then return 0 end
        local batch = backend.poll()
        local delivered = state.pumpCb(batch)
        return type(delivered) == "number" and delivered or 0
    end

    function backend.setEnabled(enabled)
        state.enabled = enabled == true
        return true
    end

    function backend.setFailure(reason)
        state.failure = type(reason) == "string" and reason or nil
        return true
    end

    function backend.setClients(count)
        state.clients = type(count) == "number" and count or 0
        return true
    end

    return backend
end
return B
