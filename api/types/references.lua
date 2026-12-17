---@meta
-- PandemoniumAPI: LuaLS annotations for the native reference globals (`FindReferencers`, `ReplaceReferences`, `RestoreReferences`, `ImportTexture`).
-- Guide: docs/api/references.md
-- Read by lua-language-server only; never loaded by the game.

---One live property that points at an object.
---@class Pndm.ReferenceHit
---@field object userdata owner object
---@field property string dotted path inside the owner (`"Icon"`, `"Skin.Icon"`, `"Map[#3]"`)

---One rewritten property, used by `RestoreReferences`.
---@class Pndm.ReferenceChange
---@field object userdata owner object
---@field property string dotted path inside the owner
---@field old userdata object the property pointed at before the rewrite

---Options for `ReplaceReferences`.
---@class Pndm.ReferenceOptions
---@field classFilter? string|string[] class name or list of names; super classes match
---@field dryRun? boolean report matches without writing (default `false`)
---@field max? integer cap the number of matches (default 10,000)
---@field includeDefaults? boolean also scan class default objects and archetypes (default `false`)
---@field record? boolean return a rollback list as the second result (default `false`)

---Every live property that points at `object`, up to `max` entries.
---@param object userdata
---@param max? integer `0` / omitted = loader default (10,000)
---@return Pndm.ReferenceHit[]|nil, string|nil
function FindReferencers(object, max) end

---Rewrite every live property that points at `old` so it points at `new`.
---
---Returns the number of matches, and (with `opts.record = true`) the rollback
---list. The list also carries `count` and `truncated` fields.
---@param old userdata
---@param new userdata
---@param opts? Pndm.ReferenceOptions
---@return integer|nil, Pndm.ReferenceChange[]|nil, string|nil
function ReplaceReferences(old, new, opts) end

---Write the recorded `old` objects back; returns the number restored.
---@param changes Pndm.ReferenceChange[]
---@return integer|nil, string|nil
function RestoreReferences(changes) end

---Import a PNG/JPG/BMP/TGA file as a rooted `UTexture2D`.
---
---`path` is absolute or relative to PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64 (not the game root;
---prefer `Mod.dir .. "art/..."` over a literal `"Mods/MyMod/..."`).
---@param path string
---@return userdata|nil, string|nil
function ImportTexture(path) end
