---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.safe`.
-- Guide: docs/api/safe.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.SafeWeakRefInfo
---@field valid boolean
---@field label? string
---@field fullName? string
---@field className? string
---@field released boolean
---@field lastError? string

---@class Pndm.SafeWeakRef
---@field isValid fun(self: Pndm.SafeWeakRef): boolean
---@field get fun(self: Pndm.SafeWeakRef): any|nil, string|nil
---@field with fun(self: Pndm.SafeWeakRef, fn: fun(obj: any): any): boolean, any
---@field read fun(self: Pndm.SafeWeakRef, propPath: string): any|nil, string|nil
---@field write fun(self: Pndm.SafeWeakRef, propPath: string, value: any): boolean, string|nil
---@field info fun(self: Pndm.SafeWeakRef): Pndm.SafeWeakRefInfo
---@field release fun(self: Pndm.SafeWeakRef): boolean

---@class Pndm.SafeFindOptions
---@field className? string restrict name lookup to instances of this class
---@field byName? boolean force Mod.findByName lookup
---@field weak? boolean wrap the found object in a Pndm.SafeWeakRef
---@field label? string diagnostic label when weak = true
---@field warn? boolean log a warning if no valid live object is found

---@class Pndm.SafeHookOptions: Pndm.HookOptions
---@field allowInvalidSelf? boolean skip the IsValid(self) guard (default false)

---@class Pndm.SafeHookStats
---@field path string
---@field active boolean
---@field calls integer
---@field errors integer
---@field skippedInvalidSelf integer
---@field lastError? string

---@class Pndm.SafeHookHandle
---@field path string
---@field id? integer
---@field ids integer[]
---@field unhook fun(): boolean
---@field isActive fun(): boolean
---@field stats fun(): Pndm.SafeHookStats

---@class Pndm.SafePatchOptions
---@field className? string class filter when target is a lookup string
---@field byName? boolean force Mod.findByName when target is a lookup string
---@field verify? boolean read back the property after writing (default true)
---@field allowNilOriginal? boolean allow patching when reading original returns nil (default false)
---@field strictRestore? boolean treat an invalid target on restore as a cleanup error (default false)

---@class Pndm.SafePatchInfo
---@field property string
---@field active boolean
---@field targetName? string
---@field className? string
---@field original any
---@field value any
---@field restored boolean
---@field lastError? string

---@class Pndm.SafePatchHandle
---@field restore fun(self?: Pndm.SafePatchHandle): boolean, string|nil
---@field isActive fun(self?: Pndm.SafePatchHandle): boolean
---@field info fun(self?: Pndm.SafePatchHandle): Pndm.SafePatchInfo

---@class Pndm.Safe
local Safe = {}

---Wrap a live UObject in a lifetime-validated weak reference.
---@param obj any
---@param labelOrOpts? string|{ label?: string }
---@return Pndm.SafeWeakRef|nil, string|nil
function Safe.weakRef(obj, labelOrOpts) end

---Find a live UObject (or SafeWeakRef when opts.weak = true) with diagnostics.
---@param target string
---@param opts? Pndm.SafeFindOptions
---@return any|nil, string|nil
function Safe.find(target, opts) end

---Register a lifetime-validated hook with diagnostics and automatic teardown.
---@param path string
---@param preOrOpts fun(self: any, ...: any)|Pndm.SafeHookOptions
---@param post? fun(self: any, ...: any)
---@return Pndm.SafeHookHandle|nil, string|nil
function Safe.hook(path, preOrOpts, post) end

---Safely patch a reflected property with read-back verification and automatic teardown.
---@param target any UObject, Pndm.SafeWeakRef, or lookup string
---@param propPath string dotted property path
---@param value any
---@param opts? Pndm.SafePatchOptions
---@return Pndm.SafePatchHandle|nil, string|nil
function Safe.patchProperty(target, propPath, value, opts) end
