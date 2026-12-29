-- LoaderInspector: loader metadata, conflict inspection and profiler tools.
-- Event subscriptions and the profiler panel/timer are owned by the mod and
-- are removed automatically on disable (A5 cleanup). User-facing notifications
-- and profiler output need the live game (or a test harness with loader context).
local function summarize()
    local mods = Mod.loader.mods()
    local conflicts = Mod.loader.conflicts()
    local activeProfile = Mod.loader.profiles.active()
    local enabled = 0
    for _, info in ipairs(mods) do
        if info.enabled then enabled = enabled + 1 end
    end
    Mod.log.info("mods=%d enabled=%d claims=%s profile=%s",
        #mods, enabled,
        tostring(conflicts and conflicts.claims or "n/a"),
        tostring(activeProfile or "none"))
    if #mods > 0 then
        local first = Mod.loader.get(mods[1].id)
        local detail = Mod.loader.inspectConflict("drink", 2001)
        Mod.log.debug("first mod=%s drink2001 conflict=%s",
            tostring(first and first.id), tostring(detail and detail.conflict))
    end
    Mod.ui.toast(("Pandemonium: %d mod(s), %d enabled"):format(#mods, enabled), 3)
end

Mod.keys.bind("F12", summarize)

Mod.game.on("gameStart", function()
    Mod.debug.profiler.enable()
    Mod.debug.profiler.reset()
end)

Mod.game.on("battleEnd", function(result)
    local label = "battle_" .. tostring(result):gsub("[^%w_]", "_")
    local paths, err = Mod.debug.profiler.write(label)
    if paths then
        Mod.log.info("profile written: %s", tostring(paths.text))
    else
        Mod.log.warn("profile write unavailable: %s", tostring(err))
    end
    Mod.debug.profiler.disable()
end)
