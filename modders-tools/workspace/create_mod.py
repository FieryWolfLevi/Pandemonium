#!/usr/bin/env python3
"""Interactive `create-mod` workflow for PandemoniumLoader.

Generates a complete mod folder with a schema-valid `mod.json`, a working
`main.lua`, and for the language template a small `lang/en.json`. The drink
template also generates `drinks.json` (plus `art/` when you supply original
artwork) and hides loader template IDs from the generated files. The same code
backs the interactive prompts and the non-interactive flags used by the
workspace tests.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

STARTER_API = "1.x"  # Template compatibility, independent of the development build.
DRINK_API = "^1.4"  # Mod.addDrink and drink consume events require mod API 1.4.0+.
STARTER_MIN_LOADER = "1.1.0"
DRINK_MIN_LOADER = "1.3.0"
UPGRADE_URL = "https://github.com/FieryWolfLevi/Pandemonium/releases"
COMPAT_HEADER = """-- Compatibility: needs PandemoniumLoader {minimum} or newer (Mod API {api}; API {api_floor}+).
-- Older 1.4.0 loaders may lack these features; the check logs how to update instead of failing.
local function requireFeature(id, minimum, available)
    if type(Mod.requireFeature) == "function" then
        local ok, message = Mod.requireFeature(id)
        if ok then return true end
        if type(Mod.log) == "table" and type(Mod.log.error) == "function" then
            Mod.log.error("%s", tostring(message))
        elseif type(Mod.log) == "function" then
            Mod.log("%s", tostring(message))
        end
        return false
    end
    if available() then return true end
    local loader = type(PNDM) == "table" and PNDM.version or "older than " .. minimum
    local message = string.format(
        "%s needs PandemoniumLoader %s or newer (Mod API {api}); this loader is %s. Update PandemoniumLoader: {url}",
        id, minimum, tostring(loader))
    if type(Mod.log) == "table" and type(Mod.log.error) == "function" then
        Mod.log.error("%s", message)
    elseif type(Mod.log) == "function" then
        Mod.log("%s", message)
    end
    return false
end"""


def compat_guard(features: list[tuple[str, str, str]], *, minimum: str, api: str = "^1.4",
                 api_floor: str = "1.4.0") -> str:
    """Return a Lua feature guard for generated starters that need APIs added after 1.1.0."""
    text = COMPAT_HEADER.format(minimum=minimum, api=api, api_floor=api_floor, url=UPGRADE_URL)
    for feature, feature_minimum, expression in features:
        text += (
            f'\nif not requireFeature("{feature}", "{feature_minimum}", '
            f"function() return {expression} end) then return end"
        )
    return text
MOD_ID_RE = re.compile(r"^[A-Za-z0-9_]+$")
DEFAULT_GAME_VERSION = ""  # Only declare a game build the author actually tested.
DEFAULT_DRINK_ALCOHOL = 5
DEFAULT_DRINK_ID = 2001
MIN_DRINK_ID = 1000
MAX_DRINK_ID = 99999
DRINK_LESSON_URL = "https://fierywolflevi.github.io/Pandemonium/modding.html#drink-consume-lesson"
TEMPLATES = ("basic", "language", "drink")
TEMPLATE_ALIASES = {
    "basic": "basic",
    "lua": "basic",
    "script": "basic",
    "language": "language",
    "lang": "language",
    "translation": "language",
    "drink": "drink",
    "drinks": "drink",
    "custom-drink": "drink",
    "custom_drink": "drink",
}
CONSUME_HANDLER = """Mod.game.on("drink", function(event)
    if event.who ~= "player" then return end
    for _, drink in ipairs(event.drinks or {}) do
        if drink.id == DRINK_ID then
            Mod.ui.toast(("You drank %s!"):format(tostring(drink.name)), 3)
        end
    end
end)"""
CONSUME_RECIPE = "local DRINK_ID = {drink_id}\n" + CONSUME_HANDLER


def consume_recipe(drink_id: int) -> str:
    return CONSUME_RECIPE.replace("{drink_id}", str(drink_id))


def slugify(value: str, fallback: str = "MyMod") -> str:
    """Turn a display name into a manifest/folder id accepted by mod.schema.json."""
    slug = re.sub(r"[^A-Za-z0-9]+", "_", value.strip()).strip("_")
    if not slug:
        slug = fallback
    if slug[0].isdigit():
        slug = "mod_" + slug
    return slug


def normalize_template(value: str) -> str:
    key = value.strip().casefold()
    if key not in TEMPLATE_ALIASES:
        raise ValueError(f"unknown template {value!r}; choose basic, language or drink")
    return TEMPLATE_ALIASES[key]


def basic_main(name: str) -> str:
    return f"""-- {name} for PandemoniumLoader.
-- Guide: https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md
-- Keep this file small until one visible effect works, then grow it.

local function greet()
    local state = Mod.game.state()
    local coins = state and state.coins or 0
    Mod.ui.toast(("%s says hello! You have %s coins."):format(Mod.name, tostring(coins)))
end

-- The key name comes from the `settings` entry in mod.json, so players can rebind it.
Mod.keys.bind("hotkey", greet)

Mod.log("%s loaded (API %s)", Mod.name, tostring(Mod.apiVersion))
"""


def language_main(name: str) -> str:
    return f"""-- {name} for PandemoniumLoader.
-- The strings live in lang/en.json. Add lang/<code>.json for more languages.
-- Guide: https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md#modlang

local function greet()
    Mod.ui.toast(Mod.lang.t("greeting", {{ name = "Riley" }}))
end

Mod.keys.bind("hotkey", greet)
Mod.log("%s loaded (API %s)", Mod.name, tostring(Mod.apiVersion))
"""


def drink_main(name: str, *, drink_id: int, effect: bool) -> str:
    guard = compat_guard([
        ("Mod.addDrink", DRINK_MIN_LOADER, 'type(Mod.addDrink) == "function"'),
        ("Mod.battle.modifyGlass", DRINK_MIN_LOADER,
         'type(Mod.battle) == "table" and type(Mod.battle.modifyGlass) == "function"'),
    ], minimum=DRINK_MIN_LOADER)
    lines = [
        f"-- {name} for PandemoniumLoader.",
        "-- Drinks live in drinks.json; edit the alcohol value there.",
        "-- Guide: https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/game_drinks_ext.md",
        *guard.split("\n"),
        f"local DRINK_ID = {drink_id}",
        "local targetRegistered = false",
        "local targetSeen = false",
        "local targetError = nil",
        "",
        'local definitions, err = Mod.game.loadData("drinks.json")',
        'if type(definitions) ~= "table" or type(definitions.drinks) ~= "table" then',
        '    Mod.log("could not read drinks.json: %s", tostring(err or "no drinks list"))',
        "    return",
        "end",
        "for index, drink in ipairs(definitions.drinks) do",
        "    local ok, addErr = Mod.addDrink(drink)",
        "    local drinkId = nil",
        "    if type(drink) == \"table\" then drinkId = drink.id end",
        "    if drinkId == DRINK_ID then targetSeen = true end",
        "    if ok then",
        "        if drinkId == DRINK_ID then targetRegistered = true; targetError = nil end",
        "    else",
        "        local drinkName = \"entry #\" .. tostring(index)",
        "        if type(drink) == \"table\" then",
        "            if type(drink.name) == \"string\" then drinkName = drink.name",
        "            elseif type(drink.name) == \"table\" then",
        "                drinkName = tostring(drink.name.en or drink.name[1] or drinkName)",
        "            end",
        "        end",
        '        Mod.log("could not add %s: %s", tostring(drinkName), tostring(addErr))',
        "        if drinkId == DRINK_ID then targetError = addErr end",
        "    end",
        "end",
        "if not targetRegistered then",
        '    local reason = " because drinks.json has no matching entry"',
        "    if targetError ~= nil then",
        '        reason = ": " .. tostring(targetError)',
        "    elseif targetSeen then",
        '        reason = " because Mod.addDrink rejected it"',
        "    end",
        '    Mod.log("drink id %s was not registered by this mod%s; board placement, delayed retries and the consume effect are skipped. Change DRINK_ID in main.lua and the matching id in drinks.json (or create a new mod with another --drink-id).", tostring(DRINK_ID), reason)',
        "end",
        "",
        "-- Put this drink on all three glasses of each board so it is easy to find.",
        "-- Remove this handler to let the game pick the board drinks normally.",
        "local placeToken = 0",
        "local function placeDrink(attempt)",
        "    if not targetRegistered then return end",
        "    if attempt > 20 then",
        '        Mod.log("could not place drink %s on the board", tostring(DRINK_ID))',
        "        return",
        "    end",
        "    local token = placeToken",
        "    local placed = 0",
        "    for index = 1, 3 do",
        '        if Mod.battle.modifyGlass(index, { drinkId = DRINK_ID }) then placed = placed + 1 end',
        "    end",
        "    if placed == 3 then return end",
        "    if token ~= placeToken then return end",
        "    Mod.delay(0.15, function()",
        "        if targetRegistered and token == placeToken then placeDrink(attempt + 1) end",
        '    end, { scope = "mod" })',
        "end",
        'Mod.game.on("phase", function(name)',
        "    if not targetRegistered then return end",
        '    if name ~= "PlayDrinkToBoard" and name ~= "SelectGlassPlayer" and name ~= "ShuffleDrinksOnBoard" then return end',
        "    placeToken = placeToken + 1",
        "    placeDrink(0)",
        "end)",
    ]
    if effect:
        lines += [
            "",
            "-- Optional next lesson: show a toast when the player drinks this drink.",
            "-- PandemoniumLoader removes this handler automatically when the mod is disabled.",
            "-- It is only enabled when this mod registered DRINK_ID from drinks.json.",
            "if targetRegistered then",
            CONSUME_HANDLER,
            "end",
        ]
    lines.append("")
    return "\n".join(lines)


def manifest(
    *,
    mod_id: str,
    name: str,
    author: str,
    game_version: str,
    description: str,
    template: str,
) -> dict:
    data: dict = {
        "$schema": "../../api/mod.schema.json",
        "format": 1,
        "id": mod_id,
        "name": name,
        "version": "1.0.0",
        "api": DRINK_API if template == "drink" else STARTER_API,
        "author": author,
        "description": description,
        "lua": "main.lua",
    }
    if template != "drink":
        data["settings"] = [
            {
                "key": "hotkey",
                "label": "Greeting hotkey",
                "type": "key",
                "default": "F6",
                "description": "Shows the greeting.",
            }
        ]
    if game_version:
        data["game"] = game_version
    if template == "language":
        data["license"] = "MIT"
    return data


def parse_drink_alcohol(value: object) -> int:
    if value is None:
        return DEFAULT_DRINK_ALCOHOL
    if isinstance(value, bool):
        raise ValueError("drink alcohol must be an integer from -99 to 99")
    if isinstance(value, int):
        number = value
    elif isinstance(value, str):
        text = value.strip()
        if not re.fullmatch(r"[+-]?\d+", text):
            raise ValueError("drink alcohol must be an integer from -99 to 99")
        number = int(text)
    else:
        raise ValueError("drink alcohol must be an integer from -99 to 99")
    if not -99 <= number <= 99:
        raise ValueError("drink alcohol must be an integer from -99 to 99")
    return number


def parse_drink_id(value: object) -> int:
    if isinstance(value, bool):
        raise ValueError("drink id must be an integer from 1000 to 99999")
    if isinstance(value, int):
        number = value
    elif isinstance(value, str):
        text = value.strip()
        if not re.fullmatch(r"\d+", text):
            raise ValueError("drink id must be an integer from 1000 to 99999")
        number = int(text)
    else:
        raise ValueError("drink id must be an integer from 1000 to 99999")
    if not MIN_DRINK_ID <= number <= MAX_DRINK_ID:
        raise ValueError("drink id must be an integer from 1000 to 99999")
    return number


def _drink_ids_in_file(path: Path) -> list[int]:
    data = json.loads(path.read_text(encoding="utf-8"))
    if isinstance(data, dict):
        data = data.get("drinks")
    if not isinstance(data, list):
        return []
    found: list[int] = []
    for item in data:
        if not isinstance(item, dict):
            continue
        value = item.get("id")
        if isinstance(value, int) and not isinstance(value, bool):
            found.append(value)
    return found


def discover_drink_owners(root: Path, *, exclude: Path | None = None) -> dict[int, list[str]]:
    """Map custom drink ids to the local definitions that already use them.

    Looks at ``<workspace>/mods/*/drinks.json`` and ``<workspace>/examples/*/drinks.json``.
    Malformed or unreadable files are skipped; ids are local hints, never global claims.
    """
    root = Path(root).expanduser()
    candidates: list[Path] = []
    for base in (root / "mods", root / "examples"):
        if base.is_dir():
            candidates.extend(sorted(base.glob("*/drinks.json")))
    excluded = None
    if exclude is not None:
        try:
            excluded = Path(exclude).expanduser().resolve()
        except OSError:
            excluded = None
    owners: dict[int, list[str]] = {}
    for path in candidates:
        try:
            if excluded is not None and path.parent.resolve() == excluded:
                continue
            ids = _drink_ids_in_file(path)
        except (OSError, UnicodeError, ValueError, json.JSONDecodeError):
            continue
        try:
            label = path.relative_to(root).as_posix()
        except ValueError:
            label = str(path)
        for drink_id in ids:
            entries = owners.setdefault(drink_id, [])
            if label not in entries:
                entries.append(label)
    return owners


def unused_drink_id(owners: dict[int, list[str]], *, start: int = DEFAULT_DRINK_ID) -> int:
    for drink_id in range(start, MAX_DRINK_ID + 1):
        if drink_id not in owners:
            return drink_id
    for drink_id in range(MIN_DRINK_ID, start):
        if drink_id not in owners:
            return drink_id
    raise ValueError("no free custom drink id remains in 1000..99999")


def _prepare_drink_art(value: object) -> tuple[bytes, str] | None:
    if value is None:
        return None
    if isinstance(value, str) and not value.strip():
        return None
    source = Path(str(value)).expanduser()
    if not source.exists():
        raise ValueError(f"drink artwork not found: {source}")
    if not source.is_file():
        raise ValueError(f"drink artwork is not a file: {source}")
    if source.suffix.lower() != ".png":
        raise ValueError("drink artwork must be an original PNG file (.png)")
    data = source.read_bytes()
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError(f"drink artwork is not a valid PNG file: {source}")
    safe = re.sub(r"[^A-Za-z0-9_.-]+", "_", source.name).strip("._")
    if not safe or safe.casefold() == ".png":
        safe = "drink.png"
    elif not safe.lower().endswith(".png"):
        safe += ".png"
    if len(safe) > 80:
        safe = safe[-80:].lstrip("._")
        if not safe or safe.casefold() == ".png":
            safe = "drink.png"
    return data, f"art/{safe}"


def _drink_guide(
    *,
    mod_id: str,
    name: str,
    drink_name: str,
    alcohol: int,
    drink_id: int,
    icon_rel: str | None,
    effect: bool,
    game_version: str,
    collision_owners: list[str],
) -> str:
    art_text = icon_rel or "none (uses the game's default bottle icon)"
    game_text = f" Tested game version: {game_version}." if game_version else ""
    recipe = consume_recipe(drink_id)
    lesson_status = (
        "The toast handler is already in `main.lua`; the recipe below is the same code."
        if effect
        else "Add this handler to `main.lua` as your next optional lesson."
    )
    lines = [
        f"# {drink_name}",
        "",
        f"`{name}` adds one custom drink for PandemoniumLoader: **{drink_name}** "
        f"(drink id {drink_id}, alcohol {alcohol}).",
        "",
        "## What you chose",
        "",
        f"- **Drink name:** `{drink_name}` - shown in the bar and on the bottle (1 to 64 characters).",
        f"- **Alcohol value:** `{alcohol}` - how much one glass raises intoxication. Range -99 to 99; "
        "0 is non-alcoholic and negative values lower intoxication. The default is 5.",
        f"- **Optional original artwork:** {art_text}. A square PNG (128x128 works well) is copied "
        "into `art/` and used as the bottle icon. Leave it out to keep the default icon; do not ship "
        "game art.",
        "- **Optional consume effect:** "
        + ("included - a toast appears when the player drinks the glass." if effect else "not included - a toast appears when the player drinks the glass. Add the optional lesson below.")
        ,
        "",
        "## See it in the game",
        "",
        f"- **Minimum compatible version:** PandemoniumLoader 1.3.0 or newer (Mod API `^1.4`; "
        f"API 1.4.0+). `mod.json` declares `\"api\": \"^1.4\"`. Older 1.4.0 loaders (1.1.0-1.2.x) "
        f"lack `Mod.addDrink`/`Mod.battle.modifyGlass`; `main.lua` checks them first and logs an "
        f"actionable upgrade message with the update link instead of failing.{game_text}",
        f"- **Exact destination:** copy the whole folder `mods/{mod_id}/` to "
        f"`<game>/Mods/{mod_id}/`. The loader must find `<game>/Mods/{mod_id}/mod.json` "
        "(not `<game>/Mods/{mod_id}/{mod_id}/mod.json`).",
        f"- **Enable steps:** copy the folder, then start or restart the game. Open **Mods** on the "
        f"title screen, tick **{name}** if it is off, and close the menu. New mods start enabled; "
        "enabling a Lua mod runs it immediately.",
        f"- **Shortest route to see the drink:** start a game and a battle. `main.lua` listens for "
        f"the battle phase and puts `{drink_name}` (id {drink_id}, alcohol {alcohol}) on all three "
        "glasses of each board, so it is the first glass you pick; this does not rely on a lucky random draw. "
        "Remove the `phase` handler in `main.lua` to let the game pick the board drinks normally.",
        "",
        "## Edit it",
        "",
        "| Edit | What the game needs |",
        "|---|---|",
        f"| Change `alcohol` or `name` in `drinks.json`, or the toast in `main.lua` | Copy the changed file to `<game>/Mods/{mod_id}/`. Press **Ctrl+R** when loader hot reload is enabled (`\"debug\": true` in `PandemoniumLoader/config/state.json`); otherwise restart the game. Start a new battle to pick up the new board and value. |",
        f"| Change `mod.json`, add or remove the mod folder, or change `art/` | Restart the game; the loader reads `mod.json`, scans folders and imports artwork when it loads the mod. Then start a new battle. |",
        f"| Add the mod ID to another mod, or another mod uses id {drink_id} | Only one enabled mod can register a custom drink ID at a time; the first loaded wins. Change `id` in `drinks.json` and `DRINK_ID` in `main.lua`, or create a new mod with another `--drink-id`. |",
        "",
        "## Drink ID and collisions",
        "",
        f"This project uses drink id `{drink_id}`. Custom drink IDs must be in 1000 to 99999. "
        "The generator offered an unused ID by scanning discoverable local definitions in "
        "`mods/*/drinks.json` and `examples/*/drinks.json`.",
        "IDs are **not globally unique**: another player may also install a mod that uses the same "
        "number. If two enabled mods register the same ID, the loader's data-conflict report shows a "
        "warning on both and the first registration wins.",
        "",
        "If another enabled mod already registered this ID, or `drinks.json` has no matching entry, "
        "`main.lua` logs the reason and skips board placement, delayed retries and the consume effect "
        "so the other owner and the board stay untouched. Change `DRINK_ID` in `main.lua` and `id` in "
        "`drinks.json` together (or create another mod with a free `--drink-id`) to make it active.",
    ]
    if collision_owners:
        joined = ", ".join(f"`{owner}`" for owner in collision_owners)
        lines += [
            "",
            f"**Collision override:** ID `{drink_id}` is already used locally by {joined}. This "
            "project keeps your requested ID as an override. If both mods are enabled together, only "
            "one drink with that ID can register; choose another `--drink-id` (or edit both files) "
            "to avoid the collision.",
        ]
    lines += [
        "",
        "## Optional next lesson: a visible effect when you drink it",
        "",
        f"Recipe on the website: [{DRINK_LESSON_URL}]({DRINK_LESSON_URL})",
        "",
        lesson_status,
        "",
        "`Mod.game.on(\"drink\", ...)` uses the supported `drink` game event, and "
        "PandemoniumLoader removes the subscription automatically when the mod is disabled or "
        "reloaded.",
        "",
        "```lua",
        recipe,
        "```",
        "",
        "## Check and share",
        "",
        f"From the workspace run `./check-mod.sh mods/{mod_id}` to check this folder without launching the game "
        "(static checks cannot prove in-game behaviour). Then run `./build-zip.sh mods/{mod_id}` to preview the archive "
        "and build `<id>-<version>.zip` plus `SHA256SUMS`; packaging is blocked while errors remain.",
        "",
        f"The ZIP has one `{mod_id}/` root: extract it directly into `<game>/Mods/` (do not create a "
        f"`{mod_id}` subfolder first) so `<game>/Mods/{mod_id}/mod.json` exists. Both installer `pndm pack` "
        "and the bundled packer produce flat entries that Build ZIP adapts to this root and recomputes "
        "`SHA256SUMS`; actual member bytes are verified against the staged preview and prior good outputs "
        "are kept on failure. Local state (`config.json`, `data.json`), saves, logs, workspace references, "
        "SDK/reference exports and links outside the mod folder are excluded, and author defaults in "
        "`mod.json` are kept. Project/workspace/current-folder installer binaries are never run automatically; "
        "put a trusted PandemoniumInstaller on `PATH`, set `PANDEMONIUM_PNDM`/`PNDM_BIN`, or pass "
        "`--pndm /path/to/PandemoniumInstaller`.",
        "",
    ]
    return "\n".join(lines)


def drink_definition(
    *,
    drink_name: str,
    alcohol: int,
    drink_id: int,
    icon_rel: str | None,
) -> dict:
    drink: dict = {
        "id": drink_id,
        "name": drink_name,
        "alcohol": alcohol,
    }
    if icon_rel:
        drink["icon"] = icon_rel
    return {"drinks": [drink]}


def create_mod(
    root: Path,
    *,
    name: str,
    mod_id: str,
    author: str,
    game_version: str = DEFAULT_GAME_VERSION,
    description: str = "",
    template: str = "basic",
    force: bool = False,
    drink_name: str | None = None,
    drink_alcohol: object = None,
    drink_id: object = None,
    drink_art: object = None,
    drink_effect: bool = False,
) -> Path:
    """Create ``root/mods/<mod_id>`` and return its path."""
    root = Path(root).expanduser().resolve()
    if not MOD_ID_RE.fullmatch(mod_id):
        raise ValueError("mod id must contain only letters, digits and underscores")
    template = normalize_template(template)
    name = name.strip() or "My Mod"
    author = author.strip() or "Anonymous"
    game_version = game_version.strip() or DEFAULT_GAME_VERSION
    description = description.strip()

    resolved_drink_name = ""
    alcohol = DEFAULT_DRINK_ALCOHOL
    resolved_drink_id = DEFAULT_DRINK_ID
    art = None
    collisions: list[str] = []
    if template == "drink":
        resolved_drink_name = name if drink_name is None else str(drink_name).strip()
        if not resolved_drink_name:
            raise ValueError("drink name must not be empty")
        if len(resolved_drink_name) > 64:
            raise ValueError("drink name must be 64 characters or fewer")
        name = name.strip() or "My Mod"
        alcohol = parse_drink_alcohol(drink_alcohol)
        mod_dir = root / "mods" / mod_id
        owners = discover_drink_owners(root, exclude=mod_dir)
        if drink_id is None:
            resolved_drink_id = unused_drink_id(owners)
        else:
            resolved_drink_id = parse_drink_id(drink_id)
        art = _prepare_drink_art(drink_art)
        if not description:
            description = f"Adds {resolved_drink_name}, a custom drink with alcohol {alcohol}."

    mod_dir = root / "mods" / mod_id
    if template == "drink":
        collisions = list(discover_drink_owners(root, exclude=mod_dir).get(resolved_drink_id, []))
    if mod_dir.exists() and any(mod_dir.iterdir()) and not force:
        raise FileExistsError(f"{mod_dir} already exists; pass --force to overwrite")

    mod_dir.mkdir(parents=True, exist_ok=True)
    (mod_dir / "mod.json").write_text(
        json.dumps(
            manifest(
                mod_id=mod_id,
                name=name,
                author=author,
                game_version=game_version,
                description=description,
                template=template,
            ),
            indent=2,
            ensure_ascii=False,
        )
        + "\n",
        encoding="utf-8",
        newline="\n",
    )
    if template == "drink":
        icon_rel = None
        if art is not None:
            art_dir = mod_dir / "art"
            art_dir.mkdir(exist_ok=True)
            art_filename = art[1].split("/", 1)[1]
            (art_dir / art_filename).write_bytes(art[0])
            icon_rel = art[1]
        (mod_dir / "drinks.json").write_text(
            json.dumps(
                drink_definition(
                    drink_name=resolved_drink_name,
                    alcohol=alcohol,
                    drink_id=resolved_drink_id,
                    icon_rel=icon_rel,
                ),
                indent=2,
                ensure_ascii=False,
            )
            + "\n",
            encoding="utf-8",
            newline="\n",
        )
        (mod_dir / "main.lua").write_text(
            drink_main(name, drink_id=resolved_drink_id, effect=drink_effect),
            encoding="utf-8",
            newline="\n",
        )
        (mod_dir / "README.md").write_text(
            _drink_guide(
                mod_id=mod_id,
                name=name,
                drink_name=resolved_drink_name,
                alcohol=alcohol,
                drink_id=resolved_drink_id,
                icon_rel=icon_rel,
                effect=drink_effect,
                game_version=game_version,
                collision_owners=collisions,
            ),
            encoding="utf-8",
            newline="\n",
        )
    else:
        (mod_dir / "main.lua").write_text(
            language_main(name) if template == "language" else basic_main(name),
            encoding="utf-8",
            newline="\n",
        )
    if template == "language":
        lang_dir = mod_dir / "lang"
        lang_dir.mkdir(exist_ok=True)
        (lang_dir / "en.json").write_text(
            json.dumps({"greeting": "Welcome, {name}!"}, indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
            newline="\n",
        )
    return mod_dir


def _read_drink_summary(mod_dir: Path) -> dict:
    manifest_data = json.loads((mod_dir / "mod.json").read_text(encoding="utf-8"))
    drinks_data = json.loads((mod_dir / "drinks.json").read_text(encoding="utf-8"))
    drink = drinks_data["drinks"][0] if isinstance(drinks_data, dict) else drinks_data[0]
    return {
        "mod_id": manifest_data["id"],
        "name": manifest_data["name"],
        "game_version": manifest_data.get("game", ""),
        "drink_name": drink["name"],
        "alcohol": drink["alcohol"],
        "drink_id": drink["id"],
        "icon": drink.get("icon"),
    }


def creation_summary(mod_dir: Path, *, template: str = "basic", effect: bool = False) -> str:
    template = normalize_template(template)
    if template != "drink":
        lines = [
            f"Created {mod_dir}",
            f"  {mod_dir / 'mod.json'}",
            f"  {mod_dir / 'main.lua'}",
        ]
        if template == "language":
            lines.append(f"  {mod_dir / 'lang' / 'en.json'}")
        lines.append(
            f"Minimum compatible version: PandemoniumLoader {STARTER_MIN_LOADER} or newer (Mod API {STARTER_API})."
        )
        lines.append(f"Copy {mod_dir.name} into <game>/Mods/. Restart, enable the mod in Mods, and press F6.")
        lines.append(f"Check it (static, no game launch): ./check-mod.sh mods/{mod_dir.name}")
        lines.append(f"Share it: ./build-zip.sh mods/{mod_dir.name} (previews the archive, then writes <id>-<version>.zip + SHA256SUMS; extract it directly into <game>/Mods/)")
        return "\n".join(lines)

    info = _read_drink_summary(mod_dir)
    root = mod_dir.parent.parent
    collisions = discover_drink_owners(root, exclude=mod_dir).get(info["drink_id"], [])
    lines = [
        f"Created {mod_dir}",
        f"  {mod_dir / 'mod.json'}",
        f"  {mod_dir / 'drinks.json'}",
        f"  {mod_dir / 'main.lua'}",
    ]
    if info["icon"]:
        lines.append(f"  {mod_dir / info['icon']}")
    lines += [
        f"  {mod_dir / 'README.md'}",
        "",
        "Minimum compatible version: PandemoniumLoader 1.3.0 or newer (Mod API ^1.4; API 1.4.0+). "
        "Older 1.4.0 hosts log an upgrade message before using Mod.addDrink/Mod.battle.modifyGlass.",
        f"Destination: copy the whole folder {mod_dir} to <game>/Mods/{info['mod_id']}/ "
        f"so <game>/Mods/{info['mod_id']}/mod.json exists.",
        f"Enable steps: start or restart the game, open Mods, tick {info['name']} if it is off, and close the menu.",
        f"Shortest route: start a battle; main.lua puts {info['drink_name']} "
        f"(id {info['drink_id']}, alcohol {info['alcohol']}) on all three glasses of each board, "
        "so it is the first glass (no lucky random draw).",
        "Edits: copy changed drinks.json/main.lua files to the game's Mods folder and press Ctrl+R "
        "only when debug hot reload is enabled (otherwise restart); start a new battle for a new "
        "board or value. mod.json or folder changes need a restart.",
        f"Optional next lesson (visible consume effect, cleaned up automatically when disabled): {DRINK_LESSON_URL}",
        f"Check it (static, no game launch): ./check-mod.sh mods/{info['mod_id']}",
        f"Share it: ./build-zip.sh mods/{info['mod_id']} (previews the archive, then writes <id>-<version>.zip + SHA256SUMS; extract it directly into <game>/Mods/)",
    ]
    if collisions:
        lines.append(
            f"Collision: drink id {info['drink_id']} is already used locally by "
            f"{', '.join(collisions)}; this override keeps your ID, and only one enabled mod can "
            "register it at runtime."
        )
    return "\n".join(lines)


def print_created(mod_dir: Path, *, template: str = "basic", effect: bool = False) -> None:
    print(creation_summary(mod_dir, template=template, effect=effect))


def _ask(prompt: str, default: str) -> str:
    try:
        answer = input(f"{prompt} [{default}]: ").strip()
    except EOFError:
        answer = ""
    return answer or default


def _confirm(prompt: str, default: bool = False) -> bool:
    marker = "Y/n" if default else "y/N"
    try:
        answer = input(f"{prompt} [{marker}]: ").strip().casefold()
    except EOFError:
        answer = ""
    if not answer:
        return default
    return answer in ("y", "yes")


def _default_author() -> str:
    return os.environ.get("USERNAME") or os.environ.get("USER") or "Your Name"


def _ask_drink_options(
    root: Path,
    *,
    name: str,
    drink_name: str | None = None,
    drink_id: object = None,
    drink_alcohol: object = None,
    drink_art: object = None,
    drink_effect: bool | None = None,
) -> dict:
    print("\nDrink settings")
    print("  Name: shown in the bar and on the bottle (1 to 64 characters).")
    default_drink_name = (
        drink_name.strip() if isinstance(drink_name, str) and drink_name.strip() else name
    ) or "My Drink"
    default_drink_name = default_drink_name[:64]
    while True:
        answer = _ask("Drink name", default_drink_name)
        if answer and len(answer) <= 64:
            chosen_name = answer
            break
        print("  Use 1 to 64 characters for the drink name.")

    owners = discover_drink_owners(root, exclude=None)
    offered_id = unused_drink_id(owners)
    if drink_id is None:
        default_id_text = str(offered_id)
        print(f"  Drink ID: custom IDs are 1000 to 99999. Offered unused local ID: {offered_id}.")
        used_here = owners.get(offered_id, [])
        if used_here:
            print(f"  Collision: {offered_id} is already used by {', '.join(used_here)}.")
        print("  IDs are not globally unique; two enabled mods with the same ID conflict (first loaded wins).")
    else:
        default_id_text = str(drink_id)
    while True:
        answer = _ask("Drink ID (allow override; Enter keeps the offered ID)", default_id_text)
        try:
            chosen_id = parse_drink_id(answer)
        except ValueError as exc:
            print(f"  {exc}")
            continue
        used_here = owners.get(chosen_id, [])
        if used_here and (drink_id is not None or chosen_id != offered_id):
            print(
                f"  Collision: {chosen_id} is already used by {', '.join(used_here)}. "
                "Overriding as requested; both enabled at once would conflict; first loaded wins."
            )
        break

    print("  Alcohol: how much one glass raises intoxication (-99 to 99).")
    print("  0 is non-alcoholic; negative values lower intoxication. Default 5.")
    try:
        default_alcohol_text = str(parse_drink_alcohol(drink_alcohol))
    except ValueError:
        default_alcohol_text = str(DEFAULT_DRINK_ALCOHOL)
    while True:
        answer = _ask("Alcohol value", default_alcohol_text)
        try:
            chosen_alcohol = parse_drink_alcohol(answer)
            break
        except ValueError as exc:
            print(f"  {exc}")

    print("  Artwork: optional original PNG for the bottle icon (square, 128x128 works well).")
    print("  Leave empty for the game's default icon. Do not use game art.")
    default_art_text = "" if drink_art is None else str(drink_art)
    if default_art_text:
        try:
            _prepare_drink_art(default_art_text)
        except ValueError:
            default_art_text = ""
    while True:
        if default_art_text:
            answer = _ask("Artwork PNG path (Enter uses the given path; type 'skip' to skip)", default_art_text)
            if answer.casefold() == "skip":
                answer = ""
        else:
            answer = _ask("Artwork PNG path (Enter to skip)", "")
        if not answer:
            chosen_art = None
            break
        try:
            _prepare_drink_art(answer)
            chosen_art = answer
            break
        except ValueError as exc:
            print(f"  {exc}")

    print("  Consume effect: optional next lesson; shows a toast when the player drinks it.")
    print("  Uses the supported drink game event; PandemoniumLoader removes it automatically when the mod is disabled.")
    if drink_effect is None:
        chosen_effect = _confirm("Add the on-consume toast effect?", False)
    else:
        chosen_effect = bool(drink_effect)
    return {
        "drink_name": chosen_name,
        "drink_id": chosen_id,
        "drink_alcohol": chosen_alcohol,
        "drink_art": chosen_art,
        "drink_effect": chosen_effect,
    }


def run_interactive(root: Path, *, force: bool = False) -> Path:
    print("\nCreate a Pandemonium mod")
    name = _ask("Mod name", "My Mod")
    default_id = slugify(name)
    while True:
        mod_id = _ask("Mod ID (also the folder name)", default_id)
        if MOD_ID_RE.fullmatch(mod_id):
            break
        print("  Use only letters, digits and underscores (the loader and schema require it).")
    author = _ask("Author name", _default_author())
    game_version = _ask("Game version tested (Enter to skip)", DEFAULT_GAME_VERSION)
    description = _ask("Description", "A new mod for Pandemonium.")
    template = "basic"
    while True:
        answer = _ask("Starter template (basic, language or drink)", "basic")
        try:
            template = normalize_template(answer)
            break
        except ValueError as exc:
            print(f"  {exc}")
    drink_options: dict = {}
    if template == "drink":
        drink_options = _ask_drink_options(root, name=name)
    mod_dir = create_mod(
        root,
        name=name,
        mod_id=mod_id,
        author=author,
        game_version=game_version,
        description=description,
        template=template,
        force=force,
        **drink_options,
    )
    print(f"\n{creation_summary(mod_dir, template=template, effect=drink_options.get('drink_effect', False))}")
    return mod_dir


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        "--output",
        "--dir",
        "-o",
        type=Path,
        default=Path.cwd(),
        help="workspace folder that contains (or will contain) mods/ (default: current directory)",
    )
    parser.add_argument("--name", help="mod display name")
    parser.add_argument("--id", dest="mod_id", help="mod id and folder name (letters, digits, underscores)")
    parser.add_argument("--author", help="author name")
    parser.add_argument("--game-version", default=None, help="game version the mod targets")
    parser.add_argument("--description", default=None, help="short mod description")
    parser.add_argument(
        "--template",
        default="basic",
        help="starter template: basic (Lua hotkey), language (lang/en.json) or drink (no Rust/Lua knowledge needed)",
    )
    parser.add_argument(
        "--drink-name",
        help="drink display name for --template drink (1-64 characters; default: --name)",
    )
    parser.add_argument(
        "--drink-alcohol",
        help="drink alcohol value for --template drink: integer -99..99, 0 non-alcoholic, negative lowers "
             "intoxication (default: 5)",
    )
    parser.add_argument(
        "--drink-id",
        help="custom drink id for --template drink: integer 1000..99999 (default: an unused id found "
             "in local mods/*/drinks.json and examples/*/drinks.json; explicit ids override collisions)",
    )
    parser.add_argument(
        "--drink-art",
        type=Path,
        help="optional original PNG artwork for the drink's bottle icon (copied into the mod's art/ folder)",
    )
    parser.add_argument(
        "--drink-effect",
        action="store_true",
        help="include the optional next lesson: a visible toast on the supported drink game event "
             "(cleaned up automatically when the mod is disabled)",
    )
    parser.add_argument(
        "--yes",
        "-y",
        "--non-interactive",
        "--no-input",
        dest="yes",
        action="store_true",
        help="accept defaults; never prompt",
    )
    parser.add_argument("--force", action="store_true", help="overwrite an existing mod folder")
    return parser


def main(argv: list[str] | None = None) -> int:
    if sys.version_info < (3, 10):
        print("Creating a mod requires Python 3.10 or newer.", file=sys.stderr)
        return 1
    args = build_parser().parse_args(argv)
    root = args.root.expanduser().resolve()
    try:
        if args.yes:
            name = args.name or "My Mod"
            mod_id = args.mod_id or slugify(name)
            mod_dir = create_mod(
                root,
                name=name,
                mod_id=mod_id,
                author=args.author or _default_author(),
                game_version=args.game_version or DEFAULT_GAME_VERSION,
                description=args.description or "",
                template=args.template,
                force=args.force,
                drink_name=args.drink_name,
                drink_alcohol=args.drink_alcohol,
                drink_id=args.drink_id,
                drink_art=args.drink_art,
                drink_effect=args.drink_effect,
            )
            print_created(
                mod_dir,
                template=normalize_template(args.template),
                effect=bool(args.drink_effect),
            )
            return 0
        if args.name and args.mod_id:
            mod_dir = create_mod(
                root,
                name=args.name,
                mod_id=args.mod_id,
                author=args.author or _default_author(),
                game_version=args.game_version or DEFAULT_GAME_VERSION,
                description=args.description or "",
                template=args.template,
                force=args.force,
                drink_name=args.drink_name,
                drink_alcohol=args.drink_alcohol,
                drink_id=args.drink_id,
                drink_art=args.drink_art,
                drink_effect=args.drink_effect,
            )
            print_created(
                mod_dir,
                template=normalize_template(args.template),
                effect=bool(args.drink_effect),
            )
            return 0
        run_interactive(root, force=args.force)
        return 0
    except (OSError, ValueError) as exc:
        print(f"create-mod failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
