---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.storage`.
-- Guide: docs/api/storage.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.StorageMigrationFn fun(data: table, fromVersion: integer): table|boolean|nil, string|nil
---@alias Pndm.StorageMigrateAllFn fun(data: table, fromVersion: integer, toVersion: integer): table|boolean|nil, string|nil

---@class Pndm.StorageOpenOpts
---@field name? string store name inside the mod's saveNamespace (default "default")
---@field version? integer target schema version >= 1 (default 1)
---@field defaults? table initial key/value pairs when creating a new store
---@field migrations? table<integer, Pndm.StorageMigrationFn> step-by-step migration hooks keyed by target version
---@field migrate? Pndm.StorageMigrateAllFn catch-all migration hook(data, fromVersion, toVersion)
---@field allowDowngrade? boolean allow opening a store with a newer stored schemaVersion (default false)
---@field namespace? string must match the mod's effective saveNamespace if provided
---@field autoSave? boolean flush to disk automatically on set/delete/clear (default true)

---@class Pndm.StorageHandle
---@field get fun(self: Pndm.StorageHandle, key: string, default?: any): any
---@field set fun(self: Pndm.StorageHandle, key: string, value: any): boolean, string|nil
---@field delete fun(self: Pndm.StorageHandle, key: string): boolean, string|nil
---@field has fun(self: Pndm.StorageHandle, key: string): boolean
---@field all fun(self: Pndm.StorageHandle): table
---@field clear fun(self: Pndm.StorageHandle): boolean, string|nil
---@field save fun(self: Pndm.StorageHandle): boolean, string|nil
---@field flush fun(self: Pndm.StorageHandle): boolean, string|nil
---@field reload fun(self: Pndm.StorageHandle): boolean, string|nil
---@field version fun(self: Pndm.StorageHandle): integer
---@field namespace fun(self: Pndm.StorageHandle): string
---@field path fun(self: Pndm.StorageHandle): string
---@field isOpen fun(self: Pndm.StorageHandle): boolean
---@field close fun(self: Pndm.StorageHandle): boolean, string|nil

---@class Pndm.Storage
---@field open fun(opts?: string|Pndm.StorageOpenOpts): Pndm.StorageHandle|nil, string|nil
---@field namespace fun(): string returns the mod's effective saveNamespace (mod.json saveNamespace or mod id)
---@field list fun(): string[] lists store names in this mod's saveNamespace
---@field delete fun(name?: string): boolean, string|nil deletes a store in this mod's saveNamespace
