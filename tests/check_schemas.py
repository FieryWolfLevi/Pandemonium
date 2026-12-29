#!/usr/bin/env python3
"""Validate shipped mod data against the public JSON schemas.

Dependency: `python -m pip install jsonschema` (Draft 7 support).
Run from any directory with `python tests/check_schemas.py`.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path
from typing import Any

try:
    from jsonschema import Draft7Validator
except ImportError as exc:  # pragma: no cover - depends on CI environment
    raise SystemExit(
        "Missing dependency: jsonschema. Install with `python -m pip install jsonschema`."
    ) from exc


ROOT = Path(__file__).resolve().parents[1]


def load_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise ValueError(f"{path.relative_to(ROOT)}: {exc}") from exc


def validator(schema_name: str) -> Draft7Validator:
    schema = load_json(ROOT / "api" / schema_name)
    Draft7Validator.check_schema(schema)
    return Draft7Validator(schema)


def validate_instance(checker: Draft7Validator, value: Any) -> list[str]:
    errors = sorted(checker.iter_errors(value), key=lambda error: list(error.absolute_path))
    return [
        f"/{'/'.join(map(str, error.absolute_path))}: {error.message}"
        for error in errors
    ]


def require_valid(checker: Draft7Validator, value: Any, label: str) -> None:
    errors = validate_instance(checker, value)
    if errors:
        raise AssertionError(f"{label} unexpectedly invalid:\n  " + "\n  ".join(errors))


def require_invalid(checker: Draft7Validator, value: Any, label: str) -> None:
    if not validate_instance(checker, value):
        raise AssertionError(f"{label} unexpectedly valid")


def run_validator_self_tests(checkers: dict[str, Draft7Validator]) -> None:
    manifests = checkers["mod.schema.json"]
    drinks = checkers["drinks.schema.json"]
    cards = checkers["cards.schema.json"]

    require_valid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "Example", "version": "1.0",
        "settings": [{"key": "enabled", "type": "bool", "default": True}],
    }, "valid manifest")
    require_valid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "Example", "version": "1.0",
        "luaCompat": "extlua-4.0-subset-v1",
    }, "valid explicit luaCompat manifest")
    require_invalid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "Example", "version": "1.0",
        "luaCompat": "extlua-4.0",
    }, "unknown luaCompat mode")
    require_invalid(manifests, {"format": 1, "id": "bad id", "name": "X", "version": "1"},
                    "manifest with invalid id")
    require_invalid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
        "settings": [{"key": "mode", "type": "choice", "choices": []}],
    }, "empty choice list")
    require_invalid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
        "update": {"github": "owner/repo", "asset": ".."},
    }, "update.asset parent reference")
    for field in ("homepage", "issues"):
        require_invalid(manifests, {
            "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
            field: "https:///path",
        }, f"hostless {field}")
        require_valid(manifests, {
            "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
            field: "https://example.com/path?user=a@b",
        }, f"{field} with @ in query")
    require_invalid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
        "update": {"url": "https://?x"},
    }, "hostless update.url")
    require_valid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
        "update": {"url": "https://example.com/update.json?user=a@b"},
    }, "update.url with @ in query")

    sha = "a" * 64
    require_valid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
        "nativeEntry": {"path": "version.dll", "sha256": sha, "architecture": "x64",
                        "role": "standalone", "settings": ["Fov.ini"],
                        "gameBuildSha256": sha},
    }, "valid explicit nativeEntry")
    require_valid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
        "nativeEntry": {"path": "bin/Version.Dll", "sha256": sha, "architecture": "x64",
                        "role": "standalone"},
    }, "nativeEntry mixed-case extension")
    require_invalid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
        "nativeEntry": {"path": "../version.dll", "sha256": sha, "architecture": "x64",
                        "role": "standalone"},
    }, "nativeEntry path traversal")
    require_invalid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
        "nativeEntry": {"path": "version.dll", "sha256": sha, "architecture": "x64",
                        "role": "host"},
    }, "nativeEntry role enum")
    require_invalid(manifests, {
        "format": 1, "id": "Example_Mod", "name": "X", "version": "1",
        "nativeEntry": {"path": "version.dll", "sha256": sha, "architecture": "x64",
                        "role": "standalone", "extra": 1},
    }, "nativeEntry unknown field")

    require_valid(drinks, [{"id": 1000, "name": {"en": "Example", "ja": "例"},
                            "pool": "special", "reaction": ["LINE_A", "LINE_B"]}],
                  "valid bare drinks list")
    require_valid(drinks, {"drinks": [{"id": 1001, "name": "Example", "unlockedBySoul": 7,
                                       "unlock": False, "cards": {"101": 0}}]},
                  "valid wrapped drinks list")
    require_invalid(drinks, {"drinks": [{"id": 999, "name": "Too low"}]},
                    "drink id below custom range")
    require_invalid(drinks, {"drinks": [{"id": 1000, "name": "Bad", "pool": "unknown"}]},
                    "unknown drink pool")

    require_valid(cards, {"cards": [{"id": 2000, "name": "Example",
                                     "requiredAlcohol": [0, 3], "rankParams": {"1": {"Value": 2}}}]},
                  "valid wrapped cards list")
    require_valid(cards, [{"id": 2001, "name": "Example", "params": {"Multiplier": 1.5}}],
                  "valid bare cards list")
    require_invalid(cards, [{"id": 2002, "name": "Bad", "drawRate": 1001}],
                    "card drawRate above limit")
    require_invalid(cards, [{"id": 2003, "name": "Bad", "params": {"Unexpected": 1}}],
                    "unknown card effect parameter")


def check_repository(checkers: dict[str, Draft7Validator]) -> list[str]:
    problems: list[str] = []
    examples_root = ROOT / "examples"
    manifest_paths = sorted(examples_root.rglob("mod.json")) if examples_root.exists() else []
    if not manifest_paths:
        problems.append("examples/: no mod.json files found")

    for path in manifest_paths:
        label = path.relative_to(ROOT).as_posix()
        try:
            value = load_json(path)
            problems.extend(f"{label}{err}" for err in validate_instance(checkers["mod.schema.json"], value))
            if isinstance(value, dict) and value.get("id") != path.parent.name:
                problems.append(f"{label}: manifest id must equal containing mod directory ({path.parent.name!r})")
        except ValueError as exc:
            problems.append(str(exc))

    for schema_name, data_name in (("drinks.schema.json", "drinks.json"),
                                   ("cards.schema.json", "cards.json")):
        for path in sorted(examples_root.rglob(data_name)) if examples_root.exists() else []:
            label = path.relative_to(ROOT).as_posix()
            try:
                value = load_json(path)
                problems.extend(f"{label}{err}" for err in validate_instance(checkers[schema_name], value))
            except ValueError as exc:
                problems.append(str(exc))
    return problems


def main() -> int:
    checkers = {
        "mod.schema.json": validator("mod.schema.json"),
        "drinks.schema.json": validator("drinks.schema.json"),
        "cards.schema.json": validator("cards.schema.json"),
    }
    run_validator_self_tests(checkers)
    problems = check_repository(checkers)
    if problems:
        print("Schema validation failed:", file=sys.stderr)
        for problem in problems:
            print(f"- {problem}", file=sys.stderr)
        return 1

    manifest_count = len(list((ROOT / "examples").rglob("mod.json")))
    data_count = sum(len(list((ROOT / "examples").rglob(name))) for name in ("drinks.json", "cards.json"))
    print(f"Schema validation passed (self-tests, {manifest_count} mod manifest(s), {data_count} drinks/cards file(s)).")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
