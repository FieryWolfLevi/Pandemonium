-- RunTracker: game state/events + run data + versioned storage.
-- Counter watchers, event subscriptions and the storage handle are owned by
-- the mod and are cleaned up/flushed automatically on disable (A5 cleanup).
local COUNTER = "runtracker_wins"

Mod.counters.define(COUNTER, { scope = "forever", initial = 0, min = 0 })

local store, storeErr = Mod.storage.open({
    name = "runtracker",
    version = 1,
    defaults = { best = 0 },
})
if not store then
    Mod.log.warn("storage unavailable: %s", tostring(storeErr))
end

Mod.game.on("gameStart", function(state)
    if state and state.level then Mod.run.set("startedLevel", state.level) end
    Mod.run.set("startedAt", os.time())
end)

Mod.game.on("levelChange", function(level)
    Mod.run.set("lastLevel", level)
end)

Mod.game.on("battleEnd", function(result)
    if result == "win" then
        local wins = Mod.counters.add(COUNTER, 1)
        if store and wins then
            local best = store:get("best", 0) or 0
            if wins > best then store:set("best", wins) end
        end
    end
    Mod.run.set("lastResult", result)
    local state = Mod.game.state()
    Mod.log.info("battle result=%s turn=%s inGame=%s",
        tostring(result), tostring(state.turn), tostring(state.inGame))
end)

Mod.run.onReset(function(ctx)
    Mod.log.info("new run: %s (%s)", tostring(ctx.id), tostring(ctx.reason))
end)

Mod.counters.onReach(COUNTER, 3, function(value)
    Mod.ui.toast("Three wins this installation!", 3)
end)
