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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--luac", default="luac", help="Lua compiler executable (default: luac)")
    parser.add_argument("--lua", default="lua", help="Lua interpreter executable (default: lua)")
    args = parser.parse_args()

    errors = 0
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
    return 0


if __name__ == "__main__":
    sys.exit(main())
