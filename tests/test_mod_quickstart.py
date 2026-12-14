#!/usr/bin/env python3
"""Tests for the one-click workspace setup and interactive `create-mod` workflow."""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "modders-tools" / "cli.py"
MOD_SCHEMA = ROOT / "api" / "mod.schema.json"

sys.path.insert(0, str(ROOT / "modders-tools" / "workspace"))

import create_mod  # noqa: E402

try:  # jsonschema is an optional check dependency
    from jsonschema import Draft7Validator
except ImportError:  # pragma: no cover - exercised without the check extra
    Draft7Validator = None


def run(*args: str, cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(CLI), *args],
        cwd=cwd,
        text=True,
        capture_output=True,
        timeout=120,
    )


def setup_workspace(workspace: Path, *extra: str) -> subprocess.CompletedProcess[str]:
    return run(
        "setup",
        str(workspace),
        "--yes",
        "--skip-game",
        "--skip-reference",
        *extra,
    )


class SlugTests(unittest.TestCase):
    def test_slugify_uses_schema_safe_ids(self) -> None:
        self.assertEqual(create_mod.slugify("My Cool Mod"), "My_Cool_Mod")
        self.assertEqual(create_mod.slugify("  Overwatch: Skin  "), "Overwatch_Skin")
        self.assertEqual(create_mod.slugify("2048 Remake"), "mod_2048_Remake")
        self.assertEqual(create_mod.slugify("!!!"), "MyMod")
        for value in ("My Cool Mod", "2048 Remake", "A/B"):
            self.assertRegex(create_mod.slugify(value), r"^[A-Za-z0-9_]+$")

    def test_template_aliases(self) -> None:
        self.assertEqual(create_mod.normalize_template("lua"), "basic")
        self.assertEqual(create_mod.normalize_template("Language"), "language")
        with self.assertRaises(ValueError):
            create_mod.normalize_template("drinks")


class SetupTests(unittest.TestCase):
    def test_non_interactive_setup_writes_editor_config_and_wrappers(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace = Path(tmp) / "workspace"
            result = setup_workspace(workspace)
            self.assertEqual(result.returncode, 0, result.stderr)

            luarc = json.loads((workspace / ".luarc.json").read_text())
            self.assertEqual(luarc["runtime.version"], "Lua 5.4")
            self.assertIn("api/types", luarc["workspace.library"])
            self.assertIn(".sdk", luarc["workspace.library"])
            self.assertIn("Mod", luarc["diagnostics.globals"])

            extensions = json.loads((workspace / ".vscode" / "extensions.json").read_text())
            self.assertIn("sumneko.lua", extensions["recommendations"])
            settings = json.loads((workspace / ".vscode" / "settings.json").read_text())
            self.assertIn("api/types", settings["Lua.workspace.library"])

            self.assertEqual(
                (workspace / "AGENTS.md").read_text(encoding="utf-8"),
                (ROOT / "modders-tools" / "AGENTS.md").read_text(encoding="utf-8"),
            )
            self.assertTrue((workspace / "api" / "types" / "pandemonium.lua").is_file())
            self.assertTrue((workspace / "api" / "mod.schema.json").is_file())
            self.assertTrue((workspace / "mods").is_dir())
            self.assertTrue((workspace / "create-mod.sh").is_file())
            self.assertTrue((workspace / "create-mod.bat").is_file())
            self.assertTrue(os.access(workspace / "create-mod.sh", os.X_OK))
            self.assertTrue((workspace / "README.md").is_file())
            self.assertTrue((workspace / ".sdk").is_dir())

    def test_setup_generates_local_sdk_from_snapshot(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace = Path(tmp) / "workspace"
            snapshot = Path(tmp) / "snapshot.json"
            snapshot.write_text(
                json.dumps(
                    {
                        "packages": [
                            {
                                "package": "/Script/Bacchus",
                                "classes": [{"name": "BCS_Board", "properties": [], "functions": []}],
                                "structs": [],
                                "enums": [],
                            }
                        ]
                    }
                )
            )
            result = run(
                "setup",
                str(workspace),
                "--yes",
                "--skip-game",
                "--skip-reference",
                "--snapshot",
                str(snapshot),
                "--sdk-filter",
                "/Script/Bacchus",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            generated = workspace / ".sdk" / "Script_Bacchus.lua"
            self.assertTrue(generated.is_file())
            self.assertIn("BCS_Board", generated.read_text(encoding="utf-8"))

    def test_setup_refuses_workspace_inside_repository(self) -> None:
        result = setup_workspace(ROOT / "_test-workspace")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("outside the repository", result.stderr)
        self.assertFalse((ROOT / "_test-workspace").exists())

    def test_setup_can_create_template_mod(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace = Path(tmp) / "workspace"
            result = setup_workspace(
                workspace,
                "--create-mod",
                "--mod-name",
                "Workspace Starter",
                "--author",
                "Tester",
                "--template",
                "basic",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            mod_dir = workspace / "mods" / "Workspace_Starter"
            self.assertTrue((mod_dir / "mod.json").is_file())
            self.assertTrue((mod_dir / "main.lua").is_file())


class CreateModTests(unittest.TestCase):
    def assert_valid_manifest(self, manifest: dict, folder_name: str) -> None:
        if Draft7Validator is not None:
            errors = list(Draft7Validator(json.loads(MOD_SCHEMA.read_text())).iter_errors(manifest))
            self.assertEqual(errors, [])
        else:
            self.assertEqual(manifest["format"], 1)
            self.assertRegex(manifest["id"], r"^[A-Za-z0-9_]+$")
            self.assertEqual(manifest["id"], folder_name)
            self.assertTrue(manifest["name"])
            self.assertTrue(manifest["version"])
            self.assertRegex(manifest.get("api", ""), r"^\^1\.")
            for setting in manifest.get("settings", []):
                self.assertIn(setting["type"], ("bool", "number", "choice", "key", "string"))

    def test_basic_mod_noninteractive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace = Path(tmp) / "workspace"
            result = run(
                "create-mod",
                "--root",
                str(workspace),
                "--yes",
                "--name",
                "Quick Mod",
                "--author",
                "Tester",
                "--game-version",
                "1.2.3",
                "--description",
                "A test mod.",
                "--template",
                "basic",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            mod_dir = workspace / "mods" / "Quick_Mod"
            manifest = json.loads((mod_dir / "mod.json").read_text())
            self.assert_valid_manifest(manifest, "Quick_Mod")
            self.assertEqual(manifest["name"], "Quick Mod")
            self.assertEqual(manifest["author"], "Tester")
            self.assertEqual(manifest["game"], "1.2.3")
            self.assertEqual(manifest["description"], "A test mod.")
            main = (mod_dir / "main.lua").read_text()
            self.assertIn("Mod.keys.bind", main)
            self.assertIn("Mod.ui.toast", main)
            self.assertFalse((mod_dir / "lang").exists())

    def test_language_mod_noninteractive(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace = Path(tmp) / "workspace"
            result = run(
                "create-mod",
                "--root",
                str(workspace),
                "--yes",
                "--name",
                "Language Mod",
                "--id",
                "Language_Mod",
                "--author",
                "Tester",
                "--template",
                "lang",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            mod_dir = workspace / "mods" / "Language_Mod"
            manifest = json.loads((mod_dir / "mod.json").read_text())
            self.assert_valid_manifest(manifest, "Language_Mod")
            strings = json.loads((mod_dir / "lang" / "en.json").read_text())
            self.assertIn("greeting", strings)
            self.assertIn("Mod.lang.t", (mod_dir / "main.lua").read_text())

    def test_invalid_id_is_rejected(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            result = run(
                "create-mod",
                "--root",
                tmp,
                "--yes",
                "--name",
                "Bad Mod",
                "--id",
                "bad id",
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("mod id", result.stderr)
            self.assertFalse((Path(tmp) / "mods" / "bad id").exists())

    def test_existing_mod_requires_force(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace = Path(tmp)
            first = run("create-mod", "--root", tmp, "--yes", "--name", "Twice")
            self.assertEqual(first.returncode, 0, first.stderr)
            second = run("create-mod", "--root", tmp, "--yes", "--name", "Twice")
            self.assertNotEqual(second.returncode, 0)
            third = run("create-mod", "--root", tmp, "--yes", "--name", "Twice", "--force")
            self.assertEqual(third.returncode, 0, third.stderr)


if __name__ == "__main__":
    unittest.main()
