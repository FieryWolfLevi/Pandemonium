#!/usr/bin/env python3
"""Interactive `create-mod` workflow for PandemoniumLoader.

Generates a complete mod folder with a schema-valid `mod.json`, a working
`main.lua`, and (for the language template) a small `lang/en.json`. The same
code backs the interactive prompts and the non-interactive flags used by the
workspace tests.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
MOD_ID_RE = re.compile(r"^[A-Za-z0-9_]+$")
DEFAULT_GAME_VERSION = ""  # Only declare a game build the author actually tested.
TEMPLATES = ("basic", "language")
TEMPLATE_ALIASES = {
    "basic": "basic",
    "lua": "basic",
    "script": "basic",
    "language": "language",
    "lang": "language",
    "translation": "language",
}


def api_range(repo_root: Path = REPO_ROOT) -> str:
    """Return a semver range matching the loader's current API version."""
    version_file = repo_root / "loader" / "PandemoniumLoader" / "Scripts" / "core" / "version.lua"
    try:
        text = version_file.read_text(encoding="utf-8")
        match = re.search(r'return\s+"(\d+)\.(\d+)', text)
        if match:
            return f"^{match.group(1)}.{match.group(2)}"
    except OSError:
        pass
    # The standalone tools ZIP and generated workspaces have no loader source.
    return "^1.4"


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
        raise ValueError(f"unknown template {value!r}; choose basic or language")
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
        "api": api_range(),
        "author": author,
        "description": description,
        "lua": "main.lua",
        "settings": [
            {
                "key": "hotkey",
                "label": "Greeting hotkey",
                "type": "key",
                "default": "F6",
                "description": "Shows the greeting.",
            }
        ],
    }
    if game_version:
        data["game"] = game_version
    if template == "language":
        data["license"] = "MIT"
    return data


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
) -> Path:
    """Create ``root/mods/<mod_id>`` and return its path."""
    root = Path(root).expanduser().resolve()
    if not MOD_ID_RE.fullmatch(mod_id):
        raise ValueError("mod id must contain only letters, digits and underscores")
    template = normalize_template(template)
    name = name.strip() or "My Mod"
    author = author.strip() or "Anonymous"
    game_version = game_version.strip() or DEFAULT_GAME_VERSION
    description = description.strip() or "A new mod for Pandemonium."

    mod_dir = root / "mods" / mod_id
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


def _ask(prompt: str, default: str) -> str:
    try:
        answer = input(f"{prompt} [{default}]: ").strip()
    except EOFError:
        answer = ""
    return answer or default


def _default_author() -> str:
    return os.environ.get("USERNAME") or os.environ.get("USER") or "Your Name"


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
        answer = _ask("Starter template (basic or language)", "basic")
        try:
            template = normalize_template(answer)
            break
        except ValueError as exc:
            print(f"  {exc}")
    mod_dir = create_mod(
        root,
        name=name,
        mod_id=mod_id,
        author=author,
        game_version=game_version,
        description=description,
        template=template,
        force=force,
    )
    print(f"\nCreated {mod_dir}")
    print(f"  {mod_dir / 'mod.json'}")
    print(f"  {mod_dir / 'main.lua'}")
    print(f"Copy {mod_dir.name} into <game>/Mods/. Restart, enable {name} in Mods, and press F6.")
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
    parser.add_argument("--template", default="basic", help="starter template: basic or language")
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
            )
            print(f"Created {mod_dir}")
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
            )
            print(f"Created {mod_dir}")
            return 0
        run_interactive(root, force=args.force)
        return 0
    except (OSError, ValueError) as exc:
        print(f"create-mod failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
