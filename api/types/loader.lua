---@meta
-- PandemoniumAPI: LuaLS annotations for loader metadata, data conflicts and save backups.
-- Guide: docs/api/loader.md
-- Extends `Pndm.Manifest` from pandemonium.lua.
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.Manifest
---@field touchesSave? boolean true when the mod changes save data; the loader backs up before its first run
---@field permissions? Pndm.Permission[] reserved capability names, e.g. "network"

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
---@field luaCompat? "extlua-4.0-subset-v1" explicit per-mod external-runtime 4.0-style Lua subset mode, or nil
---@field native? Pndm.NativeEntry explicit per-mod native DLL metadata, or nil
---@field nativeEnabled boolean user enablement for the native entry (default false, stored in state.json)

---@class Pndm.ConflictInspect
---@field kind string
---@field id string
---@field known boolean
---@field owners { mod: string, active: boolean }[]
---@field activeMods string[]
---@field conflict boolean

---@class Pndm.ConflictReport
---@field claims integer
---@field kinds table<string, { claims: integer, conflicts: integer }>
---@field conflicts Pndm.Conflict[]
---@field mods table<string, { claims: integer, conflicts: integer, with: table<string, integer> }>

---@class Pndm.ProfileSummary
---@field name string
---@field mods integer
---@field enabled integer
---@field active boolean
---@field created? integer

---@class Pndm.ProfileDetail
---@field name string
---@field mods table<string, boolean>
---@field created? integer
---@field active boolean

---@class Pndm.ProfilePlan
---@field name string
---@field enable string[]
---@field disable string[]
---@field unchanged integer
---@field missing string[]

---@class Pndm.ProfileApplyResult
---@field ok boolean
---@field plan Pndm.ProfilePlan
---@field enabled string[]
---@field disabled string[]
---@field failed { id: string, error: string }[]
---@field restartRequired boolean
---@field dryRun boolean

---@class Pndm.LoaderProfiles
---@field list fun(): Pndm.ProfileSummary[]
---@field get fun(name: string): Pndm.ProfileDetail|nil
---@field active fun(): string|nil
---@field save fun(name: string, opts?: { only?: string[] }): Pndm.ProfileDetail|nil, string|nil
---@field diff fun(name: string, opts?: { strict?: boolean }): Pndm.ProfilePlan|nil, string|nil
---@field apply fun(name: string, opts?: { dryRun?: boolean, strict?: boolean }): Pndm.ProfileApplyResult|nil, string|nil
---@field delete fun(name: string): boolean, string|nil
---@field rename fun(old: string, new: string): boolean, string|nil

---@class Pndm.Loader
---@field mods fun(): table[] installed mods in load order
---@field get fun(id: string): table|nil info for one mod
---@field conflicts fun(): Pndm.ConflictReport|nil, string|nil structured conflict report for enabled mods
---@field inspectConflict fun(kind: string, id: string|integer): Pndm.ConflictInspect|nil, string|nil inspect one claimed id
---@field conflictText fun(): string|nil, string|nil readable multi-line conflict summary
---@field profiles Pndm.LoaderProfiles named mod enable/disable profiles stored in state.json
