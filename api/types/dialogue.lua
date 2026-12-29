---@meta
-- PandemoniumAPI: LuaLS annotations for `Mod.dialogue`: dialogue, voice, reactions and subtitles.
-- Guide: docs/api/dialogue.md
-- Read by lua-language-server only; never loaded by the game.

---@alias Pndm.DialogueReactionEvent
---| "drink" Femme or the player drinks; ctx.drink is the first glass, ctx.drinks the list
---| "trick" a card is used; ctx.trick / ctx.card
---| "win" the battle ended in a win or overkill; ctx.result
---| "lose" the battle ended in a loss or overkill loss; ctx.result
---| "draw" the battle ended in a draw; ctx.result
---| "ruleChange" Femme changed the house rules; ctx.rules
---| "soul" a soul was gained; ctx.soul (needs a game integration or Mod.dialogue.emit)
---| "barTalk" a bar-talk line started; ctx.key, ctx.text, ctx.speaker
---| "turnStart" a new turn started; ctx.state, ctx.turn

---@class Pndm.DialogueSayOptions
---@field voice? string|false explicit SoundWave asset path or a WAV/OGG/MP3/FLAC file in the mod folder, or false to disable the voice
---@field lang? string language code for the text lookup (default: the game's current language)
---@field seconds? number how long to keep the line active before the next queued line (default: voice length or estimate)
---@field volume? number voice volume multiplier (default 1)
---@field pitch? number voice pitch multiplier (default 1)
---@field native? boolean attempt the native dialogue-request path first (default true; the widget is used as fallback)
---@field onFinished? fun() called after the line's display time (same as handle:onFinished)

---@class Pndm.DialogueHandle
---@field key? string text key ("say") or nil for a subtitle-only message
---@field cancel fun(self: Pndm.DialogueHandle): boolean
---@field isActive fun(self: Pndm.DialogueHandle): boolean
---@field onFinished fun(self: Pndm.DialogueHandle, fn: fun()): boolean called after the line's display time

---@class Pndm.DialogueAddDef
---@field key string unique text key, letters/digits/underscore/dash/dot
---@field text table<string, string>|string per-language text, e.g. `{ en = "...", ja = "..." }`; a string means en
---@field voice? string cooked SoundWave asset path, or a WAV/OGG/MP3/FLAC file in the mod folder; nil tries the conventional voice path
---@field group? string text table group (default "Event")

---@class Pndm.DialogueLineEdit
---@field text? table<string, string>|string new subtitle text; nil keeps the game's text
---@field voice? string WAV/OGG/MP3/FLAC file in the mod folder; nil keeps the game's voice

---@class Pndm.DialoguePoolEntry
---@field key string text key returned when this entry wins
---@field weight? number relative weight (default 1; 0 disables)
---@field when? fun(ctx: table): boolean extra condition

---@class Pndm.DialogueChoiceOption
---@field text string localized Mod.text key when present, otherwise the literal button label
---@field when? fun(): boolean include this option only when true; errors exclude it and are logged
---@field onPick? fun() called once when this option is selected

---@class Pndm.DialogueInjectChoiceContext
---@field choices string[] original choice labels
---@field count integer number of original choices
---@field widget userdata BCS_ChoiceListWidget instance

---@class Pndm.DialogueInjectChoicePickContext
---@field index integer 0-based index of the selected choice
---@field baseCount integer number of original choices
---@field widget userdata|nil BCS_ChoiceListWidget instance
---@field host userdata|nil WaitChoice or MenuRootWidget host

---@class Pndm.DialogueInjectChoiceDef
---@field text string localized Mod.text key or literal button label
---@field when? fun(ctx: Pndm.DialogueInjectChoiceContext): boolean include only when true
---@field onPick fun(ctx: Pndm.DialogueInjectChoicePickContext): integer|nil called when selected; optionally return a 0-based original index to forward
---@field order? number sort order among injected choices (default 0)
---@field forwardIndex? integer optional fallback 0-based original index to forward

---@class Pndm.DialogueInjectChoiceHandle
---@field active boolean
---@field off fun(self: Pndm.DialogueInjectChoiceHandle): boolean
---@field isActive fun(self: Pndm.DialogueInjectChoiceHandle): boolean

---@class Pndm.DialogueChoiceDef
---@field prompt string existing game or Mod.text key used as the modal title
---@field options Pndm.DialogueChoiceOption[] options for this standalone prompt

---@class Pndm.DialoguePicker
---@field entries Pndm.DialoguePoolEntry[]
---@field pick fun(self: Pndm.DialoguePicker, ctx?: table, rng?: any): string|nil
---@field say fun(self: Pndm.DialoguePicker, ctx?: table, opts?: Pndm.DialogueSayOptions): Pndm.DialogueHandle|nil, string|nil
---@operator call: fun(ctx?: table, rng?: any): string|nil

---@class Pndm.Dialogue
---@field add fun(def: Pndm.DialogueAddDef): boolean|nil, string|nil
---@field addLine fun(def: Pndm.DialogueAddDef): boolean|nil, string|nil alias of add() that documents runtime voice files; `voice` may be a WAV/OGG/MP3/FLAC file in the mod folder
---@field say fun(key: string, opts?: Pndm.DialogueSayOptions): Pndm.DialogueHandle|nil, string|nil
---@field replace fun(key: string, newKeyOrText: string|{ key?: string, text?: string }): boolean|nil, string|nil
---@field replaceLine fun(key: string, edit: Pndm.DialogueLineEdit): boolean|nil, string|nil replace the displayed text and/or the voice of an existing line at the dialogue request (the original SoundWave is muted)
---@field restoreLine fun(key: string): boolean, string|nil undo replaceLine(key) installed by this mod
---@field redirect fun(oldKey: string, newKey: string): boolean|nil, string|nil
---@field react fun(event: Pndm.DialogueReactionEvent, fn: fun(ctx: table): string|nil): fun() returns an unsubscribe function
---@field pool fun(entries: (Pndm.DialoguePoolEntry|string)[]): Pndm.DialoguePicker|nil, string|nil
---@field subtitle fun(text: string, seconds?: number): Pndm.DialogueHandle|nil, string|nil
---@field choice fun(def: Pndm.DialogueChoiceDef): table|nil, string|nil show a standalone mod-owned choice modal using Mod.ui.message; does not inject into game-owned choices
---@field injectChoice fun(def: Pndm.DialogueInjectChoiceDef): Pndm.DialogueInjectChoiceHandle|nil, string|nil inject a custom choice option into game-owned choice dialogs
---@field emit fun(event: Pndm.DialogueReactionEvent, ctx?: table): integer advanced: feed a reaction from a custom integration
---@field lipSync fun(opts?: Pndm.LipSyncOptions): Pndm.LipSyncHandle|nil, string|nil wrap BCS_FamLipSyncComponent: configure the mouth table/movie component/target material and reset the mouth animation
---@field lipSyncState fun(opts?: table): Pndm.LipSyncState|nil, string|nil read the live BCS_FamLipSyncComponent identity, movie component name, mouth table and clip count
---@field stopLipSync fun(reason?: string): boolean restore the component fields and reset the lip-sync animation

---@class Pndm.LipSyncOptions
---@field component? userdata explicit BCS_FamLipSyncComponent (defaults to the live component)
---@field mouthTable? string|userdata BCS_FamMouthDataAsset or `/Game/...` path (default keeps the component's table)
---@field movieName? string Name of the movie component that shows the mouth (default keeps the component's name)
---@field material? userdata target material passed to SetTargetMaterial (default keeps the component's material)
---@field reset? boolean call ResetLipSync after applying the options (default true)
---@field seconds? number optional auto-restore delay in seconds (default 0 = until stopped)
---@field onComplete? fun(completed: boolean, reason?: string)

---@class Pndm.LipSyncHandle
---@field id integer
---@field kind "lipsync"
---@field active boolean
---@field component userdata BCS_FamLipSyncComponent being driven
---@field mouthTable? userdata current BCS_FamMouthDataAsset
---@field movieName? string current movie component name
---@field material? userdata current target material (the material whose MouthVisible scalar is driven)
---@field mouthOpen? number last MouthVisible level driven by speak()/setMouth()
---@field subsystem userdata alias of component
---@field isActive fun(self: Pndm.LipSyncHandle): boolean
---@field stop fun(self: Pndm.LipSyncHandle, reason?: string): boolean, string|nil
---@field reset fun(self: Pndm.LipSyncHandle): boolean call ResetLipSync again and close the driven mouth
---@field speak fun(self: Pndm.LipSyncHandle, seconds?: number, level?: number): boolean, string|nil drive the mouth material's MouthVisible scalar to level (default 0.5s, 0.85) and close it after seconds
---@field setMouth fun(self: Pndm.LipSyncHandle, level: number): boolean, string|nil set MouthVisible immediately to 0..1 without a timer
---@field update fun(self: Pndm.LipSyncHandle, opts: Pndm.LipSyncOptions): boolean, string|nil apply more options and reset
---@field onComplete fun(self: Pndm.LipSyncHandle, fn: fun(completed: boolean, reason?: string)): Pndm.LipSyncHandle
---@field onInterrupt fun(self: Pndm.LipSyncHandle, fn: fun(reason?: string)): Pndm.LipSyncHandle

---@class Pndm.LipSyncState
---@field available boolean
---@field component userdata BCS_FamLipSyncComponent
---@field owner? userdata owning actor (BCS_Drinker_Bartender)
---@field movieName? string current MovieComponentName
---@field mouthTable? userdata current MouthTable asset
---@field clips integer number of mouth clips in MouthTable
---@field material? userdata current target material (MovieMaterial or PlaneMovie slot 0)

---@class Pndm.DrinkDef
---@field reaction? string[] text keys said when this drink is drunk (wired by the drink integration)
