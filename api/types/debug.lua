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
---@field status "reloaded"|"validation_failed"|"restart_required"|"activation_failed"|"cleanup_failed"|"busy"|"unavailable"|"error"
---@field restartRequired boolean
---@field reason? string
---@field reloaded? integer
---@field mods? string[] affected mod ids (reloaded mods, or other mods reloaded after a cleanup failure)
---@field failed? string[] cleanup-only ids whose cleanup failed and require a restart (activation failures stay in errors)
---@field errors? table[] deterministic entries with id/kind/message (activation and dependency failures, validation, or cleanup)
---@field elapsedMs? number

---@class Pndm.ScenarioControls
---@field begin fun(name: string, opts?: { clearEventLog?: boolean, eventLog?: boolean|table }): Pndm.ScenarioStatus
---@field finish fun(): Pndm.ScenarioSummary
---@field status fun(): Pndm.ScenarioStatus
---@field defer fun(label: string, fn: fun()): boolean, string|nil
---@field reload fun(): Pndm.ReloadResult
---@field resetState fun(): boolean
---@field run fun(name: string, fn: fun(), opts?: table): boolean, any, Pndm.ScenarioSummary

---@class Pndm.ProfilerRow
---@field kind string
---@field label string
---@field calls integer
---@field errors integer
---@field totalMs number
---@field avgMs number
---@field maxMs number
---@field lastMs number

---@class Pndm.ProfilerMod
---@field mod string
---@field calls integer
---@field errors integer
---@field totalMs number
---@field maxMs number
---@field rows Pndm.ProfilerRow[]

---@class Pndm.ProfilerSnapshot
---@field enabled boolean
---@field elapsed number
---@field totalCalls integer
---@field totalMs number
---@field mods Pndm.ProfilerMod[]

---@class Pndm.Profiler
---@field enable fun(): boolean
---@field disable fun(): boolean
---@field isEnabled fun(): boolean
---@field reset fun(): boolean
---@field snapshot fun(filter?: string): Pndm.ProfilerSnapshot
---@field dashboard fun(opts?: { top?: integer, mod?: string }): string
---@field measure fun(label: string, fn: fun(...: any): any, ...: any): any
---@field write fun(name?: string): { text: string, json: string }|nil, string|nil
---@field show fun(opts?: { x?: number, y?: number, width?: number, height?: number, top?: integer }): Pndm.UIPanel|nil, string|nil
---@field hide fun(): boolean

---@class Pndm.InspectorEntry
---@field object any
---@field name string
---@field fullName string
---@field class string|nil

---@class Pndm.InspectorProperty
---@field name string
---@field kind string|nil
---@field value string
---@field raw string

---@class Pndm.InspectorSnapshot
---@field valid boolean
---@field name string|nil
---@field fullName string
---@field class string|nil
---@field properties Pndm.InspectorProperty[]
---@field functions string[]
---@field raw string|nil

---@class Pndm.InspectorDiff
---@field changed { name: string, before: any, after: any }[]
---@field added { name: string, value: any }[]
---@field removed { name: string, value: any }[]

---@class Pndm.InspectorWatchHandle
---@field stop fun(): boolean
---@field isActive fun(): boolean
---@field poll fun(): table|nil, table|nil
---@field last fun(): table<string, string>

---@class Pndm.Inspector
---@field find fun(query: string, opts?: { filter?: string, limit?: integer, includeCDO?: boolean }): Pndm.InspectorEntry[], string|nil
---@field snapshot fun(obj: any, opts?: { depth?: integer, filter?: string, includeFunctions?: boolean }): Pndm.InspectorSnapshot|nil, string|nil
---@field diff fun(before: Pndm.InspectorSnapshot|table, after: Pndm.InspectorSnapshot|table): Pndm.InspectorDiff
---@field readPath fun(obj: any, propPath: string): any, string|nil
---@field watch fun(target: any, propPaths: string|string[], opts: { intervalMs?: integer, onChange: fun(changes: table[], values: table) }): Pndm.InspectorWatchHandle|nil, string|nil
---@field show fun(targetOrQuery: any, opts?: { depth?: integer, filter?: string, includeCDO?: boolean, maxRows?: integer, x?: number, y?: number, width?: number, height?: number }): Pndm.UIPanel|nil, string|nil
---@field hide fun(): boolean

---@class Pndm.Debug
---@field modId string
---@field dump fun(filter?: string): Pndm.DumpSummary|nil, string|nil writes one JSON per package plus `reflection.usmap`
---@field inspect fun(obj: any, depth?: integer): string|nil, string|nil readable, bounded property list
---@field classOf fun(obj: any): string|nil, any|nil class name, then the class object
---@field functions fun(obj: any): string[], string|nil function names on the class/super chain
---@field eventLog Pndm.EventLog opt-in bounded event logger
---@field scenario Pndm.ScenarioControls isolated scenario controls and hot reload trigger
---@field profiler Pndm.Profiler per-mod callback profiling dashboard
---@field inspector Pndm.Inspector live object search, snapshot, diff, watch and panel
---@field conflicts fun(): string|nil, string|nil readable multi-line conflict summary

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
