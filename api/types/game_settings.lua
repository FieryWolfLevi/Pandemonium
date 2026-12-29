---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.game.settings`.
-- Guide: docs/api/game_settings.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.SettingsVolumes
---@field master integer saved Master sound volume
---@field bgm integer saved BGM sound volume
---@field se integer saved SE sound volume
---@field voice integer saved Voice sound volume

---@class Pndm.SettingsLanguage
---@field index integer native language picker index (GetCurrentLanguageIndex)
---@field needsSelect boolean NeedsFirstLanguageSelect
---@field defaultCulture string|nil GetDefaultCulture
---@field engineCulture string|nil KismetInternationalizationLibrary:GetCurrentLanguage() (not a loader-only custom language)

---@class Pndm.SettingsSnapshot
---@field specialEffects boolean Special Effects ON/OFF (IsSpecialScreenEffectEnabled)
---@field fov integer search camera FOV in degrees (GetSearchFieldOfView)
---@field moveSpeed integer search movement speed percent (GetSearchMoveSpeedPercent)
---@field volumes Pndm.SettingsVolumes saved audio volumes
---@field language Pndm.SettingsLanguage native language preference and engine culture

---@class Pndm.GameSettings
---@field get fun(): Pndm.SettingsSnapshot|nil, string|nil full native readback
---@field specialEffects fun(): boolean|nil, string|nil Special Effects ON/OFF
---@field fov fun(): integer|nil, string|nil search camera FOV in degrees
---@field moveSpeed fun(): integer|nil, string|nil search movement speed percent
---@field audio fun(): Pndm.SettingsVolumes|nil, string|nil saved Master/BGM/SE/Voice volumes
---@field language fun(): Pndm.SettingsLanguage|nil, string|nil native language index, culture and engine culture
---@field onChange fun(fn: fun(key: string, newValue: any, oldValue: any)): fun(): boolean|nil, string|nil polls every 500 ms while subscribed; returns an unsubscribe function
