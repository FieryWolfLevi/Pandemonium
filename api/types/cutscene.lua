---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.cutscene`.
-- Guide: docs/api/cutscene.md
-- Read by lua-language-server only; never loaded by the game.

---@class Pndm.CutsceneStep
---@field say? string dialogue key to speak
---@field subtitle? string subtitle text to display
---@field wait? number seconds to wait after this step
---@field fn? fun() callback to run for this step
---@field opts? Pndm.DialogueSayOptions

---@class Pndm.CutsceneRunnerContext
---@field finish fun() mark the cutscene completed
---@field isCancelled fun(): boolean true once interrupted or mod disabled
---@field wait fun(seconds: number, fn: fun()) schedule a step that cancels on interruption

---@class Pndm.CutscenePlayOptions
---@field source? string|userdata|Pndm.CutsceneStep[]|fun(ctx: Pndm.CutsceneRunnerContext)
---@field run? fun(ctx: Pndm.CutsceneRunnerContext)
---@field steps? Pndm.CutsceneStep[]
---@field skippable? boolean allow Escape to interrupt with "skipped" (default true)
---@field hideHud? boolean hide gameplay HUD during playback and restore on end/interrupt (default true)
---@field pause? boolean pause game world during playback and restore on end/interrupt (default false)
---@field audio? string mod-relative audio file to play on the voice bus
---@field volume? number audio volume 0..2 (default 1)
---@field maxSeconds? number safety timeout that interrupts with "timeout"
---@field onComplete? fun(completed: boolean, reason?: string) called once on natural end or interruption
---@field onInterrupt? fun(reason?: string) called once when interrupted

---@class Pndm.CutsceneHandle
---@field id integer
---@field kind "video"|"sequence"|"script"|"steps"|"custom"|"object"
---@field isPlaying fun(self: Pndm.CutsceneHandle): boolean
---@field stop fun(self: Pndm.CutsceneHandle, reason?: string): boolean
---@field skip fun(self: Pndm.CutsceneHandle): boolean
---@field interrupt fun(self: Pndm.CutsceneHandle, reason?: string): boolean
---@field onComplete fun(self: Pndm.CutsceneHandle, fn: fun(completed: boolean, reason?: string)): Pndm.CutsceneHandle
---@field onInterrupt fun(self: Pndm.CutsceneHandle, fn: fun(reason?: string)): Pndm.CutsceneHandle

---@class Pndm.Cutscene
---@field apiVersion string same as Mod.apiVersion
---@field play fun(sourceOrOpts: string|userdata|Pndm.CutscenePlayOptions|Pndm.CutsceneStep[]|fun(ctx: Pndm.CutsceneRunnerContext), opts?: Pndm.CutscenePlayOptions): Pndm.CutsceneHandle|nil, string|nil
---@field stop fun(reason?: string): boolean
---@field isPlaying fun(): boolean
---@field current fun(): Pndm.CutsceneHandle|nil
