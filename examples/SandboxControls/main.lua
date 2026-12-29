-- SandboxControls: guard vanilla achievements and input during a sandbox session,
-- and show how to read native settings, controller focus and button-guide text.
local active = false

local function toggleSandbox()
    if active then
        active = false
        Mod.input.popLock("sandbox")
        local ok, err = Mod.achievements.restore("sandbox")
        if not ok then Mod.log.warn("guard restore: %s", tostring(err)) end
        return
    end
    local lockOk, lockErr = Mod.input.pushLock("sandbox")
    if not lockOk then
        Mod.log.warn("input lock unavailable: %s", tostring(lockErr))
        return
    end
    local guardOk, guardErr = Mod.achievements.suppress("sandbox")
    if not guardOk then
        Mod.input.popLock("sandbox")
        Mod.log.warn("achievement guard unavailable: %s", tostring(guardErr))
        return
    end
    active = true
    local settings = Mod.game.settings.get()
    if settings then
        Mod.log("sandbox: effects=%s fov=%d speed=%d guide=%s",
            tostring(settings.specialEffects), settings.fov, settings.moveSpeed,
            tostring(Mod.ui.buttonGuide.text("Select")))
    end
end

Mod.keys.bind("toggleKey", toggleSandbox)

Mod.game.settings.onChange(function(key, newValue, oldValue)
    Mod.log("native setting %s: %s -> %s", key, tostring(oldValue), tostring(newValue))
end)

Mod.onTitleScreen(function()
    local focused = Mod.ui.focus.get()
    local family = Mod.ui.buttonGuide.family()
    if focused and family then
        Mod.log("focused: %s family=%s", tostring(focused:GetFullName()), tostring(family.name))
    end
end)
