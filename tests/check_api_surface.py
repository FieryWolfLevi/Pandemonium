#!/usr/bin/env python3
"""Audit the live Mod facade against reachable LuaLS types and written references.

Usage: python3 tests/check_api_surface.py [--root REPO] [--lua LUA]

This checks *mentions*, not signature correctness or runtime behavior. A reference
must spell the complete Mod path. No baseline is used. Stub-only names and APIs on returned handles are outside this audit.
"""
from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
NAME = r"[A-Za-z_][A-Za-z_0-9]*"
PATH_RE = re.compile(r"(?<![\w.])Mod(?:\." + NAME + r")+(?![\w.])")
CLASS_RE = re.compile(r"^---@class\s+([\w.]+)(?:\s*:\s*([\w., ]+))?")
FIELD_RE = re.compile(r"^---@field\s+(?:public\s+|private\s+|protected\s+)?(" + NAME + r")\??\s+(.+)")
LOCAL_RE = re.compile(r"^local\s+(" + NAME + r")\s*=\s*\{")
METHOD_RE = re.compile(r"^function\s+(" + NAME + r")[.:](" + NAME + r")\s*\(")


def parse_stubs(files):
    classes, parents, callable_classes, globals_ = {}, {}, set(), set()
    for path in files:
        current, pending = None, None
        locals_ = {}
        for line in path.read_text(encoding="utf-8").splitlines():
            match = CLASS_RE.match(line)
            if match:
                current = pending = match.group(1)
                classes.setdefault(current, {})
                if match.group(2):
                    parents.setdefault(current, set()).update(x.strip() for x in match.group(2).split(","))
                continue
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
    return classes, parents, callable_classes, globals_


def stub_has(path, stubs):
    classes, parents, callable_classes, globals_ = stubs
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
        types = [t for owner in expanded for t in classes.get(owner, {}).get(name, ())]
        if not types:
            return False
        final = index == len(parts) - 1
        if final and any(re.match(r"fun\s*\(", t) for t in types):
            return True
        candidates = set()
        for kind in types:
            # The first token is the declared field type; do not treat names in
            # descriptions or function parameter/return types as its type.
            token = kind.split(None, 1)[0]
            candidates.update(re.findall(r"Pndm\.[A-Za-z_][\w.]*", token))
        if final:
            return bool(candidates & callable_classes)
    return False


def explicit_paths(text):
    return set(PATH_RE.findall(text))


def audit(root, lua):
    probe = root / "tests/check_api_surface.lua"
    result = subprocess.run([lua, str(probe), str(root)], capture_output=True, text=True, check=False)
    if result.returncode:
        raise RuntimeError("runtime probe failed:\n" + result.stderr.strip())
    runtime = set()
    for line in result.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) != 2 or parts[1] != "callable" or not PATH_RE.fullmatch(parts[0]):
            raise RuntimeError("unexpected runtime probe output: " + line)
        runtime.add(parts[0])
    if not runtime:
        raise RuntimeError("runtime probe found no callable APIs")
    stubs = parse_stubs(sorted((root / "api/types").glob("*.lua")))
    docs = [root / "docs/MODDING.md", *sorted((root / "docs/api").glob("*.md"))]
    if not docs[0].is_file() or len(docs) == 1:
        raise RuntimeError("reference documentation is missing")
    references = explicit_paths("\n".join(p.read_text(encoding="utf-8") for p in docs))
    missing = {"LuaLS": [], "reference": []}
    for path in sorted(runtime):
        if not stub_has(path, stubs): missing["LuaLS"].append(path)
        if path not in references: missing["reference"].append(path)
    return runtime, missing


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--lua", default="lua")
    args = parser.parse_args()
    try:
        runtime, missing = audit(args.root.resolve(), args.lua)
    except (OSError, RuntimeError) as err:
        print(f"API surface audit failed: {err}", file=sys.stderr)
        return 2
    print(f"Runtime callable paths: {len(runtime)}")
    for label, paths in missing.items():
        print(f"\nMissing {label} evidence: {len(paths)}")
        for path in paths: print(f"  {path}")
    return 1 if any(missing.values()) else 0


if __name__ == "__main__":
    sys.exit(main())
