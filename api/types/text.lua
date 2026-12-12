---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.text`: game text tables.
-- Guide: docs/api/text.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.TextGroup
---| "Battle"|"BarTalk"|"Bar_Femme"|"Bar_Souls"|"Drink"|"EndingCall"|"Event"|"FamRule"
---| "Help"|"Item"|"Past"|"SoulsSkill"|"System"|"Trick"|"Trophy"|"UI"|"DEMO"

---@alias Pndm.TextLanguage
---| "ja"|"en"|"zh-hans"|"zh-hant"|"ko"|"fr"|"de"|"pl"|"ru"|"pt-br"|"es"|"es-419"|"it"|"tr"|"th"

---@class Pndm.TextRow
---@field en string required; missing languages fall back to this one
---@field ja? string
---@field ["zh-hans"]? string
---@field ["zh-hant"]? string
---@field ko? string
---@field fr? string
---@field de? string
---@field pl? string
---@field ru? string
---@field ["pt-br"]? string
---@field es? string
---@field ["es-419"]? string
---@field it? string
---@field tr? string
---@field th? string

---@class Pndm.TextMatch
---@field group Pndm.TextGroup
---@field key string
---@field text string English text (empty when the row has no English string)

---@class Pndm.Text
---@field get fun(key: string, lang?: string): string|nil text in `lang` (default: current game language); falls back to English
---@field groups fun(): Pndm.TextGroup[] the 17 game text groups
---@field find fun(pattern: string): Pndm.TextMatch[] case-insensitive search over keys and English text
---@field entries fun(lang?: string): Pndm.TextMatch[] every loaded row in `lang` (default: current game language); the `text` field falls back to English
---@field version fun(): integer counter that changes when a row is added or a text table reloads (useful for caches)
---@field add fun(group: Pndm.TextGroup|string, key: string, texts: Pndm.TextRow): boolean|nil, string|nil queues a row for map-backed tables only; the key must start with `<MODID>_`
---@field addFromFile fun(rel: string): integer|nil, string|nil queues JSON rows for map-backed tables; returns the number queued
---@field currentLanguage fun(): Pndm.TextLanguage current game language, `"en"` when unknown
