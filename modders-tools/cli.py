#!/usr/bin/env python3
"""Unified CLI entry point for the Pandemonium modders-tools suite."""
from __future__ import annotations

import runpy
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent

ASSET_TOOLS = {
    "pak-extract": ROOT / "assets" / "pak_extract.py",
    "ue-convert": ROOT / "assets" / "ue_convert.py",
}

LOCALE_TOOLS = {
    "export-locales": ROOT / "localization" / "export_locales.py",
    "pack": ROOT / "localization" / "locale_pack.py",
    "export-voices": ROOT / "localization" / "export_voices.py",
    "build-mod": ROOT / "localization" / "build_language_mod.py",
}

DISCOVERY_TOOLS = {
    "snapshot": ROOT / "discovery" / "build_snapshot.py",
    "index": ROOT / "discovery" / "index_snapshot.py",
    "diff": ROOT / "discovery" / "diff_snapshots.py",
    "usmap": ROOT / "discovery" / "usmap.py",
    "sdk": ROOT / "discovery" / "generate_sdk.py",
}

WORKSPACE_TOOLS = {
    "setup": ROOT / "workspace" / "setup_workspace.py",
    "create-mod": ROOT / "workspace" / "create_mod.py",
}

CHECK_TOOLS = {
    "check-mod": ("check", ROOT / "workspace" / "check_mod.py"),
    "build-zip": ("pack", ROOT / "workspace" / "check_mod.py"),
}

def _dispatch(script: Path, argv: list[str]) -> int:
    parent = str(script.parent)
    if parent not in sys.path:
        sys.path.insert(0, parent)
    old_argv = sys.argv
    sys.argv = [str(script), *argv]
    try:
        runpy.run_path(str(script), run_name="__main__")
        return 0
    except SystemExit as exc:
        code = exc.code
        return 0 if code is None else int(code)
    finally:
        sys.argv = old_argv


def _usage() -> str:
    return (
        "Usage: python3 modders-tools/cli.py <command> [args...]\n\n"
        "Commands:\n"
        "  assets <pak-extract|ue-convert> ...\n"
        "  locale <export-locales|pack|export-voices|build-mod> ...\n"
        "  snapshot ...    Build versioned reflection snapshot & .usmap\n"
        "  index ...       Build or query local discovery.sqlite\n"
        "  diff ...        Compare two snapshots for patch breakage\n"
        "  usmap ...       Validate or inspect a .usmap file\n"
        "  sdk ...         Generate local LuaLS annotations from a snapshot or index\n"
        "  setup ...       Create a VS Code-ready modding workspace (one-click installer)\n"
        "  create-mod ...  Create a new mod folder (basic Lua, language or custom drink)\n"
        "  check-mod ...   Check a mod statically (folder, schema, files, art paths, ids, compatibility; no game launch)\n"
        "  build-zip ...   Preview the archive, block errors, build <id>-<version>.zip + SHA256SUMS and show install steps\n"
    )


def main(argv: list[str] | None = None) -> int:
    if sys.version_info < (3, 10):
        print("Modders Tools requires Python 3.10 or newer. Check your Python version with --version.", file=sys.stderr)
        return 1
    args = list(sys.argv[1:] if argv is None else argv)
    if not args or args[0] in ("-h", "--help"):
        print(_usage(), end="")
        return 0

    cmd, rest = args[0], args[1:]
    if cmd == "assets":
        if not rest or rest[0] in ("-h", "--help"):
            print("Usage: python3 modders-tools/cli.py assets <pak-extract|ue-convert> [args...]")
            return 0
        sub, sub_rest = rest[0], rest[1:]
        if sub not in ASSET_TOOLS:
            print(f"Unknown assets tool: {sub}", file=sys.stderr)
            return 2
        return _dispatch(ASSET_TOOLS[sub], sub_rest)

    if cmd == "locale":
        if not rest or rest[0] in ("-h", "--help"):
            print("Usage: python3 modders-tools/cli.py locale <export-locales|pack|export-voices|build-mod> [args...]")
            return 0
        sub, sub_rest = rest[0], rest[1:]
        if sub not in LOCALE_TOOLS:
            print(f"Unknown locale tool: {sub}", file=sys.stderr)
            return 2
        return _dispatch(LOCALE_TOOLS[sub], sub_rest)

    if cmd in DISCOVERY_TOOLS:
        return _dispatch(DISCOVERY_TOOLS[cmd], rest)

    if cmd in WORKSPACE_TOOLS:
        return _dispatch(WORKSPACE_TOOLS[cmd], rest)

    if cmd in CHECK_TOOLS:
        subcommand, script = CHECK_TOOLS[cmd]
        return _dispatch(script, [subcommand, *rest])

    print(f"Unknown command: {cmd}\n\n{_usage()}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main())
