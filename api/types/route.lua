---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.route`.
-- Guide: docs/api/route.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.RoutePersist "run"|"save"

---@class Pndm.RouteOptions
---@field persist? Pndm.RoutePersist "run" (default): in memory for this game process; "save": Mod.data

---@class Pndm.RouteStepDef
---@field name string step name
---@field room? string target room or zone name for multi-room routes
---@field interactable? string optional associated interactable id
---@field onEnter? fun(room: string, info: Pndm.RoomInfo, route: Pndm.Route) called when entering this step's room while bound

---@class Pndm.RouteStepInfo
---@field name string
---@field room? string
---@field interactable? string

---@class Pndm.RouteProgress
---@field index? integer 1-based step index, nil when complete
---@field total integer number of steps
---@field current? string current step, nil when complete
---@field complete boolean
---@field room? string current step's room, if any

---@class Pndm.Route
---@field id string
---@field persist Pndm.RoutePersist
---@field steps string[]
---@field current fun(): string|nil current step (nil when complete)
---@field next fun(): string|nil next step (nil on the last step)
---@field is fun(step: string|integer): boolean
---@field isComplete fun(): boolean
---@field progress fun(): Pndm.RouteProgress
---@field room fun(): string|nil current step's target room, if defined
---@field stepInfo fun(step?: string|integer): Pndm.RouteStepInfo|nil metadata for a step (defaults to current)
---@field bindWorld fun(worldApi?: Pndm.World): fun()|nil, string|nil subscribe to room entry events for multi-room step callbacks
---@field advance fun(step?: string|integer): boolean, string|nil returns true, newCurrent or false, err
---@field reset fun(): boolean back to the first step, completion callbacks stay installed
---@field onComplete fun(fn: fun()): fun() returns unsubscribe; runs immediately if already complete

---@class Pndm.Routes
---@field new fun(id: string|integer, steps: (string|integer|Pndm.RouteStepDef)[], opts?: Pndm.RouteOptions|Pndm.RoutePersist): Pndm.Route
---@field get fun(id: string|integer): Pndm.Route|nil
---@field clearRun fun(): integer clear every "run" route; called automatically on new game, zero-lives game over and every ending
