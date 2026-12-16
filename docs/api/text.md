# Text tables (`Mod.text`)

`Mod.text` reads the game's localized text tables. Use it for
subtitles, dialogue lines, item names and any text that should use the game's font and language
selection. For mod-local UI strings that never enter the game's text tables, `Mod.lang` is simpler.

The game has 17 text groups:

```
Battle  BarTalk  Bar_Femme  Bar_Souls  Drink  EndingCall  Event  FamRule  Help  Item
Past  SoulsSkill  System  Trick  Trophy  UI  DEMO
```

Each row has one string per game language, in this order:

```
ja  en  zh-hans  zh-hant  ko  fr  de  pl  ru  pt-br  es  es-419  it  tr  th
```

## Reading

| Call | |
|---|---|
| `Mod.text.get(key, lang?, args?)` | Text for `key` in `lang` (e.g. `"ja"`, `"uk"`, `"ar"`). Default: the current active language. Falls back to English, then `nil` when the key does not exist |
| `Mod.text.format(keyOrText, args?, lang?)` | Resolves `keyOrText` (or uses literal template) and interpolates `{0}`, `{name}`, `{{name}}` tokens |
| `Mod.text.shape(str, lang?, opts?)` | Shapes Arabic (contextual forms + RTL visual order) or normalizes Ukrainian text |
| `Mod.text.registerBundle(spec)` | Registers selectable custom languages, mod-owned `modText` (`<MODID>_...`), and vanilla `overrides` / `files`. Returns a `handle` with `:restore()` |
| `Mod.text.setLanguage(code)` | Switches the runtime active language (`nil` reverts to the game's language) |
| `Mod.text.languages()` | Lists the 15 base languages plus any registered custom languages |
| `Mod.text.onLanguageChanged(fn)` | Subscribes to runtime language switches; returns an unsubscribe function |
| `Mod.text.groups()` | Array of the 17 group names |
| `Mod.text.find(pattern)` | Case-insensitive substring search over text keys and English text. Returns `{ {group=, key=, text=}, ... }` |
| `Mod.text.entries(lang?)` | Every loaded row in `lang` (default: the current game language), with the English fallback applied. Same `{group=, key=, text=}` shape as `find` |
| `Mod.text.version()` | Monotonic counter that changes when a row is added or a text table reloads; useful for caching results of `entries`/`find` |
| `Mod.text.currentLanguage()` | Current game language as one of the 15 codes above (e.g. `"zh-hans"`), `"en"` when unknown |

```lua
local line = Mod.text.get("SYS_02BOT_10_00")        -- "Hellmouth" in English
local jp   = Mod.text.get("SYS_02BOT_10_00", "ja")  -- "ヘルモット"

for _, hit in ipairs(Mod.text.find("hellmouth")) do
    Mod.log("%s/%s = %s", hit.group, hit.key, hit.text)
end

-- a localized snapshot of the full tables (cached, refreshed when the tables change)
local rows = Mod.text.entries("ja")
Mod.log("%d rows, version %d", #rows, Mod.text.version())
```

The language argument accepts the game's culture names too (`"ja-JP"`, `"zh-Hans-CN"`,
`"pt_BR"`, `"es-419"`); it is normalised to one of the 15 table languages.

## Adding rows

> **Limitation.** The game stores rows in the `LocalizeTexts` array. The loader reads
> each row by `Key` and uses `Languages` to select the matching entry in `Texts`. Array-backed
> tables are read-only for **new** rows. Use `Mod.lang` for your own messages, or register vanilla
> `overrides` (see below) to replace existing strings in place. Successful queueing does not confirm
> that the engine accepted a row.

`Mod.text.add(group, key, texts)` queues a row for insertion or replacement. It returns `true`, or `false, err`.

- `group` is one of the names above (case-insensitive).
- `key` **must** start with your mod id in upper case followed by `_`, for example mod `MyMod` uses
  `MYMOD_...`. This keeps custom keys from clashing with the game and with other mods.
- `texts` is a table of language strings. `en` is required. Every other language you omit falls back
  to the English string, so the game's own widget always has something to show.
- The row is queued if the game has not loaded that text table yet, and re-applied when the table
  reloads.

```lua
Mod.text.add("System", "MYMOD_HELLO", {
    en = "Welcome back, barkeep.",
    ja = "おかえりなさい、バーテンダー。",
    de = "Willkommen zurück, Barkeeper.",
})

Mod.text.get("MYMOD_HELLO", "ja")  --> "おかえりなさい、バーテンダー。"
Mod.text.get("MYMOD_HELLO", "fr")  --> "Welcome back, barkeep."   (English fallback)
```

Adding a row does not create voice audio. Use `Mod.dialogue.addLine` (see [dialogue](dialogue.md)) when the
line should also play a WAV/OGG/MP3/FLAC file.

## Adding rows from a file

`Mod.text.addFromFile("lang/text.json")` reads a JSON file from your mod folder and returns the number
of rows added (or `nil, err` for an unreadable/invalid file). The recommended shape is:

```json
{
  "text": [
    {
      "group": "System",
      "key": "MYMOD_HELLO",
      "en": "Welcome back, barkeep.",
      "ja": "おかえりなさい、バーテンダー。"
    },
    {
      "group": "UI",
      "key": "MYMOD_START",
      "en": "Start"
    }
  ]
}
```

A bare array of the same objects is accepted too, as is a grouped object:

```json
{
  "System": {
    "MYMOD_HELLO": { "en": "Welcome back, barkeep." }
  }
}
```

Invalid rows are logged and skipped; the remaining rows are still queued. The key-prefix rule applies
to every row.

## Custom languages & bundles (`registerBundle`)

`Mod.text.registerBundle(spec)` registers selectable custom languages, mod-owned `modText`, and vanilla text `overrides` or `files` in one call, returning a handle with `:restore()` / `:unregister()`.

- **Startup & disable lifecycle:** `Mod.text.setLanguage(code)` sets a loader-side override that takes precedence over the game's saved language setting, so startup does not overwrite it back to `"en"`. When a mod is disabled or its bundle is unregistered (and no other mod owns that language), the loader automatically clears the active override back to the base language and notifies `onLanguageChanged` listeners.
- **Live overrides:** an override for a language the shipped `LocalizeTextData` asset already carries (any of the 15 base languages) is written into the live row's `Texts` array as soon as the bundle is registered and the language becomes active (also when the asset is loaded lazily later). `BCS_LocalizedTextSubsystem:GetLocalizedText` is post-hooked, so lookups made after the switch return the override even before a widget or DataAsset is rebuilt. `bundle:restore()`, `bundle:unregister()`, `Mod.text.setLanguage(nil)` and mod disable write the original strings back.
- **Custom-language scope:** the shipped assets have a fixed 15-entry `Languages` array. A registered custom language (for example `"pirate"`) is served by `Mod.text.get` / `Mod.text.format` and by the `GetLocalizedText` post-hook; it is **not** appended as a 16th asset column, and the game's own Language Settings picker is not extended. Widgets or DataAssets that already cached an `FText` before the switch update when rebuilt (changing screens, starting a battle, or restarting).
- **JSON format for `files` vs `overrides`:**
  - `files = { pirate = "translations/pirate.json" }` expects the **group-nested** JSON shape matching exported `en.json` (`{ "UI": { "UI_START": "..." }, "Battle": { ... } }`). Top-level keys that are not one of the 17 group names are skipped.
  - `overrides` accepts **both** flat (`{ pirate = { KEY = "..." } }` or `{ KEY = { pirate = "..." } }`) and group-nested (`{ pirate = { UI = { KEY = "..." } } }`) Lua tables.

```lua
local bundle = Mod.text.registerBundle({
    language = { code = "pirate", name = "Pirate", fallback = "en" },
    files = { pirate = "translations/pirate.json" },
})
Mod.text.setLanguage("pirate")
```

## Notes

- Text tables are loaded on first use; `Mod.text.groups()` does not touch the game.
- Calls are fail-soft: a missing table yields `nil` from `get`, an empty list from `find`,
  and queued writes may stay unapplied. Invalid input to `add` returns `false, err`.
- Only add rows to a table that the game actually reads for the feature you are using. For example,
  use `System` for generic messages and `UI` for menu text.
