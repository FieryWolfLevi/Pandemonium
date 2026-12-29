---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.ui.focus` and `Mod.ui.buttonGuide`.
-- Guide: docs/api/ui_focus.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.FocusHandle
---@field widget userdata the widget this push focused
---@field previous userdata|nil the focused widget before the push
---@field restore fun(self: Pndm.FocusHandle): boolean|nil, string|nil restore the previous focus; also runs automatically on mod disable
---@field isActive fun(self: Pndm.FocusHandle): boolean true while this push has not been restored

---@alias Pndm.FocusDirection "Left"|"Right"|"Up"|"Down"|"Next"|"Previous"|integer

---@class Pndm.UIFocus
---@field get fun(): userdata|nil current focused CommonUI/UINavigation component or UMG widget
---@field push fun(widget: userdata): Pndm.FocusHandle|nil, string|nil remember the current focus, focus `widget`, and restore the previous focus on restore() or mod disable
---@field navigate fun(direction: Pndm.FocusDirection): boolean|nil, string|nil send EUINavigation to UINavPCComponent
---@field select fun(): boolean|nil, string|nil send SimulateSelect() to UINavPCComponent
---@field back fun(): boolean|nil, string|nil send SimulateReturn() to UINavPCComponent

---@class Pndm.ButtonGuideFamily
---@field name string|nil enum entry name, e.g. "Keyboard", "Xbox"
---@field value integer enum value

---@class Pndm.ButtonGuide
---@field text fun(action: string|integer, family?: string|integer): string|nil, string|nil displayed guide text for an EBCS_ButtonGuideAction (and optional EBCS_ButtonGuideDeviceFamily)
---@field family fun(): Pndm.ButtonGuideFamily|nil, string|nil current EBCS_ButtonGuideDeviceFamily
---@field moveKeys fun(presetId: string): string|nil, string|nil MakeMoveKeysGlyph for a move-key preset id
---@field setAction fun(glyph: userdata, action: string|integer): boolean|nil, string|nil set Action on a BCS_ButtonGuideGlyph and call RefreshGlyph()
