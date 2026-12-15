#!/usr/bin/env python3
"""Audit the live Mod facade against reachable LuaLS types and written references.

Usage: python3 tests/check_api_surface.py [--root REPO] [--lua LUA] [--json]

Inventories runtime functions, non-callable fields/tables, LuaLS types, events,
returned handles, and documented/example/changelog Mod.* references.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
NAME = r"[A-Za-z_][A-Za-z_0-9]*"
PATH_RE = re.compile(r"(?<![\w.])Mod(?:\." + NAME + r")+(?![\w.])")
CLASS_RE = re.compile(r"^---@class\s+([\w.]+)(?:\s*:\s*([\w., ]+))?")
ALIAS_RE = re.compile(r"^---@alias\s+([\w.]+)(?:\s+(.+))?")
ENUM_RE = re.compile(r"^---@enum\s+([\w.]+)")
FIELD_RE = re.compile(r"^---@field\s+(?:public\s+|private\s+|protected\s+)?(" + NAME + r")\??\s+(.+)")
LOCAL_RE = re.compile(r"^local\s+(" + NAME + r")\s*=\s*\{")
METHOD_RE = re.compile(r"^function\s+(" + NAME + r")[.:](" + NAME + r")\s*\(")
EVENT_STR_RE = re.compile(r'"([A-Za-z_][A-Za-z0-9_.:-]*)"')


def parse_stubs(files):
    classes, parents, callable_classes, globals_ = {}, {}, set(), set()
    aliases, enums = {}, set()
    events = set()
    current_alias = None
    for path in files:
        current, pending = None, None
        locals_ = {}
        for line in path.read_text(encoding="utf-8").splitlines():
            match = CLASS_RE.match(line)
            if match:
                current = pending = match.group(1)
                current_alias = None
                classes.setdefault(current, {})
                if match.group(2):
                    parents.setdefault(current, set()).update(x.strip() for x in match.group(2).split(","))
                continue
            match = ALIAS_RE.match(line)
            if match:
                current = None
                current_alias = match.group(1)
                aliases.setdefault(current_alias, [])
                if match.group(2):
                    aliases[current_alias].append(match.group(2).strip())
                continue
            match = ENUM_RE.match(line)
            if match:
                current = None
                current_alias = None
                enums.add(match.group(1))
                continue
            if current_alias and line.startswith("---|"):
                val = line[4:].strip()
                aliases[current_alias].append(val)
                if "Event" in current_alias:
                    for ev in EVENT_STR_RE.findall(val):
                        events.add(ev)
                continue
            if not line.startswith("---"):
                current_alias = None
            match = FIELD_RE.match(line)
            if match and current:
                classes[current].setdefault(match.group(1), []).append(match.group(2))
                continue
            if (line.startswith("---@overload") or line.startswith("---@operator call:")) and current:
                callable_classes.add(current)
            match = LOCAL_RE.match(line)
            if match and pending:
                locals_[match.group(1)] = pending
                pending = None
            match = METHOD_RE.match(line)
            if match:
                owner, method = match.groups()
                if owner == "Mod":
                    globals_.add("Mod." + method)
                elif owner in locals_:
                    classes[locals_[owner]].setdefault(method, []).append("fun()")
            if line and not line.startswith("---") and not LOCAL_RE.match(line):
                current = None
    return {
        "classes": classes,
        "parents": parents,
        "callable_classes": callable_classes,
        "globals": globals_,
        "aliases": aliases,
        "enums": enums,
        "events": events,
    }


def stub_has(path, stubs):
    classes = stubs["classes"]
    parents = stubs["parents"]
    callable_classes = stubs["callable_classes"]
    globals_ = stubs["globals"]
    if path in globals_:
        return True
    parts = path.split(".")[1:]
    candidates = {"Pndm.Mod"}
    for index, name in enumerate(parts):
        expanded, pending = set(), list(candidates)
        while pending:
            item = pending.pop()
            if item not in expanded:
                expanded.add(item)
                pending.extend(parents.get(item, ()))
        types = [t for owner in expanded for t in classes.get(owner, {}).get(name, [])]
        if not types:
            return False
        final = index == len(parts) - 1
        if final and any(re.match(r"fun\s*\(", t) for t in types):
            return True
        candidates = set()
        for kind in types:
            token = kind.split(None, 1)[0]
            candidates.update(re.findall(r"Pndm\.[A-Za-z_][\w.]*", token))
        if final:
            return bool(candidates & callable_classes)
    return False


def explicit_paths(text):
    return set(PATH_RE.findall(text))


def collect_handles(stubs):
    handles = {}
    for cls_name, fields in sorted(stubs["classes"].items()):
        if "Handle" in cls_name:
            handles[cls_name] = sorted(fields.keys())
    return handles


def audit(root, lua):
    probe = root / "tests/check_api_surface.lua"
    result = subprocess.run([lua, str(probe), str(root)], capture_output=True, text=True, check=False)
    if result.returncode:
        raise RuntimeError("runtime probe failed:\n" + result.stderr.strip())
    runtime_callable = set()
    runtime_tables = set()
    runtime_values = set()
    for line in result.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) != 2 or not PATH_RE.fullmatch(parts[0]):
            raise RuntimeError("unexpected runtime probe output: " + line)
        path, kind = parts
        if kind == "callable":
            runtime_callable.add(path)
        elif kind == "table":
            runtime_tables.add(path)
        else:
            runtime_values.add(path)
    if not runtime_callable:
        raise RuntimeError("runtime probe found no callable APIs")

    stubs = parse_stubs(sorted((root / "api/types").glob("*.lua")))
    docs = [root / "docs/MODDING.md", *sorted((root / "docs/api").glob("*.md"))]
    if not docs[0].is_file() or len(docs) == 1:
        raise RuntimeError("reference documentation is missing")
    references = explicit_paths("\n".join(p.read_text(encoding="utf-8") for p in docs))

    example_files = sorted((root / "examples").glob("*/main.lua"))
    example_refs = explicit_paths("\n".join(p.read_text(encoding="utf-8") for p in example_files))
    changelog = root / "CHANGELOG.md"
    changelog_refs = explicit_paths(changelog.read_text(encoding="utf-8")) if changelog.is_file() else set()

    missing = {"LuaLS": [], "reference": []}
    for path in sorted(runtime_callable):
        if not stub_has(path, stubs):
            missing["LuaLS"].append(path)
        if path not in references:
            missing["reference"].append(path)

    inventory = {
        "runtime_callable": sorted(runtime_callable),
        "runtime_tables": sorted(runtime_tables),
        "runtime_values": sorted(runtime_values),
        "types": {
            "classes": sorted(stubs["classes"].keys()),
            "aliases": sorted(stubs["aliases"].keys()),
            "enums": sorted(stubs["enums"]),
        },
        "events": sorted(stubs["events"]),
        "handles": collect_handles(stubs),
        "references": {
            "docs_count": len(references),
            "examples_count": len(example_refs),
            "changelog_count": len(changelog_refs),
        },
        "missing": missing,
    }
    return inventory


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--lua", default="lua")
    parser.add_argument("--json", action="store_true", help="Print full inventory as JSON")
    args = parser.parse_args()
    try:
        inventory = audit(args.root.resolve(), args.lua)
    except (OSError, RuntimeError) as err:
        print(f"API surface audit failed: {err}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(inventory, indent=2))
    else:
        print(f"Runtime callable paths: {len(inventory['runtime_callable'])}")
        print(f"Runtime non-callable tables: {len(inventory['runtime_tables'])}")
        print(f"Runtime scalar/other fields: {len(inventory['runtime_values'])}")
        print(
            "LuaLS types: "
            f"{len(inventory['types']['classes'])} classes, "
            f"{len(inventory['types']['aliases'])} aliases, "
            f"{len(inventory['types']['enums'])} enums"
        )
        print(f"Events: {len(inventory['events'])}")
        print(f"Returned handles: {len(inventory['handles'])}")
        print(
            "References: "
            f"{inventory['references']['docs_count']} in docs, "
            f"{inventory['references']['examples_count']} in examples, "
            f"{inventory['references']['changelog_count']} in CHANGELOG.md"
        )
        for label, paths in inventory["missing"].items():
            print(f"\nMissing {label} evidence: {len(paths)}")
            for path in paths:
                print(f"  {path}")
    return 1 if any(inventory["missing"].values()) else 0


if __name__ == "__main__":
    sys.exit(main())
