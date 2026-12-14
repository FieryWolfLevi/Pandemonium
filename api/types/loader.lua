---@meta
-- PandemoniumAPI: LuaLS annotations for loader metadata, data conflicts and save backups.
-- Guide: docs/api/loader.md
-- Extends `Pndm.Manifest` from pandemonium.lua.
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.Manifest
---@field touchesSave? boolean true when the mod changes save data; the loader backs up before its first run
---@field permissions? Pndm.Permission[] reserved capability names, e.g. "network"
---@field loadStage? "ready"|"early" when the mod loads; "ready" (default) or "early"

---@alias Pndm.Permission
---| "network" # reserved: the mod uses HTTP
---| string # unknown names are accepted for forward compatibility

---@class Pndm.Conflict
---@field kind "drink"|"card"|"rule"|"soul"|"keybind"|"text"|string
---@field id string
---@field mods string[] ids of the mods that claim this id

---@class Pndm.SaveBackup
---@field dir string backup folder below <Win64>/PandemoniumLoader/savebackup/
---@field saveDir string the game's SaveGames folder that was copied
---@field stamp string folder name (UTC timestamp)
---@field files string[] copied file names
---@field failed { name: string, error: string }[]

-- Loader-side view of one mod (returned by the Mods menu registry, not by a Mod.* function).
---@class Pndm.ModInfo
---@field id string
---@field name string
---@field version string
---@field author string
---@field description string
---@field enabled boolean
---@field state "loaded"|"disabled"|"error"|"pending_restart"
---@field error? string
---@field warnings string[] includes data-conflict lines
---@field compat "ok"|"warn"|"incompatible"
---@field api? string
---@field gameTested? string
---@field homepage? string
---@field issues? string
---@field license? string
---@field authors string[]
---@field update? Pndm.Update
---@field touchesSave boolean
---@field permissions Pndm.Permission[]
---@field loadStage "ready"|"early"
