#!/usr/bin/env python3
"""Create and validate grouped JSON locale packs without modifying existing files.

Locale files use ``{group: {key: string}}``. Reference locales are read from
``WORKSPACE/locales/CODE.json`` (or ``translations`` when no locales file exists).
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

MAX_FILE = 16 * 1024 * 1024
REPO = Path(__file__).resolve().parents[1]
CODE_RE = re.compile(r"[A-Za-z0-9]+(?:-[A-Za-z0-9]+)*\Z")
IDENT = r"[A-Za-z_][A-Za-z0-9_]*"
# Patterns used by game strings: numbered Unreal/FText arguments and named
# brace placeholders used by custom packs. Square brackets are ordinary prose
# in the source locale and are intentionally not treated as control tokens.
PLACEHOLDER_RE = re.compile(r"\{\{\s*" + IDENT + r"\s*\}\}|\{(?:\d+|" + IDENT + r")\}")
PRINTF_RE = re.compile(r"%(?:\d+\$)?[-+#0]*(?:\d+)?(?:\.\d+)?[diouxXeEfFgGcrsa]")
MARKUP_RE = re.compile(r"</?(?:b|i|u|s|br|color|font|img|sprite)(?:\s+[^<>]*)?\s*/?>", re.I)


class PackError(ValueError):
    pass


def _duplicates(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise PackError(f"duplicate JSON key: {key!r}")
        result[key] = value
    return result


def _safe_workspace(path: Path) -> Path:
    # Keep private translation workspaces outside the repository and reject
    # symlinked roots so the destination cannot be redirected unexpectedly.
    if path.is_symlink():
        raise PackError("workspace must not be a symlink")
    try:
        root = path.resolve(strict=True)
    except OSError as exc:
        raise PackError(f"workspace does not exist: {path}") from exc
    if not root.is_dir():
        raise PackError("workspace must be a directory")
    if root == REPO or root.is_relative_to(REPO):
        raise PackError("workspace must be outside the repository")
    return root


def _safe_child(root: Path, relative: str, *, must_exist: bool) -> Path:
    rel = Path(relative)
    if rel.is_absolute() or not rel.parts or any(p in ("", ".", "..") for p in rel.parts):
        raise PackError("file path must be a safe relative path inside the workspace")
    path = root.joinpath(rel)
    cursor = root
    for part in rel.parts:
        cursor = cursor / part
        if cursor.is_symlink():
            raise PackError("symlinks are not allowed in workspace paths")
    try:
        resolved = path.resolve(strict=must_exist)
    except OSError as exc:
        raise PackError(f"file not found: {relative}") from exc
    if not resolved.is_relative_to(root):
        raise PackError("file path escapes the workspace")
    return resolved


def _read_json(path: Path):
    if path.is_symlink() or not path.is_file() or path.stat().st_size > MAX_FILE:
        raise PackError(f"missing, symlinked, or oversized JSON file: {path.name}")
    try:
        return json.loads(path.read_text(encoding="utf-8"), object_pairs_hook=_duplicates)
    except (UnicodeError, json.JSONDecodeError) as exc:
        raise PackError(f"invalid JSON in {path.name}: {exc}") from exc


def _validate_shape(value, label):
    if not isinstance(value, dict):
        raise PackError(f"{label}: top level must be an object of groups")
    if not value:
        raise PackError(f"{label}: locale has no groups")
    for group, rows in value.items():
        if not isinstance(group, str) or not group.strip():
            raise PackError(f"{label}: group names must be non-empty strings")
        if not isinstance(rows, dict):
            raise PackError(f"{label}: group {group!r} must contain an object of keys")
        for key, text in rows.items():
            if not isinstance(key, str) or not key.strip():
                raise PackError(f"{label}: keys in {group!r} must be non-empty strings")
            if not isinstance(text, str):
                raise PackError(f"{label}: {group}.{key} must be a string")


def _reference_path(root: Path, code: str) -> Path:
    if not CODE_RE.fullmatch(code):
        raise PackError("reference must be a locale code")
    for base in ("locales", "translations"):
        rel = f"{base}/{code}.json"
        candidate = root / rel
        if candidate.exists() or candidate.is_symlink():
            return _safe_child(root, rel, must_exist=True)
    raise PackError(f"reference locale not found: {code}")


def init_template(workspace: Path, code: str, reference: str) -> Path:
    root = _safe_workspace(workspace)
    if not CODE_RE.fullmatch(code):
        raise PackError("locale code must use letters/digits separated by single hyphens")
    ref = _read_json(_reference_path(root, reference))
    _validate_shape(ref, "reference")
    rel = f"translations/{code}.json"
    output = root / rel
    # Create one directory level only, and never follow or replace an existing path.
    translations = root / "translations"
    if translations.is_symlink() or (translations.exists() and not translations.is_dir()):
        raise PackError("translations must be a real directory")
    translations.mkdir(exist_ok=True)
    output = _safe_child(root, rel, must_exist=False)
    if output.exists() or output.is_symlink():
        raise PackError(f"refusing to overwrite existing file: {rel}")
    blank = {group: {key: "" for key in rows} for group, rows in ref.items()}
    payload = json.dumps(blank, ensure_ascii=False, sort_keys=True, indent=2) + "\n"
    # Exclusive creation closes the race between the existence check and write.
    with output.open("x", encoding="utf-8", newline="\n") as stream:
        stream.write(payload)
    return output


def _tokens(text: str):
    # Argument placeholders may move for grammar; compare multiplicity, not
    # order. Rich text tags are kept ordered because their nesting matters.
    return (tuple(sorted(PLACEHOLDER_RE.findall(text))),
            tuple(sorted(PRINTF_RE.findall(text))), tuple(MARKUP_RE.findall(text)))


def check_locale(workspace: Path, translation: str, reference: str, strict: bool = False):
    root = _safe_workspace(workspace)
    ref_path = _reference_path(root, reference)
    target_path = _safe_child(root, translation, must_exist=True)
    ref, target = _read_json(ref_path), _read_json(target_path)
    _validate_shape(ref, "reference")
    _validate_shape(target, "translation")
    missing, extra, placeholder_mismatches = [], [], []
    for group in sorted(set(ref) | set(target)):
        if group not in target:
            missing.extend(f"{group}.{key}" for key in sorted(ref[group]))
            continue
        if group not in ref:
            extra.extend(f"{group}.{key}" for key in sorted(target[group]))
            continue
        ref_keys, target_keys = set(ref[group]), set(target[group])
        missing.extend(f"{group}.{key}" for key in sorted(ref_keys - target_keys))
        extra.extend(f"{group}.{key}" for key in sorted(target_keys - ref_keys))
        for key in sorted(ref_keys & target_keys):
            # Empty strings are the normal result of init; report them as
            # incomplete entries instead of cascading placeholder failures.
            if not target[group][key].strip():
                continue
            expected, actual = _tokens(ref[group][key]), _tokens(target[group][key])
            if expected != actual:
                placeholder_mismatches.append({"entry": f"{group}.{key}",
                                               "expected": [list(x) for x in expected],
                                               "actual": [list(x) for x in actual]})
    incomplete = sorted([*missing, *extra])
    empty = sorted(f"{g}.{k}" for g, rows in target.items() for k, text in rows.items() if not text.strip())
    broken = bool(placeholder_mismatches)
    status = "broken" if broken else "incomplete" if incomplete or empty else "complete"
    report = {"status": status, "reference": reference, "translation": translation,
              "missing": missing, "extra": extra, "empty": empty,
              "placeholder_mismatches": placeholder_mismatches}
    return report, (status == "broken" or (strict and status != "complete"))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    init = commands.add_parser("init", help="create a blank translation template")
    init.add_argument("workspace", type=Path)
    init.add_argument("locale")
    init.add_argument("--reference", required=True)
    check = commands.add_parser("check", help="compare a translation against a reference")
    check.add_argument("workspace", type=Path)
    check.add_argument("translation", help="JSON path relative to WORKSPACE, such as translations/uk.json")
    check.add_argument("--reference", required=True)
    check.add_argument("--strict", action="store_true", help="fail unless every entry is translated")
    args = parser.parse_args(argv)
    try:
        if args.command == "init":
            print(f"created {init_template(args.workspace, args.locale, args.reference)}")
            return 0
        report, failed = check_locale(args.workspace, args.translation, args.reference, args.strict)
        print(json.dumps(report, ensure_ascii=False, indent=2))
        return int(failed)
    except (OSError, PackError) as exc:
        print(f"locale pack failed: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
