---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.assets`: replacing game assets from loose files.
-- Guide: docs/api/assets.md
-- Read by lua-language-server only; never loaded by the game.

-----------------------------------------------------------------------------------------------
-- Options and handles
-----------------------------------------------------------------------------------------------

---@class Pndm.AssetOverlayOptions
---@field zOrder? number layer order above the base asset (default 1; higher values render in front)

---@class Pndm.AssetReplaceOptions
---@field classFilter? string|string[] image only: class names to scan when rewriting references
---@field includeDefaults? boolean image only: also scan CDOs / archetypes
---@field max? integer image only: native match cap (0/absent = 10000)
---@field watch? boolean image only: re-apply to new holders (default true)
---@field throttleMs? integer image only: delay for the re-apply scan (default 200)
---@field group? Pndm.TextGroup|string text rows only: destination text group (default "Event")
---@field volume? number audio/video: volume multiplier (0..2, default 1)
---@field bus? "voice"|"sfx"|"music"|"ui" audio: mixer bus (default "sfx"; voice replacements use "voice")
---@field overlay? boolean render matching image (.png RGBA alpha) and video (.mp4 #00FF00 green screen) files on top of the base asset instead of replacing it
---@field zOrder? number overlay only: layer order above the base asset (default 1; higher values render in front)

---@alias Pndm.AssetKind "image"|"audio"|"video"|"text"

---@class Pndm.AssetHandle
---@field kind Pndm.AssetKind what the file replaced or overlaid
---@field target string resolved target used by the backend (or a file label for text); exported input may include assets_export/ or use Content/ shorthand
---@field file string the replacement path as passed to replace() or overlay()
---@field path string absolute path of the replacement file
---@field object? userdata imported Texture2D for image replacements and overlays
---@field count? integer number of references/sources changed, when the backend reports it
---@field overlay? boolean true when installed via overlay() or { overlay = true }
---@field zOrder? number layer order for overlay handles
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
---@field replace fun(target: string|userdata|nil, file: string, opts?: Pndm.AssetReplaceOptions): Pndm.AssetHandle|nil, string|nil replace by exported path (optional assets_export/ prefix or Content/ shorthand), legacy path/key, or live object; nil target infers from an exported file path; extension selects image/audio/video/text; JSON adds localized rows, not DataTables; pass { overlay = true } to overlay .png/.mp4 on top
---@field overlay fun(target: string|nil, file: string, opts?: Pndm.AssetOverlayOptions): Pndm.AssetHandle|nil, string|nil overlay a transparent RGBA .png (BaseM_SpriteMaterial) or #00FF00 green-screen .mp4 (BaseM_ChromaKey) on top of a matching game asset without replacing or redistributing base-game pixels
---@field add fun(name: string, file: string): userdata|string|nil, string|nil import an image (Texture2D) or audio file (PndmAudio id) and register it under `name`
---@field get fun(name: string): userdata|string|nil the value registered with add(), or nil when this mod has no such name
---@field restore fun(handleOrTarget: Pndm.AssetHandle|string): boolean, integer|string|nil undo by handle or case-insensitive exported target (optional assets_export/ prefix or Content/ shorthand) / legacy path/key; or forget one added name
---@field restoreAll fun(): integer undo every replacement and added name of this mod; also runs on mod disable
---@field replaceFromFolder fun(relFolder: string, opts?: Pndm.AssetReplaceOptions): integer|nil, string[]|string|nil bulk replacement (or bulk overlay with { overlay = true }); returns count, errors, with nil count on scan/option failure; replace/ mirrors project tree and accepts assets_export/ or Content/ layouts
