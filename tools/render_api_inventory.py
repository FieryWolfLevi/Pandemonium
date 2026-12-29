#!/usr/bin/env python3
"""Render or check the API compatibility guide table and feature catalog.

Source of truth: api/inventory.json (stability, minimum versions, verified scope,
features, starters and preferred calling conventions).  Generated outputs:

* loader/PandemoniumLoader/Scripts/api/feature_catalog.lua (runtime Mod.hasFeature data)
* the tables between the markers in docs/api/compatibility.md

Usage:
    python3 tools/render_api_inventory.py --root . --write
    python3 tools/render_api_inventory.py --root . --check
    python3 tools/render_api_inventory.py --self-test
"""
from __future__ import annotations

import argparse
import json
import re
import shutil
import sys
import tempfile
from pathlib import Path

INVENTORY = Path("api/inventory.json")
CATALOG = Path("loader/PandemoniumLoader/Scripts/api/feature_catalog.lua")
GUIDE = Path("docs/api/compatibility.md")
API_START = "<!-- api-inventory:start -->"
API_END = "<!-- api-inventory:end -->"
STARTER_START = "<!-- starter-compat:start -->"
STARTER_END = "<!-- starter-compat:end -->"
VERSION = Path("loader/PandemoniumLoader/Scripts/core/version.lua")
STABILITY = {"stable", "experimental", "deprecated"}
RETIRED_STARTERS = {
    "blocks.starter", "blocks.everyTurns", "blocks.playEffect", "blocks.stopEffect",
}
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+$")


class InventoryError(ValueError):
    """The inventory or a generated file is inconsistent."""


def load_inventory(root: Path) -> dict:
    path = root / INVENTORY
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise InventoryError(f"cannot read {INVENTORY}: {exc}") from exc
    if not isinstance(data, dict) or data.get("format") != 1:
        raise InventoryError(f"{INVENTORY}: format must be 1")
    return data


def lua_string(value: str) -> str:
    out = ['"']
    for char in str(value):
        code = ord(char)
        if char == "\\":
            out.append("\\\\")
        elif char == '"':
            out.append('\\"')
        elif char == "\n":
            out.append("\\n")
        elif char == "\r":
            out.append("\\r")
        elif char == "\t":
            out.append("\\t")
        elif code < 32 or code == 127:
            out.append(f"\\{code:03d}")
        else:
            out.append(char)
    out.append('"')
    return "".join(out)


def md_cell(value: object) -> str:
    return str(value).replace("|", "\\|").replace("\n", " ")


def render_api_table(inv: dict) -> str:
    rows = [
        "| API / alias | Kind | Stability | Minimum loader | Minimum API | Verified scope |",
        "|---|---|---|---|---|---|",
    ]
    for entry in inv.get("apis", []):
        rows.append(
            "| `{api}` | runtime | {stability} | {minimumLoader} | {minimumApi} | {verifiedScope} |".format(
                api=md_cell(entry["api"]),
                stability=md_cell(entry["stability"]),
                minimumLoader=md_cell(entry["minimumLoader"]),
                minimumApi=md_cell(entry["minimumApi"]),
                verifiedScope=md_cell(entry["verifiedScope"]),
            )
        )
    for name in sorted(inv.get("aliases", {})):
        entry = inv["aliases"][name]
        rows.append(
            "| `{api}` | alias | {stability} | {minimumLoader} | {minimumApi} | {verifiedScope} |".format(
                api=md_cell(name),
                stability=md_cell(entry["stability"]),
                minimumLoader=md_cell(entry["minimumLoader"]),
                minimumApi=md_cell(entry["minimumApi"]),
                verifiedScope=md_cell(entry["verifiedScope"]),
            )
        )
    return "\n".join(rows)


def render_starter_table(inv: dict) -> str:
    rows = [
        "| Starter | Minimum loader | API range | Feature checks |",
        "|---|---|---|---|",
    ]
    for name in sorted(inv.get("starters", {})):
        entry = inv["starters"][name]
        features = ", ".join(f"`{feature}`" for feature in entry.get("features", [])) or "none"
        rows.append(
            "| {name} | {minimumLoader} | `{api}` | {features} |".format(
                name=md_cell(name),
                minimumLoader=md_cell(entry["minimumLoader"]),
                api=md_cell(entry["api"]),
                features=md_cell(features),
            )
        )
    return "\n".join(rows)


def render_catalog(inv: dict) -> str:
    lines = [
        "-- Generated from api/inventory.json by tools/render_api_inventory.py. Do not edit by hand.",
        "-- Runtime feature metadata for Mod.hasFeature / Mod.requireFeature / Mod.features.",
        "return {",
        f'  upgradeUrl = {lua_string(inv.get("upgrade", {}).get("url", ""))},',
        "  features = {",
    ]
    for feature in sorted(inv.get("features", {})):
        meta = inv["features"][feature]
        lines.append(
            "    [{name}] = {{ minimumLoader = {loader}, minimumApi = {api}, stability = {stability}, "
            "description = {description} }},".format(
                name=lua_string(feature),
                loader=lua_string(meta["minimumLoader"]),
                api=lua_string(meta["minimumApi"]),
                stability=lua_string(meta.get("stability", "stable")),
                description=lua_string(meta.get("description", "")),
            )
        )
    lines += ["  },", "}", ""]
    return "\n".join(lines)


def replace_marked(text: str, start: str, end: str, content: str, label: str) -> str:
    if text.count(start) != 1 or text.count(end) != 1:
        raise InventoryError(f"{label}: expected one {start} ... {end} marker pair")
    pattern = re.compile(re.escape(start) + r"\n?.*?" + re.escape(end), re.S)
    replacement = f"{start}\n{content.rstrip()}\n{end}"
    return pattern.sub(lambda _match: replacement, text, count=1)


def expected_files(root: Path, inv: dict) -> dict[Path, str]:
    guide_path = root / GUIDE
    try:
        guide = guide_path.read_text(encoding="utf-8")
    except OSError as exc:
        raise InventoryError(f"cannot read {GUIDE}: {exc}") from exc
    guide = replace_marked(guide, API_START, API_END, render_api_table(inv), "API table")
    guide = replace_marked(guide, STARTER_START, STARTER_END, render_starter_table(inv), "starter table")
    return {root / CATALOG: render_catalog(inv), guide_path: guide}


def validate_inventory(inv: dict, root: Path | None = None) -> list[str]:
    problems: list[str] = []
    api_version = inv.get("apiVersion")
    if not isinstance(api_version, str) or not SEMVER_RE.fullmatch(api_version):
        problems.append("apiVersion must be a semver string such as 1.5.0")
        api_version = ""
    if root is not None:
        version_path = root / VERSION
        if version_path.is_file():
            match = re.fullmatch(r'\s*return\s+"([^"]+)"\s*', version_path.read_text(encoding="utf-8"))
            if not match:
                problems.append(f"{VERSION}: invalid runtime API version file")
            elif match.group(1) != api_version:
                problems.append(
                    f"{VERSION} ({match.group(1)}) disagrees with {INVENTORY} apiVersion ({api_version})"
                )
    apis = inv.get("apis")
    if not isinstance(apis, list) or not apis:
        problems.append("apis must be a non-empty list")
        apis = []
    seen = set()
    for index, entry in enumerate(apis):
        label = f"apis[{index}]"
        if not isinstance(entry, dict):
            problems.append(f"{label}: must be an object")
            continue
        api = entry.get("api")
        if not isinstance(api, str) or not api.startswith("Mod."):
            problems.append(f"{label}.api: must start with Mod.")
            api = str(api)
        if api in seen:
            problems.append(f"{label}.api: duplicate entry {api}")
        seen.add(api)
        for field in ("stability", "minimumLoader", "minimumApi", "verifiedScope"):
            if not isinstance(entry.get(field), str) or not entry[field].strip():
                problems.append(f"{label}.{field}: must be non-empty text")
        if entry.get("stability") not in STABILITY:
            problems.append(f"{label}.stability: must be one of {sorted(STABILITY)}")
        if not SEMVER_RE.fullmatch(str(entry.get("minimumApi", ""))):
            problems.append(f"{label}.minimumApi: must be a semver string")
    features = inv.get("features")
    if not isinstance(features, dict) or not features:
        problems.append("features must be a non-empty object")
        features = {}
    for feature, meta in features.items():
        label = f"features[{feature}]"
        if not isinstance(feature, str) or not feature.startswith("Mod."):
            problems.append(f"{label}: feature id must start with Mod.")
        if not isinstance(meta, dict):
            problems.append(f"{label}: must be an object")
            continue
        for field in ("minimumLoader", "minimumApi"):
            if not isinstance(meta.get(field), str) or not meta[field].strip():
                problems.append(f"{label}.{field}: must be non-empty text")
        if not SEMVER_RE.fullmatch(str(meta.get("minimumApi", ""))):
            problems.append(f"{label}.minimumApi: must be a semver string")
        if meta.get("stability", "stable") not in STABILITY:
            problems.append(f"{label}.stability: must be one of {sorted(STABILITY)}")
    starters = inv.get("starters")
    if not isinstance(starters, dict) or not starters:
        problems.append("starters must be a non-empty object")
        starters = {}
    for name, entry in starters.items():
        label = f"starters[{name}]"
        if name in RETIRED_STARTERS or str(name).startswith("blocks."):
            problems.append(f"{label}: retired block recipe starter must not be in the inventory")
            continue
        if not isinstance(entry, dict):
            problems.append(f"{label}: must be an object")
            continue
        if not isinstance(entry.get("minimumLoader"), str) or not entry["minimumLoader"].strip():
            problems.append(f"{label}.minimumLoader: must be non-empty text")
        if not isinstance(entry.get("api"), str) or not entry["api"].strip():
            problems.append(f"{label}.api: must be non-empty text")
        features_for = entry.get("features", [])
        if not isinstance(features_for, list):
            problems.append(f"{label}.features: must be a list")
        else:
            for feature in features_for:
                if feature not in features:
                    problems.append(f"{label}.features: unknown feature {feature}")
    aliases = inv.get("aliases")
    if not isinstance(aliases, dict) or not aliases:
        problems.append("aliases must be a non-empty object")
        aliases = {}
    for name, meta in aliases.items():
        label = f"aliases[{name}]"
        if not isinstance(name, str) or not name.startswith("Pndm."):
            problems.append(f"{label}: alias name must start with Pndm.")
        if not isinstance(meta, dict):
            problems.append(f"{label}: must be an object")
            continue
        for field in ("minimumLoader", "minimumApi", "verifiedScope"):
            if not isinstance(meta.get(field), str) or not meta[field].strip():
                problems.append(f"{label}.{field}: must be non-empty text")
        if meta.get("stability") not in STABILITY:
            problems.append(f"{label}.stability: must be one of {sorted(STABILITY)}")
        if not SEMVER_RE.fullmatch(str(meta.get("minimumApi", ""))):
            problems.append(f"{label}.minimumApi: must be a semver string")
        if not isinstance(meta.get("values"), list) or not meta["values"]:
            problems.append(f"{label}.values: must be a non-empty list")
    conventions = inv.get("conventions")
    if not isinstance(conventions, dict):
        problems.append("conventions must be an object")
    else:
        for name in ("hooks", "timers", "storage", "confirm", "restoreHandles"):
            if not isinstance(conventions.get(name), str) or not conventions[name].strip():
                problems.append(f"conventions.{name}: must be non-empty text")
    upgrade = inv.get("upgrade")
    if not isinstance(upgrade, dict) or not isinstance(upgrade.get("url"), str) or not upgrade["url"].startswith("https://"):
        problems.append("upgrade.url: must be an https:// URL")
    return problems


def check(root: Path) -> None:
    inv = load_inventory(root)
    problems = validate_inventory(inv, root)
    if problems:
        raise InventoryError(f"{INVENTORY}: " + "; ".join(problems))
    for path, content in expected_files(root, inv).items():
        if not path.is_file():
            raise InventoryError(f"missing generated file {path.relative_to(root)}; run tools/render_api_inventory.py --write")
        actual = path.read_text(encoding="utf-8")
        if actual != content:
            raise InventoryError(
                f"{path.relative_to(root)} is out of date with {INVENTORY}; run tools/render_api_inventory.py --write"
            )


def write(root: Path) -> list[Path]:
    inv = load_inventory(root)
    problems = validate_inventory(inv, root)
    if problems:
        raise InventoryError(f"{INVENTORY}: " + "; ".join(problems))
    written = []
    for path, content in expected_files(root, inv).items():
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8", newline="\n")
        written.append(path)
    return written


def self_test() -> int:
    with tempfile.TemporaryDirectory(prefix="pndm-inventory-") as tmp:
        root = Path(tmp)
        for rel in (INVENTORY, CATALOG, GUIDE, VERSION):
            source = Path(__file__).resolve().parents[1] / rel
            target = root / rel
            target.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(source, target)
        write(root)
        check(root)
        # Changing the inventory without regenerating must fail.
        inv = load_inventory(root)
        inv["apis"][0]["verifiedScope"] = inv["apis"][0]["verifiedScope"] + " (changed)"
        (root / INVENTORY).write_text(json.dumps(inv, indent=2) + "\n", encoding="utf-8")
        try:
            check(root)
        except InventoryError as exc:
            if "out of date" not in str(exc):
                raise
        else:
            raise AssertionError("stale generated guide/catalog was accepted")
        # Missing stability must fail validation.
        inv = load_inventory(root)
        inv["apis"][0]["stability"] = "optional"
        (root / INVENTORY).write_text(json.dumps(inv, indent=2) + "\n", encoding="utf-8")
        try:
            check(root)
        except InventoryError as exc:
            if "stability" not in str(exc):
                raise
        else:
            raise AssertionError("invalid stability was accepted")
        # Restore accepted inventory, then a catalog with an extra line must be reported.
        inv["apis"][0]["stability"] = "stable"
        (root / INVENTORY).write_text(json.dumps(inv, indent=2) + "\n", encoding="utf-8")
        write(root)
        catalog = root / CATALOG
        catalog.write_text(catalog.read_text(encoding="utf-8") + "-- extra\n", encoding="utf-8")
        try:
            check(root)
        except InventoryError as exc:
            if "out of date" not in str(exc):
                raise
        else:
            raise AssertionError("stale catalog was accepted")
        # Retired block recipe starters must not reappear in the inventory or guide.
        write(root)
        inv = load_inventory(root)
        inv["starters"]["blocks.starter"] = {
            "minimumLoader": "1.1.0", "api": "^1.4", "features": [],
        }
        (root / INVENTORY).write_text(json.dumps(inv, indent=2) + "\n", encoding="utf-8")
        retired_problems = validate_inventory(inv, root)
        if not any("blocks.starter" in problem and "retired" in problem
                   for problem in retired_problems):
            raise AssertionError("retired blocks.starter was accepted")
        inv["starters"].pop("blocks.starter")
        (root / INVENTORY).write_text(json.dumps(inv, indent=2) + "\n", encoding="utf-8")
        write(root)
        for starter in ("workspace.basic", "workspace.language", "workspace.drink"):
            if starter not in inv["starters"]:
                raise AssertionError(f"required starter {starter} is missing")
        for starter in ("blocks.starter", "blocks.everyTurns", "blocks.playEffect", "blocks.stopEffect"):
            if starter in inv["starters"]:
                raise AssertionError(f"retired starter {starter} is still present")
        guide = (root / GUIDE).read_text(encoding="utf-8")
        if "Starter / recipe" in guide or "Block recipes" in guide or "blocks." in guide:
            raise AssertionError("guide still contains retired block recipe guidance")
        if "| Starter | Minimum loader | API range | Feature checks |" not in guide:
            raise AssertionError("guide starter table header is out of date")
    print("API inventory self-test passed (write/check, stale guide, invalid stability, stale catalog, retired block starters).")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--check", action="store_true")
    group.add_argument("--write", action="store_true")
    group.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    try:
        if args.self_test:
            return self_test()
        if args.write:
            for path in write(args.root.resolve()):
                print(f"Wrote {path.relative_to(args.root.resolve())}")
            return 0
        check(args.root.resolve())
        print("API inventory check passed (api/inventory.json, feature_catalog.lua, compatibility guide table).")
        return 0
    except InventoryError as exc:
        print(f"API inventory check failed: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
