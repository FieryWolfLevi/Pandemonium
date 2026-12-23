-- PanelLab: optional panel background, title colours and inner/outer frame configs.
local presets = {
    { name = "backdrop + title",
      options = { background = "#0b1220cc", titleColor = "#9ad7ff", titleAlign = "center", titlePadding = 4 } },
    { name = "inner frame",
      options = { background = "#101820d0", titleColor = "#d8f3ff", titlePlacement = "inside",
          frame = { color = "#5cc8ff", width = 6, placement = "inner", padding = 4 } } },
    { name = "outer frame",
      options = { background = "#050107d0", titleColor = "#ffe7bf", titleAlign = "center",
          frame = { color = "#ffb347", width = 4, placement = "outer", padding = 2 } } },
    { name = "native frame with title",
      options = { background = "#0a0a12cc", frame = true, title = "Panel Lab" } },
    { name = "native frame no title",
      options = { background = "#0a0a12cc", frame = true, title = "" } },
}
local index, panel = 1, nil

local function build()
    if panel and not panel:isDestroyed() then panel:destroy() end
    local preset = presets[index]
    ---@type table<string, any>
    local opts = { title = "PanelLab - " .. preset.name, x = 80, y = 90,
        width = 460, height = 460, input = true, pause = false, hidden = true,
        buttonBackground = "#233448", buttonColor = "#fff4ba" }
    for key, value in pairs(preset.options) do opts[key] = value end
    panel = Mod.ui.panel(opts)
    panel:text("Cycle the background, title and frame configurations.")
    panel:button("Next theme", function()
        index = index % #presets + 1
        build()
    end)
    panel:button("Close", function()
        if panel and not panel:isDestroyed() then panel:destroy() end
        panel = nil
    end)
    panel:checkbox("Native checkbox", false, function() end)
    panel:slider("Volume", 0, 100, 50, function() end, 10)
    panel:show()
end

Mod.ui.title.addButton({ text = "PanelLab", order = 90, onClick = build })
