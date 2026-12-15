---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.debug`: reflection dump and inspector.
-- Guide: docs/api/debug.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.DumpSummary
---@field packages integer number of package JSON files written
---@field classes integer
---@field structs integer
---@field enums integer
---@field files string[] absolute or game-relative paths of the JSON files
---@field usmap string|nil path of the generated `.usmap`

---@class Pndm.EventLogEntry
---@field seq integer
---@field time number
---@field source string
---@field event string
---@field summary string

---@class Pndm.EventLogStats
---@field enabled boolean
---@field count integer
---@field dropped integer
---@field maxEntries integer
---@field seq integer

---@class Pndm.EventLog
---@field enable fun(opts?: { maxEntries?: integer, mirror?: boolean, filter?: string|string[], clearFilter?: boolean }): boolean
---@field disable fun(): boolean
---@field isEnabled fun(): boolean
---@field entries fun(limit?: integer): Pndm.EventLogEntry[]
---@field clear fun(): integer
---@field record fun(source: string, event: string, ...: any): boolean
---@field stats fun(): Pndm.EventLogStats
---@field onEvent fun(fn: fun(entry: Pndm.EventLogEntry)): fun(): boolean

---@class Pndm.ScenarioStatus
---@field active boolean
---@field name string|nil
---@field durationMs number
---@field cleanups integer

---@class Pndm.ScenarioSummary
---@field name string|nil
---@field durationMs number
---@field cleanupOk boolean
---@field cleanupError? string

---@class Pndm.ReloadResult
---@field ok boolean
---@field status "reloaded"|"validation_failed"|"restart_required"|"cleanup_failed"|"busy"|"unavailable"|"error"
---@field restartRequired boolean
---@field reason? string
---@field reloaded? integer
---@field mods? string[]
---@field errors? table[]
---@field elapsedMs? number

---@class Pndm.ScenarioControls
---@field begin fun(name: string, opts?: { clearEventLog?: boolean, eventLog?: boolean|table }): Pndm.ScenarioStatus
---@field finish fun(): Pndm.ScenarioSummary
---@field status fun(): Pndm.ScenarioStatus
---@field defer fun(label: string, fn: fun()): boolean, string|nil
---@field reload fun(): Pndm.ReloadResult
---@field resetState fun(): boolean
---@field run fun(name: string, fn: fun(), opts?: table): boolean, any, Pndm.ScenarioSummary

---@class Pndm.Debug
---@field modId string
---@field dump fun(filter?: string): Pndm.DumpSummary|nil, string|nil writes one JSON per package plus `reflection.usmap`
---@field inspect fun(obj: any, depth?: integer): string|nil, string|nil readable, bounded property list
---@field classOf fun(obj: any): string|nil, any|nil class name, then the class object
---@field functions fun(obj: any): string[], string|nil function names on the class/super chain
---@field eventLog Pndm.EventLog opt-in bounded event logger
---@field scenario Pndm.ScenarioControls isolated scenario controls and hot reload trigger

-- Native globals (installed by the runtime, not by this module).
---@param outDir string
---@param filter? string package prefix such as "/Script/Bacchus" or "/Game/Bacchus"
---@return Pndm.DumpSummary|nil, string|nil
function DumpReflection(outDir, filter) end

---@param object any
---@param depth? integer 0..8 (default 2)
---@return string|nil, string|nil
function InspectObject(object, depth) end

---@param object any
---@return string[]
function GetObjectFunctions(object) end
