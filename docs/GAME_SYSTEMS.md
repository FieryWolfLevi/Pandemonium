<p align="center"><img src="../brand/wordmark-api.svg" alt="Pandemonium API" width="360"></p>

# PUKEY GODDESS SHOT TRICK: game systems reference

Engine: UE 5.8.4, Steam appid 4150720, run under Proton. Gameplay is Blueprint plus a C++ module `Bacchus`
(classes `UBCS_*`, hook paths `/Script/Bacchus.BCS_<Class>:<Function>`). Found by listing IoStore containers with `retoc`
and probing the live game. Status marks: **tested** = observed working in the game, **read only** = read in the game but
never changed, **not tested** = inferred from asset and function names only.

## 0. Rules for touching the game from Lua
* Everything is a standalone **DataAsset** (not DataTable rows; the only DataTable is `DT_PlayerLevelStatus`).
* Text fields are `FText`; set with `obj.Field = FText("literal")` (tested). Localization goes through the LocalizeSystem plugin;
  literal FText bypasses it, so custom text is not translated.
* **Never read members of an object-typed property without `:IsValid()` first.** A null deref crashed the game (access
  violation) and `pcall` cannot catch it.
* Run UObject work on the game thread (`ExecuteInGameThread`). Hooks fire for Lua-invoked UFunctions too.
* Creating assets: `StaticConstructObject(cls, outer, FName(n), 3, 0, false, false, template)` clones a template, deep-copying
  instanced sub-objects (flag 3 = Public|Standalone, so it survives GC) (tested).
* `MainGameSubsystem:Start` **duplicates** `DA_MainGameRule` and the drink assets for the battle: patch originals before a
  battle and re-apply on start (the API does this).
* Custom content ids must be 1000..99999. Unlocked ids are written to the save; the loader re-registers them each launch.

## 1. Tricks / cards  (`BCS_SkillItemDataAsset`, `DA_SkillItem_NNNN`): tested (clone, edit, hand UI)
Fields: `SkillItemID`, `ItemName`(FText), `Icon`, `RandomDrawRate`, `bIsSpecial`, `bIsEnabled`, `RequiredAlcohol`,
`RankRequiredAlcohol[4]`, `SkillDataMap` (map -> skill data with `SkillName`, `RankDataMap` rank 0..3 -> `SkillDescriptionMain`,
`SkillEffects[]`). Effects are instanced `BP_SkillEffect_*` objects with numeric props `Value`, `Multiply`, `RandomPercent`,
`AlcoholMultiplier`, `Multiplier`. Progress: `PlayerProgress.SkillItemCache` (id -> asset), `UnlockedSkillItems`,
`CurrentSkillItems` (hand), `AddCurrentSkillItem(asset)`. Fam tricks: `DA_FamSkillItem_0001..0019` + `_Deck` (names read only).
Safe: change numbers/text/draw rate/required intoxication, clone. Not possible: new effect behaviour or art (needs new Blueprint).

## 2. Drinks  (`BCS_DrinkDataAsset`, under `/Gameplay/MainGame/Drink/`): tested (clone, unlock, shows in deck)
Fields: `DrinkID`, `DrinkName`, `Description`, `Alcohol`, `DefaultAlcohol`, `TP`, `Icon`, `bIsSpecial`, `bIsEnabled`,
`bDrawOnlyByTransform`, `bAlcoholFollowsBartender`, `bIgnorePerGlassAlcoholEffects`. New drink: clone -> set fields ->
`PlayerProgress.DrinkCache:Add(id,obj)` -> `PlayerProgress:UnlockDrink(obj)`. Icons via
`KismetRenderingLibrary:ImportFileAsTexture2D` (tested). Base ids: 10 weak template, 20 strong template.

## 3. Rules / difficulty  (`BCS_MainGameRuleDataAsset`, `DA_MainGameRule`): values tested, gameplay effect of each rule not tested
Initial coins, alcohol max, trick count, special-drink rates, rabbit/trip chances, overkill coins, plus `HardModifiers`
struct (hard-mode multipliers). Live multipliers on `BCS_MainGameSubsystem`: `CoinGainedMultiplier`, `CoinUsedMultiplier`,
`FamCoinGainedMultiplier`. Full name list: `Mod.game.rules.names()`.

## 4. Progress  (`BCS_PlayerProgressSubsystem`)
Functions used: `GetCoin/SetCoin/AddCoin`, `GetCurrentGameLevel`, `GetCurrentRoundIndex/SetCurrentRoundIndex`, `GetLP/DecreaseLP`,
`GetAlcoholMax`, `GetHandLimit`, `GetPlayerLevel`, `GetDifficulty`, `IsInChallengeMode`. Save: `GameData.sav`; the game autosaves,
so back it up before experiments.

## 5. Battle  (`BCS_MainGameSubsystem`)
`Start(bool)` begins a battle (tested as the way to start one from Lua; `ForceEndSearch` blacks the screen),
`SetupDrinkDeck` (each turn), `RelayDialogueRequestChanged` (dialogue), `NotifyTrickUsed`. Drinkers: `BCS_Drinker_Player`,
`BCS_Drinker_Bartender` (the Fam), each with `DrinkerStatus` (`AlcoholCurrent`, `AlcoholMax`).

**Hooking drinks (tested).** `BCS_DrinkerStatusComponent:Drink` is called natively by the game and a hook on it
never fires. Hook `BCS_MainGameSubsystem:OnPlayerDrinkedForAchievement(LastDrink: TArray<DrinkData>)` /
`OnBartenderDrinkedForAchievement(LastDrink)` instead (`Mod.game.on("drink")` does). The bar's reroll button is the Blueprint
function `/Game/Bacchus/Gameplay/MainGame/State/GA_MainGameState_PlayDrinkToBoard.GA_MainGameState_PlayDrinkToBoard_C:Reroll`
(`Mod.game.on("reroll")`); its class loads with the run, so hook it with retries. The game duplicates drink assets for the bottles
on the bar (`MakeDuplicatedDrinkDataAsset`): write a changed ABV to every `BCS_DrinkDataAsset` with the drink id, not only the cache
entry. A cloned drink needs its template's `AdditionalSkills` card pool (3 entries, copied with `:Add`); an empty pool gives a blank
card when drunk. Whole-array writes (`obj.Array = other`) are not supported; add element by element. Object-array `FindAllOf` /
`FindFirstOf` match the exact class first and fall back to subclasses (the live player is `BP_Drinker_Player_C`).

## 6. Other systems (asset inventory only, not tested)
Coins/coin flip and hand/status check live inside the battle blueprints. Souls: `DA_Soul_*` (Unique_*/Common_*/Special_*).
Fam skills: `GA_FamSkillEffect_*` (Astakila, BrainFog, DevilEdict, HellSpiritus, TrickTax, Restriction, Armageddon, InfernoSeven,
Chaser, Hangover, SuddenDeath). Challenge "99 Showdowns in Hell" is a progress-state flag (`IsInChallengeMode`) with its own initial coins rule.
Characters, audio and media are Blueprint/Wwise-driven; no safe data hook found.

## 7. Impossible or not worked out
* Changing the request struct inside the `RelayDialogueRequestChanged` hook has no visible effect. Replace dialogue through
  the `dialogue` event's return value or `Mod.dialogue.replace` instead (see below).
* New effect logic/animations/audio: require cooked Blueprint paks, out of scope for pure-Lua mods.

## 8. Tested in the game
| Part | What was observed |
|---|---|
| `drinks.add` / `addFromFile` (clone, cache, unlock, PNG icon) | custom drinks appear in the drink deck with their name and bottle art |
| Drink extras | `onConsumed`, dynamic alcohol re-rolled at turn start and on reroll, and the `reroll` event (NewDrinks) |
| `tricks.add` / `addFromFile` / `modify` / `give` | new cards in the hand with custom text and required intoxication |
| `rules.set` | values read back on both rule assets and the live multipliers; the gameplay effect of each rule is not checked |
| Events `gameStart`, `turnStart`, `coinsChanged`, `roundChange`, `dialogue` | fire inside the game's own battle and dialogue flow |
| Events `trickUsed`, `lifeLost`, `levelChange` | the hooks fire; object parameters are only readable in a pre hook |
| Event `drink` | fires for the Fam, then the player. Never call `Drink` from Lua (crash) |
| `Mod.game.state()` | battle fields (turn, alcohol) |
| Dialogue replacement | a `dialogue` handler's return value is shown in the live dialogue widget (`WB_MainGame_DialogueText_C`, the instance whose `TextBlock_1Line` is bound; `FindFirstOf` returns an unbound template instance) |
| `Mod.ui.toast` | on-screen box at the top right during battle |
| Coins and `Mod.ui.confirmSpend` | Confirm deducts exactly, Cancel does not |
| Loose assets | a drink icon swapped and restored, a WAV imported, a voice muted and restored, a video path redirected and restored. Audible and visible playback is not checked |
| Saves | a save with unlocked custom ids loads normally with the mods disabled |
| Several mods together | all load without warnings; custom drinks, cards and toasts work side by side |

## 9. Driving the game from Lua
* Splash: `WB_Boot_C:OnLogoMovieFinished(true)` (see the SkipIntro example).
* Title Continue: `WB_Title_C:BndEvt__WB_Title_Button_Continue_K2Node_ComponentBoundEvent_6_OnPressedEvent__DelegateSignature()`.
* Battle: `BCS_MainGameSubsystem:Start(false)`.
* Glasses are only selectable (`BP_Glass_C:CanSelect()`) in a clean turn state, after the choice is confirmed
  (`WB_Choise_C` NavButtonRight); calling extra phase functions from Lua upsets the turn state.
