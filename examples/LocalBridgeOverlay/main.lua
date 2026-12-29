-- LocalBridgeOverlay: exchange structured JSON with a local overlay.
-- Opt in first in config/state.json:
--   "localBridge": { "enabled": true, "port": 17321 }
-- Clients connect to 127.0.0.1:17321 and exchange newline-delimited JSON.
-- Treat incoming data as untrusted input; this example only reacts to known kinds.

local off

off = Mod.bridge.onMessage("command", function(data, meta)
    if type(data) ~= "table" then return end
    if data.kind == "ping" then
        Mod.bridge.emit("pong", { seq = data.seq, clientId = meta.clientId })
    elseif data.kind == "stop" then
        off()
        Mod.log.info("local bridge command listener removed")
    end
end)

Mod.game.on("gameStart", function()
    Mod.bridge.emit("state", { event = "gameStart" })
end)

Mod.game.on("coinsChanged", function(delta, total)
    Mod.bridge.emit("state", { event = "coinsChanged", delta = delta, total = total })
end)

Mod.game.on("battleEnd", function()
    Mod.bridge.emit("state", { event = "battleEnd" })
end)
