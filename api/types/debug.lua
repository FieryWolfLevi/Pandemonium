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

---@class Pndm.Debug
---@field modId string
---@field dump fun(filter?: string): Pndm.DumpSummary|nil, string|nil writes one JSON per package plus `reflection.usmap`
---@field inspect fun(obj: any, depth?: integer): string|nil, string|nil readable, bounded property list
---@field classOf fun(obj: any): string|nil, any|nil class name, then the class object
---@field functions fun(obj: any): string[], string|nil function names on the class/super chain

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
