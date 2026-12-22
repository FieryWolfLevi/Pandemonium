---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.assets`: replacing game assets from loose files.
-- Guide: docs/api/assets.md
-- Read by lua-language-server only; never loaded by the game.

-----------------------------------------------------------------------------------------------
-- Options and handles
-----------------------------------------------------------------------------------------------

---@class Pndm.AssetReplaceOptions
---@field classFilter? string|string[] image only: class names to scan when rewriting references
---@field includeDefaults? boolean image only: also scan CDOs / archetypes
---@field max? integer image only: native match cap (0/absent = 10000)
---@field watch? boolean image only: re-apply to new holders (default true)
---@field throttleMs? integer image only: delay for the re-apply scan (default 200)
---@field group? Pndm.TextGroup|string text rows only: destination text group (default "Event")
---@field volume? number audio/video: volume multiplier (0..2, default 1)
---@field bus? "voice"|"sfx"|"music"|"ui" audio: mixer bus (default "sfx"; voice replacements use "voice")

---@alias Pndm.AssetKind "image"|"audio"|"video"|"text"

---@class Pndm.AssetHandle
---@field kind Pndm.AssetKind what the file replaced
---@field target string resolved target used by the backend (or a file label for text); exported input may include assets_export/ or use Content/ shorthand
---@field file string the replacement path as passed to replace()
---@field path string absolute path of the replacement file
---@field object? userdata imported Texture2D for image replacements
---@field count? integer number of references/sources changed, when the backend reports it
---@field active boolean true while the replacement is installed
---@field partial? boolean text only: some rows could not be removed at runtime
---@field restore fun(self: Pndm.AssetHandle): boolean, integer|string|nil undo the replacement
---@field isActive fun(self: Pndm.AssetHandle): boolean

-----------------------------------------------------------------------------------------------
-- Mod.assets
-----------------------------------------------------------------------------------------------

---@class Pndm.Assets
---@field apiVersion string same as Mod.apiVersion
---@field texture fun(path: string): userdata|nil, string|nil PNG/JPG/BMP/TGA -> Texture2D, cached for the session
---@field replace fun(target: string|userdata|nil, file: string, opts?: Pndm.AssetReplaceOptions): Pndm.AssetHandle|nil, string|nil replace by exported path (optional assets_export/ prefix or Content/ shorthand), legacy path/key, or live object; nil target infers from an exported file path; extension selects image/audio/video/text; JSON adds localized rows, not DataTables
---@field add fun(name: string, file: string): userdata|string|nil, string|nil import an image (Texture2D) or audio file (PndmAudio id) and register it under `name`
---@field get fun(name: string): userdata|string|nil the value registered with add(), or nil when this mod has no such name
---@field restore fun(handleOrTarget: Pndm.AssetHandle|string): boolean, integer|string|nil undo by handle or case-insensitive exported target (optional assets_export/ prefix or Content/ shorthand) / legacy path/key; or forget one added name
---@field restoreAll fun(): integer undo every replacement and added name of this mod; also runs on mod disable
---@field replaceFromFolder fun(relFolder: string, opts?: Pndm.AssetReplaceOptions): integer|nil, string[]|string|nil bulk replacement; returns count, errors, with nil count on scan/option failure; replace/ mirrors project tree and accepts assets_export/ or Content/ layouts
