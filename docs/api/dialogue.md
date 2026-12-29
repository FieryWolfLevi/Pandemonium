# Dialogue, voice and reactions

Runnable examples: [TextPack](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/TextPack), [ChobiStory](https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples/ChobiStory).

`Mod.dialogue` plays the game's dialogue lines, adds your own localized lines, replaces or redirects existing
lines, reacts to battle events, picks weighted lines and shows subtitle-only messages. The game's own dialogue
widget is used for the text, so the subtitle uses the game font and language settings.

> Translated custom lines need `Mod.text`; if it is unavailable, an added line
> still works as a literal subtitle but is not translated by the game.

## Quick start

```lua
-- add a line (en is the fallback for the other 14 game languages)
Mod.dialogue.add{
    key = "MYMOD_HELLO",
    text = { en = "Well, look who crawled out of the bottle.", ja = "…" },
}

-- play it: subtitle in the current language + voice if the asset exists
Mod.dialogue.say("MYMOD_HELLO")

-- a message with no voice and no Femme line
Mod.dialogue.subtitle("Coins +7", 3)

-- open a standalone, mod-owned choice prompt
Mod.dialogue.choice{
    prompt = "MYMOD_CHOICE_PROMPT", -- an existing game or Mod.text key
    options = {
        { text = "MYMOD_OPTION_FIRST", when = function() return true end,
          onPick = function() Mod.log("first selected") end },
        { text = "Leave", onPick = function() Mod.log("left") end }, -- literal if no text key exists
    },
}
```

## Adding a line

```lua
Mod.dialogue.add{
    key = "MYMOD_TOAST",              -- unique, letters/digits/_/-/.
    text = {
        en = "To hell with it!",
        ja = "……",
    },
    voice = "/Game/Bacchus/Audio/Voice/MYMOD_TOAST", -- optional cooked SoundWave
    group = "Event",                  -- optional text table group (default "Event")
}
```

- `text` may be a string (shorthand for `en`) or a table of language codes. Missing languages fall back to
  `en`, then to any language that is present.
- `voice` may be a **WAV/OGG/MP3/FLAC file in your mod folder** (played through `Mod.audio.playFile`, no cooking
  needed), a cooked `SoundWave` asset path (usually from a pak), or `false` for no voice. If `voice` is omitted,
  the conventional `/Game/Bacchus/Audio/Voice/<KEY>` asset is used when it exists.
- The same key may only be added by one mod. Re-adding your own key updates it.

`Mod.dialogue.addLine{...}` is an alias of `add` that spells out the voice-file use case. Both accept the same
fields:

```lua
Mod.dialogue.addLine{
    key = "MYMOD_GREETING",
    text = { en = "Another round?" },
    voice = "voice/greeting.ogg", -- mod folder: Mods/MyMod/voice/greeting.ogg
}
Mod.dialogue.say("MYMOD_GREETING")  -- subtitle + the file on the "voice" bus
```

## Standalone choices

`Mod.dialogue.choice{ prompt, options }` displays a modal through `Mod.ui.message`. `prompt` is looked up through
the existing `Mod.text` path (including game text); each option's `text` uses the same lookup and falls back to
the literal string. An optional `when()` condition controls whether the option appears. Its optional `onPick()`
callback runs at most once and is protected from errors; condition errors are logged and exclude that option.
The call returns the message handle, which is closed when the mod is disabled. Missing prompt text, unavailable UI,
invalid options, or an empty eligible option list returns `nil, error` without opening a prompt.

This API creates a separate mod-owned prompt. It does not alter choices in game scripts. Injection into choices
owned by ChobiScript remains unavailable until the `ChobiSetChoices` signature and lifecycle are confirmed.

## Saying a line

```lua
local handle = Mod.dialogue.say("BATTLE_BOTTLE_PHASE000_450")
local h2 = Mod.dialogue.say("MYMOD_HELLO", {
    voice = "/Game/Bacchus/Audio/Voice/OTHER", -- override the voice
    lang = "de",                              -- override the text language
    seconds = 4,                              -- override how long the line stays active
    volume = 0.8,
    pitch = 1.0,
    native = false,                           -- skip the native request attempt
})
handle:onFinished(function() Mod.log("line finished") end)
```

`say` returns a handle with `:cancel()`, `:isActive()` and `:onFinished(fn)`. The finish time is based on the
voice's duration when it can be read, otherwise on the text length; it is an estimate, not a callback from the
game.

The game's native dialogue-request path is tried first (best effort). The subtitle widget and `PlaySound2D` are
always used as the reliable path, so a line still appears if that request API behaves differently in your build.

## Replacing and redirecting lines

```lua
-- replace the displayed text (the original voice still plays)
Mod.dialogue.replace("BATTLE_BOTTLE_PHASE000_450", "Russian roulette, with hell's liquor.")

-- redirect to another key: that key's text and voice are used
Mod.dialogue.redirect("BATTLE_BOTTLE_PHASE000_450", "MYMOD_BOTTLE_REPLY")
```

`replace(key, value)` treats `value` as a text key when it looks like one (`UPPER_CASE_KEYS`) or exists in the
text tables, otherwise as literal text. Use `replace(key, { text = "..." })` or `replace(key, { key = "..." })`
to be explicit. Replacements apply when the game requests that key; the text is shown through the dialogue widget
a moment after the game sets its own line.

### Replacing the voice file too

`replaceLine` replaces the displayed text **and** the voice of a game line. The original `SoundWave` is muted and
your file plays when the line is shown, so there is no overlapping game voice:

```lua
-- mod folder: Mods/MyMod/voice/bottle_450.ogg
Mod.dialogue.replaceLine("BATTLE_BOTTLE_PHASE000_450", {
    text = { en = "Russian roulette, with hell's liquor.", ja = "……" }, -- optional
    voice = "voice/bottle_450.ogg",                                     -- optional
})
```

Both fields are optional but at least one is required. `text` needs `en`; other languages fall back to it.
`voice` must be a WAV/OGG/MP3/FLAC file. For a cooked `SoundWave` target or a non-dialogue sound, use
`Mod.audio.replace` instead.

```lua
Mod.dialogue.restoreLine("BATTLE_BOTTLE_PHASE000_450")  -- text and voice back to the game's
```

`restoreLine` only removes a replacement installed by your mod. `replaceLine` and the voice replacement are
also undone automatically when your mod is disabled. Replacing the same key again replaces your previous edit.

## Reactions

```lua
local off = Mod.dialogue.react("drink", function(ctx)
    if ctx.who == "fam" and ctx.drink and ctx.drink.alcohol >= 5 then
        return "MYMOD_STRONG_REACTION"   -- returned key is said (rate limited)
    end
end)

-- later
off()
```

Supported events: `drink`, `trick`, `win`, `lose`, `draw`, `ruleChange`, `soul`, `barTalk`, `turnStart`.

| Event | `ctx` fields |
|---|---|
| `drink` | `who` ("player"/"fam"), `drink` (first glass), `drinks`, `state`, `player`, `fam` |
| `trick` | `trick` / `card` (`{id, name}`), `state` |
| `win`, `lose`, `draw` | `result` (`win`, `overkill`, `lose`, `overkillLose`, `draw`), `state` |
| `ruleChange` | `rules` / `ruleIds`, `state` |
| `soul` | `soul`, `state` (needs a game integration or `emit`) |
| `barTalk` | `key`, `text`, `speaker`, `state` |
| `turnStart` | `state`, `turn` |

All contexts have `event` and `state` (the same payload as `Mod.game.state()`). Returning a text key says that
line; returning `nil` does nothing. Handler errors are caught and logged with your mod id.

`win`/`lose`/`draw` use the battle-end event when the game exposes it; `ruleChange` uses the rule-change event.
`soul` and, on builds without the bar-talk key, `barTalk` may need an integration. You can feed any reaction
yourself with the advanced call:

```lua
Mod.dialogue.emit("soul", { soul = { id = 5001, name = "Lost Soul" } })
```

## Weighted pools

```lua
local greetings = Mod.dialogue.pool{
    { key = "MYMOD_GREET_A", weight = 3 },
    { key = "MYMOD_GREET_B", weight = 1 },
    { key = "MYMOD_GREET_RUDE", weight = 1, when = function(ctx) return ctx.turn > 10 end },
}

local key = greetings(ctx)              -- weighted pick (honours when)
greetings:say(ctx)                      -- pick and say in one call
```

`when(ctx)` is called for every entry; a throwing condition skips that entry. Weight `0` disables an entry.
`pool` accepts bare strings as weight-1 entries. Pass `{ seed = 42 }` as the second argument to get a deterministic
picker (`Mod.util.random`).

## Subtitles only

```lua
Mod.dialogue.subtitle("Mod message", 4)   -- shown through the dialogue box; Mod.ui.subtitle is the separate overlay of docs/api/ui_widgets.md
```

Subtitle messages use the game's dialogue widget and no voice. If no dialogue widget is alive (for example on the
title screen), they fall back to `Mod.ui.toast`.

## Queue and rate limit

Mod lines are played one at a time; the rest are queued. A line occupies the slot for its voice duration or
`seconds` (minimum 0.5 s). This keeps two mods, or two reactions in the same event, from talking over each other.
The queue holds up to 64 lines. Queued lines of a disabled mod are dropped.

## Per-drink shortcut

`Mod.game.drinks.add` accepts an optional `reaction` list. When that drink is drunk, one of the keys is picked and
said:

```lua
Mod.game.drinks.add{
    id = 2001,
    name = "Moonshine Mule",
    alcohol = 7,
    reaction = { "MYMOD_MOONSHINE_REACT_A", "MYMOD_MOONSHINE_REACT_B" },
}
```

The keys must be added with `Mod.dialogue.add` (or exist in the game's text tables). This shortcut is wired by
the loader's drink integration; no extra call is needed from the mod.

## Injecting choices into game dialogs

`Mod.dialogue.injectChoice(def)` appends a custom choice option to game-owned choice dialogs (`BCS_ChoiceListWidget` / `BCS_ChobiCommand_WaitChoice`):

```lua
local handle = Mod.dialogue.injectChoice({
    text = "Ask about the secret menu",
    when = function(ctx) return ctx.count >= 1 end,
    onPick = function(pickCtx)
        Mod.dialogue.subtitle("She smiles knowingly.", 3)
    end,
})
```

If `onPick` returns a 0-based original choice index (or `forwardIndex` is set), the selection forwards to that game choice;
otherwise the injected choice is handled cleanly without triggering an out-of-bounds game choice. Call `handle:off()` to remove
it (also removed automatically when the mod is disabled).

## Limitations

- Voice files need the loader's native audio (`PndmAudio`). Without it the subtitle still shows and a warning is
  logged once; cooked `SoundWave` paths keep working through the game.
- A voice replacement relies on the dialogue text being present in `Mod.text` (the reverse index maps the
  displayed line back to its key). If the text table is missing, the audio component poll is used as a fallback.
- `onFinished` is time-based until the game's dialogue delegates are exposed.
- Subtitles are intended for the in-game dialogue widget; outside it they become toasts.
- `soul` reactions need a game event or an explicit `emit` call on current game builds.

## Lip-sync control

`Mod.dialogue.lipSync(opts)` wraps the live `BCS_FamLipSyncComponent` (normally attached to the
bartender as `BP_BT0000_C.FamLipSync`). Custom dialogue and voice mods can point the component at another
`BCS_FamMouthDataAsset`, change its `MovieComponentName`, supply the material used by
`SetTargetMaterial`, and call `ResetLipSync` to return the mouth to its idle frame.

```lua
local lip = Mod.dialogue.lipSync({
    mouthTable = "/Game/Bacchus/Art/Character/Fam/Mouth/DA_FamMouthTable",
    movieName = "PlaneMovie",
    reset = true,
})

local state = Mod.dialogue.lipSyncState() -- { available, component, owner, movieName, mouthTable, clips, material }
lip:update({ movieName = "PlaneMovie" })  -- apply more options and reset again
lip:speak(0.8, 0.85)                      -- drive MouthVisible to 0.85 for 0.8s, then close it
lip:setMouth(0)                           -- close the mouth immediately (0..1)
lip:reset()                               -- ResetLipSync without changing the fields
lip:stop()                                -- restore the previous MouthTable/MovieComponentName and reset
```

`BCS_FamLipSyncComponent` drives the target material's `MouthVisible` scalar while the game plays a
voiced line. `handle:speak(seconds?, level?)` drives the same scalar for custom dialogue lines that do not
go through the game's voice event (`seconds` default 0.5, `level` default 0.85), and returns the mouth to
0 when the timer ends or the handle stops. `handle:setMouth(level)` sets it immediately for frame-by-frame
custom lip-sync. Pass `material = mid` (a `MaterialInstanceDynamic` made from the Fam movie material) to
drive a dedicated instance; without `material`, the component's current material is used.

Only the fields still holding this mod's values are restored; if another owner changed `MouthTable` or
`MovieComponentName` meanwhile, their change is left in place. Starting another `lipSync` supersedes the
previous handle. The handle is cleaned up automatically when the mod is disabled. If the component is
missing, a mouth-table asset cannot be loaded, or `ResetLipSync` fails, the call returns `nil, err` and
rolls back fields it already changed. Lip-sync is a native mouth-material animation; the subtitles and
voice playback themselves are unchanged.
