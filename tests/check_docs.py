#!/usr/bin/env python3
"""Syntax-check Lua examples in docs and execute blocks marked with `-- run`."""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import subprocess
import sys
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
DOCS = ROOT / "docs"
FENCE = re.compile(r"^```lua(?:[ \t]+[^\n]*)?[ \t]*\n(.*?)^```[ \t]*$", re.MULTILINE | re.DOTALL)


def examples():
    paths = sorted([*DOCS.glob("*.md"), *DOCS.glob("api/*.md")])
    for path in paths:
        text = path.read_text(encoding="utf-8")
        for match in FENCE.finditer(text):
            code = match.group(1)
            line = text.count("\n", 0, match.start()) + 2
            marked_run = any(row.strip() == "-- run" for row in code.splitlines()[:2])
            yield path, line, code, marked_run


def check_permissions_wording(root: pathlib.Path) -> list[str]:
    """Advisory permissions wording is verified separately from the API inventory."""
    problems = []
    schema_path = root / "api/mod.schema.json"
    loader_doc = root / "docs/api/loader.md"
    modding_doc = root / "docs/MODDING.md"
    try:
        schema = json.loads(schema_path.read_text(encoding="utf-8"))
        description = schema["properties"]["permissions"]["description"]
        if "Informational only" not in description or "trusted code" not in description:
            problems.append(f"{schema_path.relative_to(root)}: permissions must say Informational only and trusted code")
        loader_text = loader_doc.read_text(encoding="utf-8")
        if ("Informational only and shown to the player; mods are trusted code and are not sandboxed"
                not in loader_text):
            problems.append(f"{loader_doc.relative_to(root)}: permissions must say informational, trusted and not sandboxed")
        modding_text = modding_doc.read_text(encoding="utf-8")
        row = next((line for line in modding_text.splitlines() if line.startswith("| `permissions` |")), "")
        if "informational only" not in row.lower() or "not sandboxed" not in row.lower():
            problems.append(f"{modding_doc.relative_to(root)}: permissions row must say informational only and not sandboxed")
        for path, text in ((schema_path, json.dumps(schema)), (loader_doc, loader_text), (modding_doc, modding_text)):
            lowered = text.lower()
            if "permissions" in lowered and ("sandboxed by" in lowered or "enforced by the loader" in lowered):
                problems.append(f"{path.relative_to(root)}: permissions must not be described as sandboxed/enforced")
    except (OSError, KeyError, json.JSONDecodeError) as exc:
        problems.append(f"permissions wording check failed: {exc}")
    return problems


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--luac", default="luac", help="Lua compiler executable (default: luac)")
    parser.add_argument("--lua", default="lua", help="Lua interpreter executable (default: lua)")
    args = parser.parse_args()

    errors = 0
    for problem in check_permissions_wording(ROOT):
        print(problem, file=sys.stderr)
        errors += 1
    for path in DOCS.rglob("*.md"):
        text = path.read_text(encoding="utf-8")
        for block in re.finditer(r"^```json[ \t]*\n(.*?)^```[ \t]*$", text, re.M | re.S):
            try:
                json.loads(block[1])
            except json.JSONDecodeError as exc:
                line = text.count("\n", 0, block.start(1)) + exc.lineno
                print(f"{path.relative_to(ROOT)}:{line}: {exc.msg}", file=sys.stderr)
                errors += 1
    count = 0
    run_count = 0
    for path, line, code, should_run in examples():
        count += 1
        rel = path.relative_to(ROOT)
        with tempfile.NamedTemporaryFile("w", suffix=".lua", encoding="utf-8") as source:
            source.write(code)
            source.flush()
            check = subprocess.run([args.luac, "-p", source.name], text=True, capture_output=True)
            if check.returncode:
                print(f"{rel}:{line}: Lua syntax error\n{check.stderr.rstrip()}", file=sys.stderr)
                errors += 1
                continue
            if should_run:
                run_count += 1
                run = subprocess.run(
                    [args.lua, str(ROOT / "tests/run_doc_example.lua"), source.name],
                    cwd=ROOT, text=True, capture_output=True, timeout=30,
                )
                if run.returncode:
                    detail = (run.stdout + run.stderr).rstrip()
                    print(f"{rel}:{line}: runnable example failed\n{detail}", file=sys.stderr)
                    errors += 1
    if errors:
        print(f"{errors} error(s) in {count} Lua example(s)", file=sys.stderr)
        return 1
    print(f"Checked {count} Lua examples ({run_count} executed); all syntax is valid.")
    print("Advisory permissions wording check passed (schema, loader guide and modding guide agree).")
    return 0


if __name__ == "__main__":
    sys.exit(main())
