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

---@class Pndm.TextLanguageInfo
---@field code string normalized locale code (e.g. `"en"`, `"uk"`, `"ar"`)
---@field name string display name
---@field nativeName string native display name
---@field rtl boolean true for right-to-left languages
---@field fallback string fallback language code (default `"en"`)
---@field builtin boolean true for the 15 base game languages

---@class Pndm.TextLanguageSpec
---@field code string locale code (e.g. `"uk"`, `"ar"`)
---@field name string display name
---@field nativeName? string optional native display name
---@field rtl? boolean right-to-left flag (auto-detected for `"ar"`, `"he"`, `"fa"`, `"ur"`)
---@field fallback? string fallback language code (default `"en"`)
---@field font? string|table optional font asset/file metadata

---@class Pndm.TextBundleSpec
---@field language? Pndm.TextLanguageSpec selectable language to register
---@field languages? Pndm.TextLanguageSpec[] multiple selectable languages
---@field group? Pndm.TextGroup default group for ungrouped `modText` (default `"System"`)
---@field fallback? string default fallback language (default `"en"`)
---@field modText? table<string, table<string, string>> mod-owned keys (`<MODID>_...`)
---@field overrides? table<string, table> vanilla key overrides: key-first `{ [key] = { [lang] = text } }` or lang-first `{ [lang] = { [key] = text } | { [group] = { [key] = text } } }`
---@field files? table<string, string> `{ [lang] = "translations/<code>.json" }`; JSON must be group-nested `{ [group] = { [key] = text } }` (matching exported `en.json`); non-group top-level keys are skipped

---@class Pndm.TextBundleHandle
---@field isActive fun(self: Pndm.TextBundleHandle): boolean
---@field stats fun(self: Pndm.TextBundleHandle): { languages: integer, modText: integer, overrides: integer }
---@field restore fun(self: Pndm.TextBundleHandle): boolean
---@field unregister fun(self: Pndm.TextBundleHandle): boolean

---@class Pndm.Text
---@field get fun(key: string, lang?: string|table, args?: table): string|nil text in `lang` (default: current language); falls back to English
---@field format fun(keyOrText: string, args?: table, lang?: string): string|nil resolves `keyOrText` and interpolates `{0}`, `{name}`, `{{name}}` tokens
---@field shape fun(text: string, lang?: string, opts?: { visual?: boolean }): string shapes Arabic (contextual forms + RTL) or normalizes Ukrainian text
---@field groups fun(): Pndm.TextGroup[] the 17 game text groups
---@field find fun(pattern: string): Pndm.TextMatch[] case-insensitive search over keys and English text
---@field entries fun(lang?: string): Pndm.TextMatch[] every loaded row in `lang` (default: current game language); the `text` field falls back to English
---@field version fun(): integer counter that changes when a row is added or a text table reloads (useful for caches)
---@field add fun(group: Pndm.TextGroup|string, key: string, texts: Pndm.TextRow): boolean|nil, string|nil queues a row for map-backed tables only; the key must start with `<MODID>_`
---@field addFromFile fun(rel: string): integer|nil, string|nil queues JSON rows for map-backed tables; returns the number queued
---@field registerBundle fun(spec: Pndm.TextBundleSpec): Pndm.TextBundleHandle|nil, string|nil registers custom languages, mod text and vanilla overrides; overrides are applied to live widgets, base-language switches change the engine culture, and everything is restored on unregister/disable
---@field setLanguage fun(code: string|nil): boolean, string switches runtime language (loader-side override preserved across startup; `nil` reverts to game language)
---@field languages fun(): Pndm.TextLanguageInfo[] lists built-in and registered custom languages
---@field onLanguageChanged fun(fn: fun(newLang: string, prevLang: string)): fun(): boolean registers a runtime language-change listener
---@field currentLanguage fun(): string current active language, `"en"` when unknown
