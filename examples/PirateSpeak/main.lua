local LANG_CODE = "pirate"
local TRANSLATIONS_FILE = "translations/pirate.json"

---@param err any
---@return string
local function formatErr(err)
    if type(err) == "table" then
        local parts = {}
        for i = 1, #err do
            parts[i] = tostring(err[i])
        end
        return table.concat(parts, "; ")
    end
    return tostring(err)
end

local function init()
    if not (Mod.text and Mod.text.registerBundle) then
        Mod.log.error("Mod.text.registerBundle is unavailable (requires PandemoniumAPI ^1.4).")
        if Mod.ui and Mod.ui.toast then
            Mod.ui.toast("PirateSpeak needs a newer PandemoniumLoader (^1.4).", 5)
        end
        return
    end

    local handle, regErr = Mod.text.registerBundle({
        language = {
            code = LANG_CODE,
            name = "Pirate",
            nativeName = "Pirate Speak",
            fallback = "en",
        },
        fallback = "en",
        files = {
            [LANG_CODE] = TRANSLATIONS_FILE,
        },
    })

    if not handle then
        Mod.log.error("Failed to register Pirate Speak bundle: %s", tostring(regErr))
        return
    end

    local stats = handle.stats and handle:stats()
    Mod.log.info(
        "Registered Pirate Speak bundle (%s overrides).",
        tostring(stats and stats.overrides or "?")
    )

    if Mod.text.setLanguage then
        local ok, langErr = Mod.text.setLanguage(LANG_CODE)
        if ok then
            Mod.log.info("Active language set to '%s'", LANG_CODE)
            if Mod.ui and Mod.ui.toast then
                Mod.ui.toast("Ahoy, Cap'n! Pirate Speak be hoisted!", 4)
            end
        else
            Mod.log.warn("Could not switch language to '%s': %s", LANG_CODE, tostring(langErr))
        end
    end

    if Mod.assets and Mod.assets.replaceFromFolder then
        local overlayCount, overlayErr = Mod.assets.replaceFromFolder("overlays", { overlay = true })
        if overlayCount and overlayCount > 0 then
            Mod.log.info("Loaded %d pirate hat overlay(s) from overlays/.", overlayCount)
        end
        if overlayErr then
            Mod.log.warn("Overlay warnings from overlays/: %s", formatErr(overlayErr))
        end

        local function loadMarkedAudio(markerName, folders, busName, label)
            local marker = Mod.dir and io.open(Mod.dir .. "replace/" .. markerName, "r")
            if not marker then return end
            marker:close()
            local total = 0
            local warnings = {}
            for _, relFolder in ipairs(folders) do
                local count, err = Mod.assets.replaceFromFolder(relFolder, { bus = busName })
                if count and count > 0 then
                    total = total + count
                end
                if err then
                    warnings[#warnings + 1] = formatErr(err)
                end
            end
            if total > 0 then
                Mod.log.info("Loaded %d %s replacement(s).", total, label)
            end
            if #warnings > 0 then
                Mod.log.warn("Could not load %s replacements: %s", label, table.concat(warnings, "; "))
            end
        end

        loadMarkedAudio(".voices_ready", { "replace/Content/Bacchus/Audio/Voice" }, "voice", "Pirate-Japanese voice")
        loadMarkedAudio(".music_ready", { "replace/Content/Bacchus/Audio/BGM", "replace/Content/Bacchus/Audio/ME" }, "music", "music")
        loadMarkedAudio(".sfx_ready", { "replace/Content/Bacchus/Audio/SE" }, "sfx", "SFX")
    end
end

init()
