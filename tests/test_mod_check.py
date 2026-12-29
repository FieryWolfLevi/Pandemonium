#!/usr/bin/env python3
"""Tests for the static Check mod and Build ZIP workflow (H25 / DX02)."""

from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "modders-tools" / "cli.py"
CHECK_MODULE_DIR = ROOT / "modders-tools" / "workspace"
sys.path.insert(0, str(CHECK_MODULE_DIR))

import check_mod  # noqa: E402
import modpack  # noqa: E402

PNG = b"\x89PNG\r\n\x1a\n" + b"\x00" * 32


def clean_env() -> dict[str, str]:
    env = dict(os.environ)
    for key in ("PANDEMONIUM_PNDM", "PNDM_BIN", "PANDEMONIUM_INSTALLER", "PANDEMONIUM_API_DIR"):
        env.pop(key, None)
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    return env


def run_cli(*args: str, cwd: Path | None = None, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(CLI), *args],
        cwd=cwd,
        text=True,
        capture_output=True,
        timeout=120,
        env=clean_env() if env is None else env,
    )


def setup_workspace(workspace: Path, *extra: str) -> subprocess.CompletedProcess[str]:
    return run_cli(
        "setup", str(workspace), "--yes", "--skip-game", "--skip-reference", *extra
    )


def create_mod(workspace: Path, mod_id: str = "TestMod", template: str = "basic", *extra: str) -> Path:
    result = run_cli(
        "create-mod", "--root", str(workspace), "--yes",
        "--name", mod_id, "--id", mod_id, "--author", "Tester", "--template", template, *extra,
    )
    if result.returncode != 0:
        raise AssertionError(result.stderr or result.stdout)
    return workspace / "mods" / mod_id


def write_json(path: Path, data: object) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


def read_json(path: Path) -> object:
    return json.loads(path.read_text(encoding="utf-8"))


class ApiVersionSyncTests(unittest.TestCase):
    def test_known_api_version_matches_loader(self) -> None:
        version = (ROOT / "loader/PandemoniumLoader/Scripts/core/version.lua").read_text(encoding="utf-8").strip()
        self.assertIn(version, (ROOT / "loader/PandemoniumLoader/Scripts/core/version.lua").read_text())
        expected = version.split('"')[1]
        self.assertEqual(check_mod.KNOWN_API_VERSION, expected)

    def test_semver_range_matches_loader_examples(self) -> None:
        for text in ("^1.0", ">=1.1 <2", "~1.4", "1.1.x", "*", "1.4.0", "^1.4"):
            _, error = check_mod._parse_range(text)
            self.assertIsNone(error, text)
        self.assertTrue(check_mod._satisfies("1.4.0", "^1.0"))
        self.assertTrue(check_mod._satisfies("1.4.0", "^1.4"))
        self.assertTrue(check_mod._satisfies("1.4.0", ">=1.1 <2"))
        self.assertTrue(check_mod._satisfies("1.4.0", "1.x"))
        self.assertFalse(check_mod._satisfies("1.4.0", "^2.0"))
        self.assertFalse(check_mod._satisfies("1.4.0", "~1.3"))
        self.assertFalse(check_mod._satisfies("1.4.0", "1.3.x"))
        for text in ("", "^^", "^2.0", "1..2"):
            _, error = check_mod._parse_range(text)
            if text == "^2.0":
                self.assertIsNone(error)
            else:
                self.assertIsNotNone(error, text)


class CleanRoundTripTests(unittest.TestCase):
    def test_drink_starter_check_preview_pack_and_unzip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "workspace"
            created = setup_workspace(
                workspace, "--create-mod", "--mod-name", "Round Trip Brew", "--mod-id", "RoundTripBrew",
                "--author", "Tester", "--template", "drink", "--drink-name", "Round Trip Brew",
                "--drink-alcohol", "7", "--drink-effect",
            )
            self.assertEqual(created.returncode, 0, created.stderr)
            mod = workspace / "mods" / "RoundTripBrew"
            check = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
            self.assertIn("0 error(s)", check.stdout)
            self.assertIn("cannot prove live behaviour", check.stdout)
            self.assertIn("Installer CLI: not found", check.stdout)
            self.assertIn("Setup:", check.stdout)

            out = root / "dist"
            preview = run_cli("build-zip", str(mod), "--out", str(out), "--preview", "--no-installer")
            self.assertEqual(preview.returncode, 0, preview.stdout + preview.stderr)
            self.assertIn("Archive preview:", preview.stdout)
            self.assertIn("Root: RoundTripBrew/mod.json", preview.stdout)
            self.assertIn("RoundTripBrew/mod.json", preview.stdout)
            self.assertIn("RoundTripBrew/main.lua", preview.stdout)
            self.assertFalse(out.exists(), "preview must not create the output folder")

            built = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            zip_path = out / "RoundTripBrew-1.0.0.zip"
            sums_path = out / "SHA256SUMS"
            self.assertTrue(zip_path.is_file())
            self.assertTrue(sums_path.is_file())
            payload = zip_path.read_bytes()
            digest = hashlib.sha256(payload).hexdigest()
            self.assertEqual(sums_path.read_text(encoding="utf-8"), f"{digest}  RoundTripBrew-1.0.0.zip\n")
            self.assertIn(f"Built ZIP: {zip_path}", built.stdout)
            self.assertIn("Installation:", built.stdout)
            self.assertIn("<game>/Mods/RoundTripBrew/mod.json", built.stdout)
            self.assertIn("Extract this ZIP directly into <game>/Mods/", built.stdout)
            self.assertIn("do not create a RoundTripBrew subfolder first", built.stdout)
            self.assertIn("Release description (static check only; in-game behaviour is unverified):", built.stdout)
            self.assertIn("Credits: Tester", built.stdout)
            self.assertIn("Tested game versions: (none declared)", built.stdout)
            self.assertIn("Mod API: ^1.4", built.stdout)

            with zipfile.ZipFile(zip_path) as archive:
                infos = archive.infolist()
                names = [info.filename for info in infos]
                self.assertEqual(names, sorted(names))
                self.assertEqual(names, [
                    "RoundTripBrew/README.md",
                    "RoundTripBrew/drinks.json",
                    "RoundTripBrew/main.lua",
                    "RoundTripBrew/mod.json",
                ])
                self.assertTrue(all(name.startswith("RoundTripBrew/") for name in names))
                self.assertFalse(any(name.startswith("RoundTripBrew/RoundTripBrew/") for name in names))
                for info in infos:
                    self.assertEqual(info.compress_type, zipfile.ZIP_STORED)
                    self.assertEqual(info.date_time, (1980, 1, 1, 0, 0, 0))
                manifest = json.loads(archive.read("RoundTripBrew/mod.json").decode("utf-8"))
                self.assertEqual(manifest["id"], "RoundTripBrew")
                self.assertEqual(manifest["api"], "^1.4")
                self.assertEqual(manifest["author"], "Tester")

            # Unzip directly into a second clean Mods directory (no precreated id folder).
            installed_mods = root / "clean-profile" / "Mods"
            installed_mods.mkdir(parents=True)
            with zipfile.ZipFile(zip_path) as archive:
                archive.extractall(installed_mods)
            target = installed_mods / "RoundTripBrew"
            self.assertTrue((target / "mod.json").is_file())
            self.assertFalse((target / "RoundTripBrew").exists())
            self.assertEqual(sorted(path.name for path in installed_mods.iterdir()), ["RoundTripBrew"])
            clean_check = run_cli("check-mod", str(target), "--no-installer")
            self.assertEqual(clean_check.returncode, 0, clean_check.stdout + clean_check.stderr)
            self.assertIn("OK for RoundTripBrew", clean_check.stdout)
            self.assertEqual(read_json(target / "drinks.json")["drinks"][0]["alcohol"], 7)
            packaged_main = (target / "main.lua").read_text(encoding="utf-8")
            self.assertEqual(packaged_main, (mod / "main.lua").read_text(encoding="utf-8"))
            self.assertIn("local targetRegistered = false", packaged_main)
            self.assertIn("if not targetRegistered then", packaged_main)
            self.assertIn("if targetRegistered and token == placeToken then placeDrink(attempt + 1) end",
                          packaged_main)
            self.assertIn("if targetRegistered then\nMod.game.on(\"drink\"", packaged_main)

    def test_basic_lua_project_with_settings_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "workspace"
            self.assertEqual(setup_workspace(workspace).returncode, 0)
            mod = create_mod(workspace, "BasicRoundtrip", "basic")
            manifest = read_json(mod / "mod.json")
            self.assertEqual([setting["key"] for setting in manifest["settings"]], ["hotkey"])
            default = manifest["settings"][0]["default"]
            # Local config must be excluded and must not replace the author's default.
            write_json(mod / "config.json", {"hotkey": "F9"})
            check = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
            out = root / "dist"
            built = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            zip_path = out / "BasicRoundtrip-1.0.0.zip"
            with zipfile.ZipFile(zip_path) as archive:
                names = archive.namelist()
                self.assertEqual(names, ["BasicRoundtrip/main.lua", "BasicRoundtrip/mod.json"])
                packed_manifest = json.loads(archive.read("BasicRoundtrip/mod.json"))
                self.assertEqual(packed_manifest["settings"][0]["default"], default)
                self.assertIn("settings", packed_manifest)
                self.assertEqual(packed_manifest["settings"][0]["default"], "F6")
            clean_mods = root / "clean-profile" / "Mods"
            clean_mods.mkdir(parents=True)
            with zipfile.ZipFile(zip_path) as archive:
                archive.extractall(clean_mods)
            self.assertTrue((clean_mods / "BasicRoundtrip" / "mod.json").is_file())
            self.assertFalse((clean_mods / "BasicRoundtrip" / "BasicRoundtrip").exists())
            # The original mod keeps its local state; packaging did not delete/mutate it.
            self.assertEqual(read_json(mod / "config.json"), {"hotkey": "F9"})
            self.assertTrue((mod / "main.lua").is_file())

    def test_language_template_roundtrip_and_lang_json(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "workspace"
            self.assertEqual(setup_workspace(workspace).returncode, 0)
            mod = create_mod(workspace, "LangRoundtrip", "language")
            check = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(check.returncode, 0, check.stdout)
            # malformed lang JSON is an error with line and fix
            (mod / "lang" / "de.json").write_text('{"greeting": "Hallo",\n', encoding="utf-8")
            bad = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(bad.returncode, 1)
            self.assertIn("lang/de.json", bad.stdout)
            self.assertIn("line 2", bad.stdout)
            self.assertIn("observed", bad.stdout)
            self.assertIn("fix:", bad.stdout)
            write_json(mod / "lang" / "de.json", {"greeting": 5})
            warn = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(warn.returncode, 0, warn.stdout)
            self.assertIn("WARNING [LangRoundtrip] lang/de.json: field greeting", warn.stdout)
            self.assertIn("ignored by Mod.lang", warn.stdout)


class ErrorMessageTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(root, "--create-mod", "--mod-name", "Error Brew", "--mod-id", "ErrorBrew",
                                "--author", "Tester", "--template", "drink", "--drink-name", "Error Brew")
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "ErrorBrew"

    def test_bad_id_is_reported_with_fix_and_fixed_from_message(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            manifest = read_json(mod / "mod.json")
            manifest["id"] = "Bad Mod"
            write_json(mod / "mod.json", manifest)
            result = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(result.returncode, 1)
            self.assertIn("ERROR [ErrorBrew] mod.json: field id", result.stdout)
            self.assertIn('observed "Bad Mod"', result.stdout)
            self.assertIn("must equal the folder name", result.stdout)
            self.assertIn('change id to "ErrorBrew"', result.stdout)
            self.assertIn("letters, digits and underscores", result.stdout)
            self.assertIn("fix:", result.stdout)
            # Fix from the message alone.
            manifest["id"] = "ErrorBrew"
            write_json(mod / "mod.json", manifest)
            fixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fixed.returncode, 0, fixed.stdout)

    def test_missing_icon_and_case_sensitive_suggestion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "setup"
            image = root / "bottle.png"
            image.write_bytes(PNG)
            created = setup_workspace(
                workspace, "--create-mod", "--mod-name", "Icon Brew", "--mod-id", "IconBrew",
                "--author", "Tester", "--template", "drink", "--drink-name", "Icon Brew",
                "--drink-art", str(image),
            )
            self.assertEqual(created.returncode, 0, created.stderr)
            mod = workspace / "mods" / "IconBrew"
            self.assertTrue((mod / "art" / "bottle.png").is_file())
            clean = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(clean.returncode, 0, clean.stdout)

            # Missing file: reported with fix.
            (mod / "art" / "bottle.png").unlink()
            missing = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(missing.returncode, 1)
            self.assertIn("ERROR [IconBrew] drinks.json: field drinks[0].icon", missing.stdout)
            self.assertIn('observed "art/bottle.png"', missing.stdout)
            self.assertIn("does not exist in the mod folder", missing.stdout)
            self.assertIn("Add the file", missing.stdout)
            self.assertEqual(missing.stdout.count("drinks[0].icon points to art/bottle.png"), 1)

            # Wrong case: report the real filename and "Match the filename exactly."
            (mod / "art" / "Bottle.png").write_bytes(PNG)
            case = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(case.returncode, 1)
            self.assertIn("field drinks[0].icon", case.stdout)
            self.assertIn('observed "art/bottle.png"', case.stdout)
            self.assertIn(
                "drinks[0].icon points to art/bottle.png; the file is art/Bottle.png. Match the filename exactly.",
                case.stdout,
            )
            # Fix from the message alone: change the path to the reported file.
            drinks = read_json(mod / "drinks.json")
            drinks["drinks"][0]["icon"] = "art/Bottle.png"
            write_json(mod / "drinks.json", drinks)
            fixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fixed.returncode, 0, fixed.stdout)

    def test_missing_manifest_icon_and_nested_layout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "setup"
            self.assertEqual(setup_workspace(workspace).returncode, 0)
            mod = create_mod(workspace, "IconMod", "basic")
            manifest = read_json(mod / "mod.json")
            manifest["icon"] = "icon.png"
            write_json(mod / "mod.json", manifest)
            missing = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(missing.returncode, 1)
            self.assertIn("ERROR [IconMod] mod.json: field icon", missing.stdout)
            self.assertIn('observed "icon.png"', missing.stdout)
            self.assertIn("does not exist in the mod folder", missing.stdout)
            self.assertIn("Add the file", missing.stdout)
            (mod / "icon.png").write_bytes(PNG)
            fixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fixed.returncode, 0, fixed.stdout)

            # Nested ModId/ModId/mod.json is explained with a move fix.
            nested = workspace / "mods" / "NestedMod"
            (nested / "NestedMod").mkdir(parents=True)
            shutil.copyfile(mod / "mod.json", nested / "NestedMod" / "mod.json")
            shutil.copyfile(mod / "main.lua", nested / "NestedMod" / "main.lua")
            # Fix the id to the outer folder so only the layout error remains.
            nested_manifest = read_json(nested / "NestedMod" / "mod.json")
            nested_manifest["id"] = "NestedMod"
            nested_manifest.pop("icon", None)
            write_json(nested / "NestedMod" / "mod.json", nested_manifest)
            layout = run_cli("check-mod", str(nested), "--no-installer")
            self.assertEqual(layout.returncode, 1)
            self.assertIn("ERROR [NestedMod] mod.json", layout.stdout)
            self.assertIn("found NestedMod/mod.json", layout.stdout)
            self.assertIn("move NestedMod/mod.json up one level", layout.stdout)

    def test_malformed_manifest_json_line_column_observed_and_fix(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            path = mod / "mod.json"
            text = path.read_text(encoding="utf-8")
            # Trailing comma before the closing brace.
            broken = text.replace('\n}\n', ',\n}\n')
            path.write_text(broken, encoding="utf-8")
            result = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(result.returncode, 1)
            self.assertIn("ERROR [ErrorBrew] mod.json: line ", result.stdout)
            self.assertIn("column ", result.stdout)
            self.assertIn("observed text", result.stdout)
            self.assertIn("trailing comma", result.stdout)
            self.assertIn("remove the trailing comma", result.stdout)
            self.assertIn("fix:", result.stdout)
            # Fix from the message alone: remove the trailing comma.
            path.write_text(text, encoding="utf-8")
            fixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fixed.returncode, 0, fixed.stdout)

    def test_malformed_content_json_extra_comma_and_missing_colon(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            drinks_path = mod / "drinks.json"
            original = drinks_path.read_text(encoding="utf-8")
            self.assertIn('"alcohol": 5', original)
            drinks_path.write_text(original.replace('"alcohol": 5', '"alcohol": 5,,'), encoding="utf-8")
            extra = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(extra.returncode, 1)
            self.assertIn("ERROR [ErrorBrew] drinks.json: line ", extra.stdout)
            self.assertIn("remove the extra comma", extra.stdout)
            self.assertIn("observed text", extra.stdout)

            drinks_path.write_text(original.replace('"alcohol": 5', '"alcohol" 5'), encoding="utf-8")
            colon = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(colon.returncode, 1)
            self.assertIn("ERROR [ErrorBrew] drinks.json: line ", colon.stdout)
            self.assertIn("Expecting ':' delimiter", colon.stdout)
            self.assertIn("add ':' between the field name and its value", colon.stdout)

            drinks_path.write_text(original, encoding="utf-8")
            fixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fixed.returncode, 0, fixed.stdout)


class ManifestCompatibilityTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(root, "--create-mod", "--mod-name", "Error Brew", "--mod-id", "ErrorBrew",
                                 "--author", "Tester", "--template", "drink", "--drink-name", "Error Brew")
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "ErrorBrew"

    def test_schema_manifest_fields_and_specific_fixes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            cases = [
                (lambda m: m.pop("version"), "field version", "missing", 'add "version": "1.0.0"'),
                (lambda m: m.pop("name"), "field name", "missing", 'set "name" to non-empty'),
                (lambda m: m.pop("format"), "field format", "missing", 'add "format": 1'),
                (lambda m: m.update({"format": 2}), "field format", "observed 2", 'set "format": 1'),
                (lambda m: m.update({"unknownField": 1}), "field unknownField", "observed 1", 'remove "unknownField"'),
                (lambda m: m.update({"homepage": "http://example.com"}),
                 "field homepage", "http://example.com", "https:// URL"),
                (lambda m: m.update({"update": {"url": "http://example.com/x.json"}}),
                 "field update.url", "http://example.com/x.json", "https:// URL"),
                (lambda m: m.update({"update": {"github": "owner", "url": "https://example.com/x.json"}}),
                 'field update.url', 'remove "url"', "exactly one of github or url"),
                (lambda m: m.update({"settings": [{"key": "x", "type": "bool", "default": True},
                                                   {"key": "x", "type": "bool", "default": False}]}),
                 "settings[1].key", 'observed "x"', "unique key"),
                (lambda m: m.update({"settings": [{"key": "x", "type": "choice", "choices": ["a", "a"]}]}),
                 "settings[0].choices[1]", 'observed "a"', "remove the duplicate choice"),
                (lambda m: m.update({"dependencies": ["ErrorBrew"]}),
                 "dependencies[0]", 'observed "ErrorBrew"', "cannot depend on itself"),
                (lambda m: m.update({"api": "^1.4", "apiVersion": "^1.5"}),
                 "field apiVersion", 'observed "^1.5"', "loader rejects disagreeing values"),
                (lambda m: m.update({"api": "^^"}), "field api", 'observed "^^"', "not valid"),
            ]
            for mutate, needle1, needle2, needle3 in cases:
                manifest = json.loads(json.dumps(base))
                mutate(manifest)
                write_json(mod / "mod.json", manifest)
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, f"{needle1}: {result.stdout}")
                self.assertIn("ERROR [ErrorBrew] mod.json", result.stdout)
                self.assertIn(needle1, result.stdout)
                self.assertIn(needle2, result.stdout)
                self.assertIn(needle3, result.stdout)
                self.assertIn("fix:", result.stdout)
            write_json(mod / "mod.json", base)
            self.assertEqual(run_cli("check-mod", str(mod), "--no-installer").returncode, 0)

    def test_loader_only_manifest_rules_empty_fields_and_setting_defaults(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            cases = [
                ({"name": ""}, "name", 'observed ""', "set \"name\" to non-empty"),
                ({"version": ""}, "version", 'observed ""', 'set "version" to non-empty'),
                ({"license": ""}, "license", 'observed ""', "short non-empty license"),
                ({"settings": [{"key": "mode", "type": "choice", "choices": ["a", "b"], "default": "c"}]},
                 "settings[0].default", 'observed "c"', "default to one of: a, b"),
                ({"settings": [{"key": "hotkey", "type": "key", "default": "not a key"}]},
                 "settings[0].default", 'observed "not a key"', "letters, digits and underscores"),
                ({"settings": [{"key": "n", "type": "number", "min": 10, "max": 5}]},
                 "settings[0].min", "observed 10 > max 5", "value <= max"),
                ({"settings": [{"key": "n", "type": "number", "step": 0}]},
                 "settings[0].step", "observed 0", "greater than 0"),
            ]
            for change, field, observed, fix in cases:
                manifest = json.loads(json.dumps(base))
                manifest.update(change)
                write_json(mod / "mod.json", manifest)
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, f"{field}: {result.stdout}")
                self.assertIn("ERROR [ErrorBrew] mod.json: field " + field, result.stdout)
                self.assertIn(observed, result.stdout)
                self.assertIn(fix, result.stdout)
                self.assertIn("fix:", result.stdout)
            # Valid choice/key/number defaults pass.
            good = json.loads(json.dumps(base))
            good["settings"] = [
                {"key": "mode", "type": "choice", "choices": ["a", "b"], "default": "a"},
                {"key": "hotkey", "type": "key", "default": "F6"},
                {"key": "n", "type": "number", "min": 1, "max": 10, "step": 0.5, "default": 2},
            ]
            write_json(mod / "mod.json", good)
            passed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(passed.returncode, 0, passed.stdout)

    def test_known_api_compatibility_and_missing_api_warning(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            incompatible = dict(base, api="^2.0")
            incompatible.pop("apiVersion", None)
            write_json(mod / "mod.json", incompatible)
            result = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(result.returncode, 1)
            self.assertIn("ERROR [ErrorBrew] mod.json: field api", result.stdout)
            self.assertIn('observed "^2.0"', result.stdout)
            self.assertIn("not compatible with the known mod API 1.5.0", result.stdout)
            self.assertIn("Change api to a range that includes 1.5.0", result.stdout)
            self.assertIn('"needs mod API ^2.0, loader has 1.5.0"', result.stdout)

            for good in ("^1.0", "^1.4", "^1.5", "~1.5", ">=1.1 <2", "1.x", "1.5.0", "*"):
                good_manifest = dict(base, api=good)
                good_manifest.pop("apiVersion", None)
                write_json(mod / "mod.json", good_manifest)
                ok = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(ok.returncode, 0, f"{good}: {ok.stdout}")

            missing = dict(base)
            missing.pop("api", None)
            missing.pop("apiVersion", None)
            write_json(mod / "mod.json", missing)
            warning = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(warning.returncode, 0, warning.stdout)
            self.assertIn("WARNING [ErrorBrew] mod.json: field api", warning.stdout)
            self.assertIn('observed missing', warning.stdout)
            self.assertIn('add "api": "^1.4"', warning.stdout)
            self.assertIn("1 warning(s)", warning.stdout)

    def test_optional_dependency_and_game_checks_do_not_block_packaging(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace, mod = self._workspace(tmp)
            manifest = read_json(mod / "mod.json")
            manifest.update({"dependencies": ["SomeLibrary"], "game": "1.0.1"})
            write_json(mod / "mod.json", manifest)
            result = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn("OPTIONAL [ErrorBrew] mod.json: field dependencies[0]", result.stdout)
            self.assertIn('observed "SomeLibrary"', result.stdout)
            self.assertIn("needs an installed game", result.stdout)
            self.assertIn("OPTIONAL [ErrorBrew] mod.json: field game", result.stdout)
            self.assertIn("2 optional check(s) needing the installed game", result.stdout)
            out = root / "dist"
            built = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(built.returncode, 0, built.stdout)
            self.assertTrue((out / "ErrorBrew-1.0.0.zip").is_file())
            self.assertIn("Dependencies: SomeLibrary", built.stdout)
            self.assertIn("Tested game versions: 1.0.1", built.stdout)

            # A locally present dependency is not listed as optional.
            sibling = workspace / "mods" / "SomeLibrary"
            sibling.mkdir()
            write_json(sibling / "mod.json", {
                "format": 1, "id": "SomeLibrary", "name": "Some Library", "version": "1.0.0", "api": "^1.4",
            })
            (sibling / "main.lua").write_text("Mod.log('library')\n", encoding="utf-8")
            local = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(local.returncode, 0, local.stdout)
            self.assertNotIn("field dependencies[0]", local.stdout)
            self.assertIn("field game", local.stdout)

    def test_entry_script_required_and_path_escape(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            (mod / "main.lua").unlink()
            missing = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(missing.returncode, 1)
            self.assertIn("ERROR [ErrorBrew] mod.json: field lua", missing.stdout)
            self.assertIn("does not exist in the mod folder", missing.stdout)
            # Path escapes and absolute paths are unsafe.
            for bad in ("../outside.lua", "/tmp/outside.lua", "C:\\outside.lua", "..\\outside.lua"):
                manifest = dict(base, lua=bad)
                write_json(mod / "mod.json", manifest)
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, bad)
                self.assertIn("ERROR [ErrorBrew] mod.json: field lua", result.stdout)
                self.assertIn("relative file path inside the mod folder", result.stdout)
            # A paks-only mod needs no Lua script.
            paks = dict(base)
            paks.pop("lua", None)
            paks.pop("icon", None)
            write_json(mod / "mod.json", paks)
            (mod / "paks").mkdir()
            for ext in ("pak", "utoc", "ucas"):
                (mod / "paks" / f"Content.{ext}").write_bytes(b"pak")
            ok = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(ok.returncode, 0, ok.stdout)


class ContentTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(root, "--create-mod", "--mod-name", "Content Brew", "--mod-id", "ContentBrew",
                                 "--author", "Tester", "--template", "drink", "--drink-name", "Content Brew")
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "ContentBrew"

    def test_duplicate_content_ids_zero_one_two_three_plus(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            # zero entries is valid
            write_json(mod / "drinks.json", {"drinks": []})
            zero = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(zero.returncode, 0, zero.stdout)
            # one entry is valid
            one = {"drinks": [{"id": 2001, "name": "One", "alcohol": 1}]}
            write_json(mod / "drinks.json", one)
            self.assertEqual(run_cli("check-mod", str(mod), "--no-installer").returncode, 0)
            # two entries with the same id in either order
            for first, second in ((2001, 2001), (2001, 2002)):
                data = {"drinks": [
                    {"id": first, "name": "A", "alcohol": 1},
                    {"id": second, "name": "B", "alcohol": 2},
                ]}
                write_json(mod / "drinks.json", data)
                result = run_cli("check-mod", str(mod), "--no-installer")
                if first == second:
                    self.assertEqual(result.returncode, 1)
                    self.assertIn("ERROR [ContentBrew] drinks.json: field drinks[1].id", result.stdout)
                    self.assertIn("also drinks[0].id", result.stdout)
                    self.assertIn("change drinks[1].id from 2001 to an unused id", result.stdout)
                else:
                    self.assertEqual(result.returncode, 0, result.stdout)
            # three or more entries with duplicates at the start, middle and end
            for indexes in ((0, 1), (1, 2), (0, 2)):
                entries = [
                    {"id": 2001 + index, "name": f"Drink {index}", "alcohol": index}
                    for index in range(3)
                ]
                entries[indexes[1]]["id"] = entries[indexes[0]]["id"]
                write_json(mod / "drinks.json", {"drinks": entries})
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, str(indexes))
                self.assertIn(f"field drinks[{indexes[1]}].id", result.stdout)
                self.assertIn(f"also drinks[{indexes[0]}].id", result.stdout)
                # Fix from the message alone: change the id to the suggested unused id.
                suggested = 2001 + indexes[1]
                while any(entry["id"] == suggested for entry in entries):
                    suggested += 1
                entries[indexes[1]]["id"] = suggested
                write_json(mod / "drinks.json", {"drinks": entries})
                fixed = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(fixed.returncode, 0, fixed.stdout)
            # bare-array form reports the same error
            write_json(mod / "drinks.json", [
                {"id": 2001, "name": "A", "alcohol": 1},
                {"id": 2001, "name": "B", "alcohol": 2},
            ])
            bare = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(bare.returncode, 1)
            self.assertIn("field drinks[1].id", bare.stdout)
            self.assertIn("also drinks[0].id", bare.stdout)

    def test_content_schema_fields_and_specific_fixes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            cases = [
                ({"drinks": [{"id": 999, "name": "Low"}]}, "drinks[0].id", "observed 999", "1000 to 99999"),
                ({"drinks": [{"id": 100000, "name": "High"}]}, "drinks[0].id", "observed 100000", "1000 to 99999"),
                ({"drinks": [{"id": 2001}]}, "drinks[0].name", "observed missing", 'add "name"'),
                ({"drinks": [{"id": 2001, "name": ""}]}, "drinks[0].name", 'observed ""', "non-empty text"),
                ({"drinks": [{"id": 2001, "name": "Bad", "alcohol": 100}]},
                 "drinks[0].alcohol", "observed 100", "integer from -99 to 99"),
                ({"drinks": [{"id": 2001, "name": "Bad", "tp": -1}]}, "drinks[0].tp", "observed -1", "0 to 99"),
                ({"drinks": [{"id": 2001, "name": "Bad", "pool": "nowhere"}]},
                 "drinks[0].pool", 'observed "nowhere"', "start, special, rule, card"),
                ({"drinks": [{"id": 2001, "name": "Bad", "unlockedBySoul": 7, "unlock": True}]},
                 "drinks[0].unlock", "observed true", "omitted or false"),
            ]
            for data, field, observed, fix in cases:
                write_json(mod / "drinks.json", data)
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, f"{field}: {result.stdout}")
                self.assertIn("ERROR [ContentBrew] drinks.json: field " + field, result.stdout)
                self.assertIn(observed, result.stdout)
                self.assertIn(fix, result.stdout)
                self.assertIn("fix:", result.stdout)
            write_json(mod / "drinks.json", {"drinks": [{"id": 2001, "name": "Good", "alcohol": 1}]})
            self.assertEqual(run_cli("check-mod", str(mod), "--no-installer").returncode, 0)

    def test_cards_json_art_paths_and_duplicate_ids(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            data = {"cards": [
                {"id": 2001, "name": "Card One", "icon": "art/Card.png",
                 "ranks": {"1": {"art": "art/rank1.png"}}},
                {"id": 2001, "name": "Card Two", "icons": ["art/icon2.png"],
                 "art": {"background": "art/bg.png", "fallback": "art/fallback.png"}},
            ]}
            write_json(mod / "cards.json", data)
            result = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(result.returncode, 1)
            self.assertIn("ERROR [ContentBrew] cards.json: field cards[1].id", result.stdout)
            self.assertIn("also cards[0].id", result.stdout)
            self.assertIn("ERROR [ContentBrew] cards.json: field cards[0].icon", result.stdout)
            self.assertIn("ERROR [ContentBrew] cards.json: field cards[0].ranks.1.art", result.stdout)
            self.assertIn("ERROR [ContentBrew] cards.json: field cards[1].icons[0]", result.stdout)
            self.assertIn("ERROR [ContentBrew] cards.json: field cards[1].art.background", result.stdout)
            self.assertIn("ERROR [ContentBrew] cards.json: field cards[1].art.fallback", result.stdout)
            art = mod / "art"
            art.mkdir(exist_ok=True)
            for name in ("Card.png", "rank1.png", "icon2.png", "bg.png", "fallback.png"):
                (art / name).write_bytes(PNG)
            data["cards"][1]["id"] = 2002
            write_json(mod / "cards.json", data)
            fixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fixed.returncode, 0, fixed.stdout)
            # Wrong case in a nested card art path.
            data["cards"][0]["icon"] = "art/card.png"
            write_json(mod / "cards.json", data)
            case = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(case.returncode, 1)
            self.assertIn("cards[0].icon points to art/card.png; the file is art/Card.png. Match the filename exactly.",
                          case.stdout)

    def test_sibling_duplicate_content_ids_warn_but_each_mod_still_packs(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "workspace"
            self.assertEqual(setup_workspace(workspace).returncode, 0)
            one = create_mod(workspace, "DrinkOne", "drink", "--drink-name", "One", "--drink-alcohol", "3")
            two = create_mod(workspace, "DrinkTwo", "drink", "--drink-name", "Two", "--drink-alcohol", "4",
                             "--drink-id", "2001")
            # DrinkOne picked 2001; force the same id into DrinkTwo (explicit override).
            write_json(two / "drinks.json", {"drinks": [{"id": 2001, "name": "Two", "alcohol": 4}]})
            result = run_cli("check-mod", str(one), "--no-installer")
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn("WARNING [DrinkOne] drinks.json: field drinks[0].id", result.stdout)
            self.assertIn("also DrinkTwo/drinks.json drinks[0].id", result.stdout)
            self.assertIn('data conflict: drink \'2001\' is also used by DrinkTwo', result.stdout)
            self.assertIn("1 warning(s)", result.stdout)
            out = root / "dist"
            built = run_cli("build-zip", str(one), "--out", str(out), "--no-installer")
            self.assertEqual(built.returncode, 0, built.stdout)
            self.assertTrue((out / "DrinkOne-1.0.0.zip").is_file())

    def test_bad_art_paths_links_and_exclusions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace, mod = self._workspace(tmp)
            # unsafe paths in content
            for bad in ("../outside.png", "/tmp/outside.png", "C:\\outside.png", "art\\..\\outside.png"):
                write_json(mod / "drinks.json", {"drinks": [{"id": 2001, "name": "Bad", "icon": bad}]})
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, bad)
                self.assertIn("ERROR [ContentBrew] drinks.json: field drinks[0].icon", result.stdout)
                self.assertIn("relative file path inside the mod folder", result.stdout)
            write_json(mod / "drinks.json", {"drinks": [{"id": 2001, "name": "Good", "alcohol": 1}]})

            # Exclusions: local state, saves, logs, workspace refs, SDK/reference, ignore, linked outside.
            (mod / "config.json").write_text('{"hotkey": "F9"}\n', encoding="utf-8")
            (mod / "data.json").write_text('{"count": 3}\n', encoding="utf-8")
            (mod / "logs").mkdir()
            (mod / "logs" / "run.log").write_text("log\n", encoding="utf-8")
            (mod / "saves").mkdir()
            (mod / "saves" / "slot.sav").write_bytes(b"save")
            (mod / "reference" / "assets").mkdir(parents=True)
            (mod / "reference" / "assets" / "game.uasset").write_bytes(b"game")
            (mod / ".sdk").mkdir()
            (mod / ".sdk" / "Script.lua").write_text("-- sdk\n", encoding="utf-8")
            (mod / "sdk").mkdir()
            (mod / "sdk" / "local.lua").write_text("-- sdk\n", encoding="utf-8")
            (mod / "snapshot.json").write_text("{}\n", encoding="utf-8")
            (mod / "discovery.sqlite").write_bytes(b"db")
            (mod / "thing.usmap").write_bytes(b"map")
            (mod / ".pandemonium-workspace.json").write_text("{}\n", encoding="utf-8")
            (mod / ".git").mkdir()
            (mod / ".git" / "config").write_text("git\n", encoding="utf-8")
            (mod / "old.zip").write_bytes(b"zip")
            (mod / "SHA256SUMS").write_text("sums\n", encoding="utf-8")
            (mod / ".hidden").write_text("hidden\n", encoding="utf-8")
            (mod / "drop.tmp").write_text("tmp\n", encoding="utf-8")
            (mod / "secret").mkdir()
            (mod / "secret" / "nested.txt").write_text("secret\n", encoding="utf-8")
            (mod / ".pndmignore").write_text("# comment\n*.tmp\nsecret/\n", encoding="utf-8")
            (mod / "keep").mkdir()
            (mod / "keep" / "notes.txt").write_text("keep\n", encoding="utf-8")

            outside = root / "outside.txt"
            outside.write_text("outside\n", encoding="utf-8")
            (mod / "linked-outside.txt").symlink_to(outside)
            inside = mod / "keep" / "inside.txt"
            inside.write_text("inside\n", encoding="utf-8")
            (mod / "linked-inside.txt").symlink_to(inside)
            linked_dir = mod / "linked-dir"
            try:
                linked_dir.symlink_to(mod / "keep", target_is_directory=True)
            except OSError:
                pass

            result = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(result.returncode, 0, result.stdout)
            out = root / "dist"
            built = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            self.assertIn("Archive preview:", built.stdout)
            self.assertIn("Excluded (", built.stdout)
            self.assertIn("linked-outside.txt: linked file points outside the mod folder", built.stdout)
            self.assertIn("config.json: local state", built.stdout)
            self.assertIn("reference: reference exports", built.stdout)
            zip_path = out / "ContentBrew-1.0.0.zip"
            with zipfile.ZipFile(zip_path) as archive:
                names = archive.namelist()
                self.assertEqual(names, sorted(names))
                self.assertTrue(all(name.startswith("ContentBrew/") for name in names))
                self.assertIn("ContentBrew/mod.json", names)
                self.assertIn("ContentBrew/drinks.json", names)
                self.assertIn("ContentBrew/main.lua", names)
                self.assertIn("ContentBrew/keep/notes.txt", names)
                self.assertIn("ContentBrew/linked-inside.txt", names)
                self.assertEqual(archive.read("ContentBrew/linked-inside.txt"), b"inside\n")
                for excluded in (
                    "config.json", "data.json", "logs/run.log", "saves/slot.sav",
                    "reference/assets/game.uasset", ".sdk/Script.lua", "sdk/local.lua",
                    "snapshot.json", "discovery.sqlite", "thing.usmap", ".pandemonium-workspace.json",
                    ".git/config", "old.zip", "SHA256SUMS", ".hidden", "drop.tmp",
                    "secret/nested.txt", ".pndmignore", "linked-outside.txt", "linked-dir",
                ):
                    self.assertNotIn("ContentBrew/" + excluded, names)
            self.assertTrue((mod / "config.json").is_file(), "packaging must not delete local state")
            self.assertTrue((mod / "linked-outside.txt").is_symlink())
            self.assertEqual(outside.read_text(encoding="utf-8"), "outside\n")
            self.assertEqual(mod.joinpath("keep", "notes.txt").read_text(encoding="utf-8"), "keep\n")


class ArchiveCoverageTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(root, "--create-mod", "--mod-name", "Cover Brew", "--mod-id", "CoverBrew",
                                 "--author", "Tester", "--template", "drink", "--drink-name", "Cover Brew")
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "CoverBrew"

    def test_referenced_assets_ignored_or_linked_outside_block_packaging(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace, mod = self._workspace(tmp)
            (mod / "art").mkdir()
            (mod / "art" / "icon.png").write_bytes(PNG)
            write_json(mod / "drinks.json", {"drinks": [
                {"id": 2001, "name": "Cover Brew", "alcohol": 5, "icon": "art/icon.png"}
            ]})
            # .pndmignore dropping a referenced asset must not produce a silently broken ZIP.
            (mod / ".pndmignore").write_text("art/icon.png\n", encoding="utf-8")
            ignored = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(ignored.returncode, 1, ignored.stdout)
            self.assertIn("ERROR [CoverBrew] art/icon.png: field drinks.json field drinks[0].icon", ignored.stdout)
            self.assertIn("excluded from the ZIP (ignored by .pndmignore)", ignored.stdout)
            self.assertIn("Remove that exclusion", ignored.stdout)
            out = root / "dist"
            blocked = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertFalse(out.exists())
            (mod / ".pndmignore").unlink()
            fixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fixed.returncode, 0, fixed.stdout)

            # Replacing the asset with a symlink outside the project blocks too.
            outside = root / "outside.png"
            outside.write_bytes(PNG)
            (mod / "art" / "icon.png").unlink()
            (mod / "art" / "icon.png").symlink_to(outside)
            linked = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(linked.returncode, 1, linked.stdout)
            self.assertIn("the link leads outside the mod folder", linked.stdout)

    def test_ignored_manifest_entry_script_or_content_file_blocks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace, mod = self._workspace(tmp)
            (mod / ".pndmignore").write_text("main.lua\n", encoding="utf-8")
            ignored = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(ignored.returncode, 1, ignored.stdout)
            self.assertIn("ERROR [CoverBrew] main.lua: field mod.json field lua", ignored.stdout)
            self.assertIn("excluded from the ZIP (ignored by .pndmignore)", ignored.stdout)
            (mod / ".pndmignore").write_text("drinks.json\n", encoding="utf-8")
            ignored_content = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(ignored_content.returncode, 1, ignored_content.stdout)
            self.assertIn("ERROR [CoverBrew] drinks.json: field drinks.json", ignored_content.stdout)
            self.assertIn("ignored by .pndmignore", ignored_content.stdout)
            (mod / ".pndmignore").write_text("mod.json\n", encoding="utf-8")
            ignored_manifest = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(ignored_manifest.returncode, 1, ignored_manifest.stdout)
            self.assertIn("ERROR [CoverBrew] mod.json: field mod.json", ignored_manifest.stdout)
            (mod / ".pndmignore").unlink()
            self.assertEqual(run_cli("check-mod", str(mod), "--no-installer").returncode, 0)

    def test_symlinked_content_file_outside_is_not_silently_dropped(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace, mod = self._workspace(tmp)
            outside = root / "drinks.json"
            outside.write_text(json.dumps({"drinks": [{"id": 2001, "name": "Cover Brew", "alcohol": 5}]}),
                               encoding="utf-8")
            (mod / "drinks.json").unlink()
            (mod / "drinks.json").symlink_to(outside)
            result = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(result.returncode, 1, result.stdout)
            self.assertIn("ERROR [CoverBrew] drinks.json: field drinks.json", result.stdout)
            self.assertIn("linked file points outside the mod folder", result.stdout)
            self.assertIn("copy the real file inside the mod folder", result.stdout)

    def test_unsafe_version_and_case_only_main_lua_are_explained(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            manifest = read_json(mod / "mod.json")
            for version in ("1/2", "..", "1.0:bad", "1\\2"):
                bad = dict(manifest, version=version)
                write_json(mod / "mod.json", bad)
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, version)
                self.assertIn("ERROR [CoverBrew] mod.json: field version", result.stdout)
                self.assertIn('safe in a ZIP file name', result.stdout)
                self.assertIn("fix:", result.stdout)
            write_json(mod / "mod.json", dict(manifest, version="1.0.0"))
            (mod / "main.lua").rename(mod / "Main.lua")
            case = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(case.returncode, 1, case.stdout)
            self.assertIn("ERROR [CoverBrew] mod.json: field lua", case.stdout)
            self.assertIn("the file is Main.lua. Match the filename exactly.", case.stdout)
            # Fix from the message alone.
            manifest["lua"] = "Main.lua"
            write_json(mod / "mod.json", manifest)
            fixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fixed.returncode, 0, fixed.stdout)
            # With no lua field, a case-only Main.lua is explained too.
            manifest.pop("lua", None)
            write_json(mod / "mod.json", manifest)
            (mod / "Main.lua").rename(mod / "Main.lua")
            implicit = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(implicit.returncode, 1, implicit.stdout)
            self.assertIn("found Main.lua", implicit.stdout)
            self.assertIn('set "lua": "Main.lua"', implicit.stdout)


class PackagingTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(root, "--create-mod", "--mod-name", "Pack Brew", "--mod-id", "PackBrew",
                                 "--author", "Tester", "--template", "drink", "--drink-name", "Pack Brew")
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "PackBrew"

    def test_blocked_packaging_writes_nothing_and_keeps_existing_files(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace, mod = self._workspace(tmp)
            manifest = read_json(mod / "mod.json")
            manifest["id"] = "Bad Mod"
            write_json(mod / "mod.json", manifest)
            out = root / "fresh-dist"
            blocked = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1)
            self.assertIn("ERROR [PackBrew] mod.json: field id", blocked.stdout)
            self.assertIn("Archive preview:", blocked.stdout)
            self.assertIn("packaging blocked:", blocked.stdout)
            self.assertIn("No ZIP or SHA256SUMS was written.", blocked.stdout)
            self.assertFalse(out.exists(), "blocked packaging must not create the output folder")

            out.mkdir()
            marker = out / "unrelated.txt"
            marker.write_text("keep\n", encoding="utf-8")
            blocked_again = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked_again.returncode, 1)
            self.assertEqual(sorted(path.name for path in out.iterdir()), ["unrelated.txt"])
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep\n")

            # Fix from the message alone and build.
            manifest["id"] = "PackBrew"
            write_json(mod / "mod.json", manifest)
            built = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(built.returncode, 0, built.stdout)
            self.assertTrue((out / "PackBrew-1.0.0.zip").is_file())
            self.assertTrue((out / "SHA256SUMS").is_file())
            self.assertEqual(marker.read_text(encoding="utf-8"), "keep\n")

    def test_json_output_includes_preview_errors_and_build_fields(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace, mod = self._workspace(tmp)
            manifest = read_json(mod / "mod.json")
            manifest["api"] = "^2.0"
            manifest.pop("apiVersion", None)
            write_json(mod / "mod.json", manifest)
            bad = run_cli("build-zip", str(mod), "--out", str(root / "dist"), "--json", "--no-installer")
            self.assertEqual(bad.returncode, 1)
            report = json.loads(bad.stdout)
            self.assertFalse(report["ok"])
            self.assertFalse(report["built"])
            self.assertEqual(report["exit_code"], 1)
            error = report["errors"][0]
            self.assertEqual(error["severity"], "error")
            self.assertEqual(error["mod"], "PackBrew")
            self.assertEqual(error["file"], "mod.json")
            self.assertEqual(error["field"], "api")
            self.assertEqual(error["observed"], '"^2.0"')
            self.assertIn("not compatible with the known mod API 1.5.0", error["fix"])
            self.assertIn("message", error)
            self.assertIn("archive", report)
            self.assertIn("included", report["archive"])
            self.assertEqual(report["archive"]["root"], "PackBrew/")
            self.assertTrue(all(item.startswith("PackBrew/") for item in report["archive"]["included"]))
            self.assertFalse((root / "dist").exists())

            manifest["api"] = "^1.4"
            write_json(mod / "mod.json", manifest)
            out = root / "dist"
            good = run_cli("build-zip", str(mod), "--out", str(out), "--json", "--no-installer")
            self.assertEqual(good.returncode, 0, good.stdout)
            report = json.loads(good.stdout)
            self.assertTrue(report["ok"])
            self.assertTrue(report["built"])
            self.assertEqual(report["exit_code"], 0)
            zip_path = Path(report["zip"])
            sums_path = Path(report["checksums"])
            self.assertTrue(zip_path.is_file())
            self.assertEqual(report["sha256"], hashlib.sha256(zip_path.read_bytes()).hexdigest())
            self.assertEqual(sums_path.read_text(encoding="utf-8"), f"{report['sha256']}  PackBrew-1.0.0.zip\n")
            self.assertFalse(report["release"]["verified_in_game"])
            self.assertEqual(report["release"]["credits"], "Tester")
            self.assertEqual(report["release"]["tested_game_versions"], "")
            self.assertEqual(report["release"]["api"], "^1.4")
            # A second build is deterministic.
            again = run_cli("build-zip", str(mod), "--out", str(root / "dist2"), "--json", "--no-installer")
            self.assertEqual(again.returncode, 0, again.stdout)
            self.assertEqual(json.loads(again.stdout)["sha256"], report["sha256"])


class InstallerAndWorkspaceTests(unittest.TestCase):
    def test_installer_command_and_missing_explicit_path(self) -> None:
        self.assertEqual(check_mod._installer_command(Path("/x/pndm"), "validate", "m")[1:], ["validate", "m"])
        self.assertEqual(
            check_mod._installer_command(Path("/x/PandemoniumInstaller"), "validate", "m")[1:],
            ["pndm", "validate", "m"],
        )
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "workspace"
            self.assertEqual(setup_workspace(workspace).returncode, 0)
            mod = create_mod(workspace, "MissingCli")
            missing = run_cli("check-mod", str(mod), "--pndm", str(root / "nope"), env=clean_env())
            self.assertEqual(missing.returncode, 2)
            self.assertIn("installer CLI not found", missing.stderr)
            self.assertIn("Fix:", missing.stderr)
            self.assertIn("--pndm", missing.stderr)
            both = run_cli("check-mod", str(mod), "--pndm", str(root / "nope"), "--no-installer")
            self.assertEqual(both.returncode, 2)
            self.assertIn("cannot be used together", both.stderr)
            missing_pack = run_cli("build-zip", str(mod), "--out", str(root / "dist"),
                                   "--pndm", str(root / "nope"))
            self.assertEqual(missing_pack.returncode, 2)
            self.assertIn("installer CLI not found", missing_pack.stderr)

    def test_fake_pndm_validate_is_reused_when_present(self) -> None:
        if os.name == "nt":
            self.skipTest("POSIX executable wrapper")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "workspace"
            self.assertEqual(setup_workspace(workspace).returncode, 0)
            mod = create_mod(workspace, "CliMod")
            fake = root / "pndm"
            log = root / "pndm.log"
            fake.write_text(
                "#!/usr/bin/env python3\n"
                "import json, shutil, sys\n"
                "from pathlib import Path\n"
                f"log = Path({str(log)!r})\n"
                "with log.open('a') as handle: handle.write(json.dumps(sys.argv[1:]) + '\\n')\n"
                "if sys.argv[1] == 'validate':\n"
                "    if Path('reject').exists():\n"
                "        print(\"error: 'version' is required\", file=sys.stderr)\n"
                "        raise SystemExit(1)\n"
                "    print('OK', sys.argv[2], '(id CliMod, version 1.0.0)')\n"
                "    raise SystemExit(0)\n"
                "if sys.argv[1] == 'pack':\n"
                "    raise SystemExit(7)\n"
                "raise SystemExit(2)\n",
                encoding="utf-8",
            )
            fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
            ok = run_cli("check-mod", str(mod), "--pndm", str(fake))
            self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
            self.assertIn(f"Installer CLI: {fake}", ok.stdout)
            self.assertIn("pndm validate: OK", ok.stdout)
            calls = [json.loads(line) for line in log.read_text(encoding="utf-8").splitlines()]
            self.assertEqual(calls[-1], ["validate", str(mod.resolve())])

            # Installer rejection is reported with observed value, fix and exit 1.
            rejection = root / "reject"
            rejection.write_text("x", encoding="utf-8")
            # Make the fake see the reject marker relative to its cwd.
            fake.write_text(
                fake.read_text(encoding="utf-8").replace(
                    "if Path('reject').exists():", f"if Path({str(rejection)!r}).exists():"
                ),
                encoding="utf-8",
            )
            rejected = run_cli("check-mod", str(mod), "--pndm", str(fake))
            self.assertEqual(rejected.returncode, 1, rejected.stdout)
            self.assertIn("pndm validate: rejected", rejected.stdout)
            self.assertIn("observed error: 'version' is required", rejected.stdout)
            self.assertIn("fix:", rejected.stdout)

            # Pack failure from the installer blocks with a clear message and no outputs.
            rejection.unlink()
            out = root / "dist"
            failed_pack = run_cli("build-zip", str(mod), "--out", str(out), "--pndm", str(fake))
            self.assertEqual(failed_pack.returncode, 1, failed_pack.stdout)
            self.assertIn("packaging failed: pndm pack exited 7", failed_pack.stdout)
            self.assertFalse((out / "CliMod-1.0.0.zip").exists())

    def test_workspace_wrappers_work_from_another_directory_and_show_help(self) -> None:
        if os.name == "nt":
            self.skipTest("POSIX wrapper")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "workspace"
            self.assertEqual(setup_workspace(workspace).returncode, 0)
            mod = create_mod(workspace, "WrapperMod")
            for name in ("check-mod.sh", "build-zip.sh", "check-mod.bat", "build-zip.bat"):
                self.assertTrue((workspace / name).is_file(), name)
            for name in ("check_mod.py", "modpack.py", "create_mod.py"):
                self.assertTrue((workspace / ".pandemonium" / name).is_file(), name)
            self.assertTrue(os.access(workspace / "check-mod.sh", os.X_OK))
            self.assertTrue(os.access(workspace / "build-zip.sh", os.X_OK))
            readme = (workspace / "README.md").read_text(encoding="utf-8")
            self.assertIn("./check-mod.sh mods/<id>", readme)
            self.assertIn("./build-zip.sh mods/<id>", readme)
            self.assertIn("pndm validate", readme)
            self.assertIn("--pndm /path/to/PandemoniumInstaller", readme)
            self.assertIn("cannot prove live behaviour", readme)

            check = subprocess.run(
                [str(workspace / "check-mod.sh"), "mods/WrapperMod", "--no-installer"],
                cwd=root, text=True, capture_output=True, timeout=60, env=clean_env(),
            )
            self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
            self.assertIn("OK for WrapperMod", check.stdout)
            out = root / "dist"
            build = subprocess.run(
                [str(workspace / "build-zip.sh"), "mods/WrapperMod", "--no-installer", "--out", str(out)],
                cwd=root, text=True, capture_output=True, timeout=60, env=clean_env(),
            )
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            self.assertTrue((out / "WrapperMod-1.0.0.zip").is_file())
            help_result = subprocess.run(
                [str(workspace / "check-mod.sh"), "--help"],
                cwd=root, text=True, capture_output=True, timeout=60, env=clean_env(),
            )
            self.assertEqual(help_result.returncode, 0, help_result.stderr)
            self.assertIn("Check mod runs static checks only", help_result.stdout)
            self.assertIn("Exit status: 0 = no errors", help_result.stdout)

            # The workspace stays portable after moving and clearing the tools path.
            moved = root / "Moved Workspace"
            workspace.rename(moved)
            (moved / ".pandemonium-workspace.json").write_text('{"moddersTools":"missing"}', encoding="utf-8")
            moved_check = subprocess.run(
                [str(moved / "check-mod.sh"), "mods/WrapperMod", "--no-installer"],
                cwd=root, text=True, capture_output=True, timeout=60, env=clean_env(),
            )
            self.assertEqual(moved_check.returncode, 0, moved_check.stdout + moved_check.stderr)
            self.assertIn("OK for WrapperMod", moved_check.stdout)

    def test_help_and_usage_errors(self) -> None:
        for command in ("check-mod", "build-zip"):
            help_result = run_cli(command, "--help")
            self.assertEqual(help_result.returncode, 0, help_result.stderr)
            self.assertIn("static checks only", help_result.stdout)
            self.assertIn("never launches the game or executes mod Lua", help_result.stdout)
            self.assertIn("pndm pack", help_result.stdout)
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            workspace = root / "workspace"
            self.assertEqual(setup_workspace(workspace).returncode, 0)
            ambiguous = run_cli("check-mod", "--workspace", str(workspace), "--no-installer")
            self.assertEqual(ambiguous.returncode, 2)
            self.assertIn("no mod specified", ambiguous.stderr)
            create_mod(workspace, "OneMod")
            create_mod(workspace, "TwoMod")
            several = run_cli("check-mod", "--workspace", str(workspace), "--no-installer")
            self.assertEqual(several.returncode, 2)
            self.assertIn("has several mods", several.stderr)
            self.assertIn("mods/OneMod", several.stderr)
            # One mod left => default resolves it.
            shutil.rmtree(workspace / "mods" / "TwoMod")
            only = run_cli("check-mod", "--workspace", str(workspace), "--no-installer")
            self.assertEqual(only.returncode, 0, only.stdout)
            self.assertIn("OK for OneMod", only.stdout)
            json_usage = run_cli("check-mod", "--workspace", str(workspace), "--no-installer", "--json")
            self.assertEqual(json_usage.returncode, 0, json_usage.stdout)
            self.assertEqual(json.loads(json_usage.stdout)["mod"], "OneMod")
            missing_mod = run_cli("build-zip", str(root / "does-not-exist"), "--out", str(root / "dist"),
                                  "--no-installer")
            self.assertEqual(missing_mod.returncode, 1)
            self.assertIn("not a folder", missing_mod.stdout)
            self.assertFalse((root / "dist").exists())


def make_fake_pndm(directory: Path, *, name: str = "pndm", marker: Path) -> Path:
    if os.name == "nt":
        raise unittest.SkipTest("POSIX executable wrapper")
    directory.mkdir(parents=True, exist_ok=True)
    script = directory / name
    script.write_text(
        "#!/usr/bin/env python3\n"
        "import json, os, sys, zipfile\n"
        "from pathlib import Path\n"
        f"marker = Path({str(marker)!r})\n"
        "with marker.open('a', encoding='utf-8') as handle:\n"
        "    handle.write(json.dumps({'argv': sys.argv[1:], 'cwd': os.getcwd(), 'mode': os.environ.get('FAKE_PNDM_MODE', 'good')}) + '\\n')\n"
        "args = sys.argv[1:]\n"
        "if args and args[0] != 'pndm': pass\n"
        "if args and args[0] == 'pndm': args = args[1:]\n"
        "if not args: raise SystemExit(2)\n"
        "if args[0] == 'validate':\n"
        "    if os.environ.get('FAKE_PNDM_MODE') == 'reject':\n"
        "        print(\"error: 'version' is required\", file=sys.stderr); raise SystemExit(1)\n"
        "    print('OK', args[1], '(id Fake, version 1.0.0)'); raise SystemExit(0)\n"
        "if args[0] != 'pack':\n"
        "    raise SystemExit(2)\n"
        "mod = Path(args[1]); out = Path(args[args.index('--out') + 1])\n"
        "manifest = json.loads((mod / 'mod.json').read_text(encoding='utf-8'))\n"
        "mod_id, version = manifest['id'], manifest['version']\n"
        "names = []\n"
        "for base, dirs, files in os.walk(mod):\n"
        "    dirs.sort(); files.sort()\n"
        "    for file in files:\n"
        "        path = Path(base) / file\n"
        "        names.append(path.relative_to(mod).as_posix())\n"
        "mode = os.environ.get('FAKE_PNDM_MODE', 'good')\n"
        "if mode == 'missing-entry' and 'main.lua' in names: names.remove('main.lua')\n"
        "out.mkdir(parents=True, exist_ok=True)\n"
        "zip_path = out / f'{mod_id}-{version}.zip'\n"
        "with zipfile.ZipFile(zip_path, 'w', compression=zipfile.ZIP_STORED) as archive:\n"
        "    for name in sorted(names):\n"
        "        data = (mod / name).read_bytes()\n"
        "        if mode == 'altered' and name == 'mod.json': data += b' '\n"
        "        info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))\n"
        "        info.compress_type = zipfile.ZIP_STORED; info.external_attr = 0; info.flag_bits = 0x800\n"
        "        archive.writestr(info, data)\n"
        "import hashlib\n"
        "(out / 'SHA256SUMS').write_text(hashlib.sha256(zip_path.read_bytes()).hexdigest() + '  ' + zip_path.name + '\\n', encoding='utf-8')\n"
        "if mode == 'fail-after-write': raise SystemExit(7)\n"
        "print('Packed', len(names), 'file(s) into', zip_path)\n",
        encoding="utf-8",
    )
    script.chmod(script.stat().st_mode | stat.S_IEXEC)
    return script


def rewrite_flat_zip(path: Path, mutate) -> None:
    with zipfile.ZipFile(path) as archive:
        files = {name: archive.read(name) for name in archive.namelist()}
    mutate(files)
    with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_STORED) as archive:
        for name in sorted(files):
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_STORED
            info.external_attr = 0
            info.flag_bits = 0x800
            archive.writestr(info, files[name])
    sums = path.parent / "SHA256SUMS"
    sums.write_text(f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n", encoding="utf-8")


class StrictJsonAndSettingTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(root, "--create-mod", "--mod-name", "Strict Brew", "--mod-id", "StrictBrew",
                                 "--author", "Tester", "--template", "drink", "--drink-name", "Strict Brew")
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "StrictBrew"

    def test_strict_json_rejects_nonfinite_constants_and_overflow_numbers(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            manifest_path = mod / "mod.json"
            drinks_path = mod / "drinks.json"
            original_manifest = manifest_path.read_text(encoding="utf-8")
            original_drinks = drinks_path.read_text(encoding="utf-8")
            huge_integer = "9" * 400
            cases = [
                (manifest_path, original_manifest, '"format": 1', '"format": NaN', "NaN", "constant", "replace NaN/Infinity/-Infinity"),
                (manifest_path, original_manifest, '"format": 1', '"format": Infinity', "Infinity", "constant", "replace NaN/Infinity/-Infinity"),
                (drinks_path, original_drinks, '"alcohol": 5', '"alcohol": -Infinity', "-Infinity", "constant", "replace NaN/Infinity/-Infinity"),
                (manifest_path, original_manifest, '"format": 1', '"format": 1e999', "1e999", "number", "finite number"),
                (drinks_path, original_drinks, '"alcohol": 5', '"alcohol": 1e309', "1e309", "number", "finite number"),
                (manifest_path, original_manifest, '"format": 1', f'"format": {huge_integer}', huge_integer[:20], "number", "finite number"),
            ]
            for path, original, old, new, token, kind, fix in cases:
                self.assertIn(old, original)
                path.write_text(original.replace(old, new, 1), encoding="utf-8")
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, f"{token}: {result.stdout}")
                rel = path.name
                self.assertRegex(result.stdout, rf"ERROR \[StrictBrew\] {re.escape(rel)}: line \d+, column \d+")
                self.assertIn(kind + " ", result.stdout)
                self.assertIn(token, result.stdout)
                self.assertIn("not valid strict JSON", result.stdout)
                self.assertIn("fix:", result.stdout)
                self.assertIn(fix, result.stdout)
                path.write_text(original, encoding="utf-8")
                cleaned = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(cleaned.returncode, 0, cleaned.stdout)
            # JSON report keeps the specific fields.
            manifest_path.write_text(original_manifest.replace('"format": 1', '"format": NaN', 1), encoding="utf-8")
            report = run_cli("check-mod", str(mod), "--json", "--no-installer")
            self.assertEqual(report.returncode, 1)
            data = json.loads(report.stdout)
            error = data["errors"][0]
            self.assertEqual(error["file"], "mod.json")
            self.assertIsInstance(error["line"], int)
            self.assertIsInstance(error["column"], int)
            self.assertIn("NaN", error["observed"])
            self.assertIn("not valid strict JSON", error["observed"])
            self.assertIn("strict JSON", error["fix"])
            self.assertIn("finite JSON number", error["fix"])
            manifest_path.write_text(original_manifest, encoding="utf-8")
            # The same words inside JSON strings are ordinary text, not constants.
            manifest = json.loads(original_manifest)
            manifest["description"] = "NaN Infinity -Infinity 1e999 are text here"
            write_json(mod / "mod.json", manifest)
            text_ok = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(text_ok.returncode, 0, text_ok.stdout)
            # A NaN inside a description string in drinks.json is also ordinary text.
            drinks = json.loads(original_drinks)
            drinks["drinks"][0]["description"] = "NaN Infinity -Infinity"
            write_json(mod / "drinks.json", drinks)
            self.assertEqual(run_cli("check-mod", str(mod), "--no-installer").returncode, 0)
            manifest_path.write_text(original_manifest, encoding="utf-8")
            drinks_path.write_text(original_drinks, encoding="utf-8")

    def test_setting_string_defaults_follow_real_loader_limits(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            # implicit max is 256: exactly 256 passes, 257 fails.
            for length, ok in ((256, True), (257, False)):
                manifest = json.loads(json.dumps(base))
                manifest["settings"] = [{"key": "s", "type": "string", "default": "x" * length}]
                write_json(mod / "mod.json", manifest)
                result = run_cli("check-mod", str(mod), "--no-installer")
                if ok:
                    self.assertEqual(result.returncode, 0, result.stdout)
                else:
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertIn("ERROR [StrictBrew] mod.json: field settings[0].default", result.stdout)
                    self.assertIn("257 UTF-8 bytes (max 256", result.stdout)
                    self.assertIn("loader default max", result.stdout)
                    self.assertIn("shorten settings[0].default to 256 UTF-8 bytes or fewer", result.stdout)
                    self.assertIn("maxLength", result.stdout)
            # The real loader counts UTF-8 bytes (Lua #), not Unicode code points.
            for length, ok in ((128, True), (129, False)):
                manifest = json.loads(json.dumps(base))
                manifest["settings"] = [{"key": "s", "type": "string", "default": "é" * length}]
                write_json(mod / "mod.json", manifest)
                result = run_cli("check-mod", str(mod), "--no-installer")
                if ok:
                    self.assertEqual(result.returncode, 0, result.stdout)
                else:
                    self.assertEqual(result.returncode, 1, result.stdout)
                    self.assertIn("258 UTF-8 bytes (max 256", result.stdout)
            # explicit maxLength wins: 10 rejects 11; 300 accepts 257; missing default is fine.
            cases = [
                ({"maxLength": 10, "default": "x" * 10}, 0, None),
                ({"maxLength": 10, "default": "x" * 11}, 1, "11 UTF-8 bytes (max 10)"),
                ({"maxLength": 300, "default": "x" * 257}, 0, None),
                ({}, 0, None),
            ]
            for extra, expected, detail in cases:
                manifest = json.loads(json.dumps(base))
                manifest["settings"] = [{"key": "s", "type": "string", **extra}]
                write_json(mod / "mod.json", manifest)
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, expected, f"{extra}: {result.stdout}")
                if detail is not None:
                    self.assertIn(detail, result.stdout)
                    self.assertIn("raise settings[0].maxLength", result.stdout)
            # Fix from the message alone: shorten the default to maxLength.
            manifest = json.loads(json.dumps(base))
            manifest["settings"] = [{"key": "s", "type": "string", "maxLength": 10, "default": "x" * 11}]
            write_json(mod / "mod.json", manifest)
            bad = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(bad.returncode, 1)
            manifest["settings"][0]["default"] = "x" * 10
            write_json(mod / "mod.json", manifest)
            self.assertEqual(run_cli("check-mod", str(mod), "--no-installer").returncode, 0)

    def test_setting_number_limits_and_loader_default_coercion(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            # Defaults outside min/max or off-step are coerced by the real loader, not rejected.
            manifest = json.loads(json.dumps(base))
            manifest["settings"] = [
                {"key": "n", "type": "number", "min": 1, "max": 10, "step": 0.5, "default": 100},
                {"key": "b", "type": "bool"},
                {"key": "c", "type": "choice", "choices": ["a", "b"]},
            ]
            write_json(mod / "mod.json", manifest)
            ok = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(ok.returncode, 0, ok.stdout)
            cases = [
                ({"key": "n", "type": "number", "min": "1"}, "settings[0].min", "finite JSON number"),
                ({"key": "n", "type": "number", "max": 10, "default": True}, "settings[0].default", "finite JSON number"),
                ({"key": "n", "type": "number", "step": 0}, "settings[0].step", "greater than 0"),
                ({"key": "n", "type": "number", "min": 10, "max": 5}, "settings[0].min", "value <= max"),
            ]
            for setting, field, needle in cases:
                manifest = json.loads(json.dumps(base))
                manifest["settings"] = [setting]
                write_json(mod / "mod.json", manifest)
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, f"{setting}: {result.stdout}")
                self.assertIn("field " + field, result.stdout)
                self.assertIn(needle, result.stdout)
                self.assertIn("fix:", result.stdout)
            # NaN in min is caught by strict JSON with line/column/observed.
            text = json.dumps({**base, "settings": [{"key": "n", "type": "number", "min": 1}]}, indent=2)
            (mod / "mod.json").write_text(text.replace('"min": 1', '"min": NaN'), encoding="utf-8")
            strict = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(strict.returncode, 1, strict.stdout)
            self.assertIn("constant", strict.stdout)
            self.assertIn("NaN", strict.stdout)
            self.assertIn("line ", strict.stdout)


class NormalizedIdTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(root, "--create-mod", "--mod-name", "Normalized Brew", "--mod-id", "NormalizedBrew",
                                 "--author", "Tester", "--template", "drink", "--drink-name", "Normalized Brew")
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "NormalizedBrew"

    def test_decimal_and_exponent_ids_duplicate_and_bool_is_not_an_id(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            workspace, mod = self._workspace(tmp)
            for entries, duplicate_index in (
                ([{"id": 2001, "name": "A"}, {"id": 2001.0, "name": "B"}], 1),
                ([{"id": 2.001e3, "name": "A"}, {"id": 2001, "name": "B"}], 1),
                ([{"id": 2001, "name": "A"}, {"id": 2002, "name": "B"}, {"id": 2.0010e3, "name": "C"}], 2),
            ):
                write_json(mod / "drinks.json", {"drinks": entries})
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, result.stdout)
                self.assertIn("ERROR [NormalizedBrew] drinks.json: field drinks[%d].id" % duplicate_index, result.stdout)
                self.assertIn("also drinks[0].id", result.stdout)
                self.assertIn("change drinks[%d].id from 2001" % duplicate_index, result.stdout)
            # bool is rejected as an id type and never counted as a duplicate of 1.
            write_json(mod / "drinks.json", {"drinks": [{"id": True, "name": "A"}, {"id": 1, "name": "B"}]})
            boolean = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(boolean.returncode, 1, boolean.stdout)
            self.assertIn("field drinks[0].id", boolean.stdout)
            self.assertIn("observed true", boolean.stdout)
            self.assertNotIn("also drinks[0].id", boolean.stdout)
            # fractional id is not integral.
            write_json(mod / "drinks.json", {"drinks": [{"id": 2001.5, "name": "A"}]})
            fractional = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fractional.returncode, 1, fractional.stdout)
            self.assertIn("field drinks[0].id", fractional.stdout)
            self.assertIn("1000 to 99999", fractional.stdout)
            # cards use the same integral normalization.
            write_json(mod / "drinks.json", {"drinks": [{"id": 2001, "name": "A"}]})
            write_json(mod / "cards.json", {"cards": [{"id": 2002.0, "name": "A"}, {"id": 2.002e3, "name": "B"}]})
            cards = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(cards.returncode, 1, cards.stdout)
            self.assertIn("ERROR [NormalizedBrew] cards.json: field cards[1].id", cards.stdout)
            self.assertIn("also cards[0].id", cards.stdout)
            # same number in drinks.json and cards.json is allowed (different loader claim kinds).
            write_json(mod / "cards.json", {"cards": [{"id": 2001, "name": "Card"}]})
            write_json(mod / "drinks.json", {"drinks": [{"id": 2001, "name": "Drink"}]})
            mixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(mixed.returncode, 0, mixed.stdout)
            # fix duplicate from the message alone.
            write_json(mod / "drinks.json", {"drinks": [{"id": 2001, "name": "A"}, {"id": 2001.0, "name": "B"}]})
            bad = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(bad.returncode, 1)
            match = re.search(r"change drinks\[1\]\.id from 2001 to an unused id such as (\d+)", bad.stdout)
            self.assertIsNotNone(match, bad.stdout)
            write_json(mod / "drinks.json", {"drinks": [{"id": 2001, "name": "A"}, {"id": int(match.group(1)), "name": "B"}]})
            fixed = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(fixed.returncode, 0, fixed.stdout)

    def test_decimal_ids_detect_sibling_conflicts_in_drinks_and_cards(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "setup"
            self.assertEqual(setup_workspace(root).returncode, 0)
            one = create_mod(root, "IdOne", "drink", "--drink-name", "One", "--drink-id", "2001")
            two = create_mod(root, "IdTwo", "drink", "--drink-name", "Two", "--drink-id", "2002")
            write_json(two / "drinks.json", {"drinks": [{"id": 2.001e3, "name": "Two"}]})
            result = run_cli("check-mod", str(one), "--no-installer")
            self.assertEqual(result.returncode, 0, result.stdout)
            self.assertIn("WARNING [IdOne] drinks.json: field drinks[0].id", result.stdout)
            self.assertIn("also IdTwo/drinks.json drinks[0].id", result.stdout)
            write_json(one / "cards.json", {"cards": [{"id": 2001, "name": "Card"}]})
            write_json(two / "cards.json", {"cards": [{"id": 2001.0, "name": "Card"}]})
            cards = run_cli("check-mod", str(one), "--no-installer")
            self.assertEqual(cards.returncode, 0, cards.stdout)
            self.assertIn("WARNING [IdOne] cards.json: field cards[0].id", cards.stdout)
            self.assertIn("also IdTwo/cards.json cards[0].id", cards.stdout)


class PakTripleTests(unittest.TestCase):
    def _content_mod(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        self.assertEqual(setup_workspace(root).returncode, 0)
        mod = create_mod(root, "PakOnly", "basic")
        manifest = read_json(mod / "mod.json")
        manifest.pop("lua", None)
        manifest.pop("settings", None)
        write_json(mod / "mod.json", manifest)
        (mod / "main.lua").unlink()
        (mod / "paks").mkdir()
        for ext in ("pak", "utoc", "ucas"):
            (mod / "paks" / f"Content.{ext}").write_bytes(b"pak-member-" + ext.encode())
        return root, mod

    def test_complete_pak_triple_without_lua_is_valid_and_packed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._content_mod(tmp)
            checked = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(checked.returncode, 0, checked.stdout)
            out = root / "dist"
            built = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            zip_path = out / "PakOnly-1.0.0.zip"
            with zipfile.ZipFile(zip_path) as archive:
                names = archive.namelist()
                for ext in ("pak", "utoc", "ucas"):
                    self.assertIn(f"PakOnly/paks/Content.{ext}", names)
                    self.assertEqual(archive.read(f"PakOnly/paks/Content.{ext}"), b"pak-member-" + ext.encode())
            clean_mods = root / "clean-Mods"
            clean_mods.mkdir()
            with zipfile.ZipFile(zip_path) as archive:
                archive.extractall(clean_mods)
            self.assertTrue((clean_mods / "PakOnly" / "mod.json").is_file())
            self.assertTrue((clean_mods / "PakOnly" / "paks" / "Content.ucas").is_file())

    def test_incomplete_or_non_regular_pak_triple_is_reported_and_blocks(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._content_mod(tmp)
            (mod / "paks" / "Content.ucas").unlink()
            missing = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(missing.returncode, 1, missing.stdout)
            self.assertIn("ERROR [PakOnly] paks/Content.pak: field paks", missing.stdout)
            self.assertIn("missing .ucas", missing.stdout)
            self.assertIn("complete matching regular-file triples", missing.stdout)
            out = root / "dist"
            blocked = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertFalse(out.exists())
            # Manifest-only mod with paks: true and a stray incomplete member still blocks.
            manifest = read_json(mod / "mod.json")
            manifest["paks"] = True
            write_json(mod / "mod.json", manifest)
            no_triple = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(no_triple.returncode, 1, no_triple.stdout)
            self.assertIn('field paks: observed "paks": true but no complete pak triple was found', no_triple.stdout)
            self.assertIn('add a complete paks/<Name>.pak', no_triple.stdout)
            self.assertIn("field lua", no_triple.stdout)
            # Complete it and a symlink member is rejected as non-regular.
            (mod / "paks" / "Content.ucas").write_bytes(b"ucas")
            if hasattr(os, "symlink"):
                (mod / "paks" / "Content.ucas").unlink()
                (mod / "paks" / "Content.ucas").symlink_to(mod / "paks" / "Content.pak")
                link = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(link.returncode, 1, link.stdout)
                self.assertIn("paks/Content.ucas", link.stdout)
                self.assertIn("symlink or not a regular file", link.stdout)
                (mod / "paks" / "Content.ucas").unlink()
                (mod / "paks" / "Content.ucas").write_bytes(b"ucas")
            # Excluding a needed pak member from the archive blocks packaging.
            (mod / ".pndmignore").write_text("paks/*.ucas\n", encoding="utf-8")
            excluded = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(excluded.returncode, 1, excluded.stdout)
            self.assertIn("ERROR [PakOnly] paks/Content.ucas", excluded.stdout)
            self.assertIn("excluded from the ZIP (ignored by .pndmignore)", excluded.stdout)
            self.assertIn("Remove that exclusion", excluded.stdout)
            blocked = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertFalse(out.exists())
            (mod / ".pndmignore").unlink()
            self.assertEqual(run_cli("check-mod", str(mod), "--no-installer").returncode, 0)

    def test_manifest_only_mod_is_rejected_and_no_zip_is_written(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "setup"
            self.assertEqual(setup_workspace(root).returncode, 0)
            mod = create_mod(root, "ManifestOnly", "basic")
            (mod / "main.lua").unlink()
            manifest = read_json(mod / "mod.json")
            manifest.pop("lua", None)
            manifest.pop("settings", None)
            write_json(mod / "mod.json", manifest)
            checked = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(checked.returncode, 1, checked.stdout)
            self.assertIn("ERROR [ManifestOnly] mod.json: field lua", checked.stdout)
            self.assertIn("no main.lua and no complete pak triple", checked.stdout)
            out = root / "dist"
            blocked = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertFalse(out.exists())


class ArchiveSafetyAndBackendTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(root, "--create-mod", "--mod-name", "Safe Brew", "--mod-id", "SafeBrew",
                                 "--author", "Tester", "--template", "drink", "--drink-name", "Safe Brew")
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "SafeBrew"

    def test_unsafe_or_nonportable_entry_paths_block_before_both_backends(self) -> None:
        if os.name == "nt":
            self.skipTest("names with backslash/colon/control characters need POSIX")
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            marker = root / "pndm-calls.jsonl"
            fake = make_fake_pndm(root / "tools", marker=marker)
            unsafe = [
                "bad\\name.txt",
                "colon:name.txt",
                "CON",
                "trail. ",
                "line\nbreak.txt",
                "star*.txt",
                "a" * 238 + ".txt",
            ]
            for name in unsafe:
                (mod / name).write_text("x\n", encoding="utf-8")
            checked = run_cli("check-mod", str(mod), "--pndm", str(fake))
            self.assertEqual(checked.returncode, 1, checked.stdout)
            for name in ("bad\\name.txt", "colon:name.txt", "CON", "trail. ", "star*.txt"):
                self.assertIn(name, checked.stdout)
            self.assertIn("contains a backslash", checked.stdout)
            self.assertIn("contains ':'", checked.stdout)
            self.assertIn("contains a control character", checked.stdout)
            self.assertIn("uses reserved Windows device name 'CON'", checked.stdout)
            self.assertIn("ending with a space or dot", checked.stdout)
            self.assertIn("portable limit 240", checked.stdout)
            self.assertIn("Rename it to a portable relative entry", checked.stdout)
            self.assertIn("fix:", checked.stdout)
            out = root / "dist"
            blocked = run_cli("build-zip", str(mod), "--out", str(out), "--pndm", str(fake))
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertIn("unsafe/nonportable archive entry path", blocked.stdout)
            self.assertFalse(out.exists())
            calls = [json.loads(line)["argv"] for line in marker.read_text(encoding="utf-8").splitlines()] if marker.exists() else []
            self.assertFalse(any(call and call[0] == "pack" for call in calls),
                             f"unsafe paths must be rejected before the pack backend is invoked: {calls}")
            # Remove the unsafe names; the rooted entry SafeBrew/<name> is allowed at
            # 240 UTF-8 bytes exactly and rejected at 241 bytes.
            for name in unsafe:
                (mod / name).unlink()
            rooted_limit = 240 - len(b"SafeBrew/")
            boundary_ok = mod / ("b" * (rooted_limit - 4) + ".txt")
            self.assertEqual(len(b"SafeBrew/" + boundary_ok.name.encode()), 240)
            boundary_ok.write_text("ok\n", encoding="utf-8")
            ok = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(ok.returncode, 0, ok.stdout)
            boundary_ok.unlink()
            boundary_bad = mod / ("b" * (rooted_limit - 3) + ".txt")
            self.assertEqual(len(b"SafeBrew/" + boundary_bad.name.encode()), 241)
            boundary_bad.write_text("too long\n", encoding="utf-8")
            bad = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(bad.returncode, 1, bad.stdout)
            self.assertIn("portable limit 240", bad.stdout)
            boundary_bad.unlink()

    def test_size_and_file_count_limits_are_enforced_before_reading(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            issues: list[check_mod.Issue] = []
            check_mod._validate_archive_sizes([(f"f{index}", 0) for index in range(65535)], issues, "SafeBrew")
            self.assertFalse(any(issue.severity == "error" for issue in issues))
            issues = []
            check_mod._validate_archive_sizes([(f"f{index}", 0) for index in range(65536)], issues, "SafeBrew")
            self.assertTrue(any("65536 files" in issue.observed and "65535" in issue.observed for issue in issues))
            # Sparse oversized single file blocks using stat only.
            big = mod / "big.bin"
            with big.open("wb") as handle:
                handle.truncate(0x100000000)
            checked = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(checked.returncode, 1, checked.stdout)
            self.assertIn("ERROR [SafeBrew] big.bin: observed 4294967296 bytes", checked.stdout)
            self.assertIn("below 4 GiB", checked.stdout)
            out = root / "dist"
            blocked = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertFalse(out.exists())
            big.unlink()
            # Two sparse 3 GiB files exceed the combined 4 GiB limit.
            for name in ("part1.bin", "part2.bin"):
                with (mod / name).open("wb") as handle:
                    handle.truncate(3 * 1024 * 1024 * 1024)
            total = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(total.returncode, 1, total.stdout)
            self.assertIn("ERROR [SafeBrew] (archive)", total.stdout)
            self.assertIn("uncompressed bytes in", total.stdout)
            self.assertIn("4 GiB", total.stdout)
            for name in ("part1.bin", "part2.bin"):
                (mod / name).unlink()
            self.assertEqual(run_cli("check-mod", str(mod), "--no-installer").returncode, 0)

    def test_backends_are_verified_against_staged_preview_and_adapted_root(self) -> None:
        if os.name == "nt":
            self.skipTest("POSIX fake executable wrapper")
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            marker = root / "pndm-calls.jsonl"
            fake = make_fake_pndm(root / "tools", marker=marker)
            bundled_out = root / "bundled-dist"
            fake_out = root / "fake-dist"
            bundled = run_cli("build-zip", str(mod), "--out", str(bundled_out), "--no-installer")
            self.assertEqual(bundled.returncode, 0, bundled.stdout + bundled.stderr)
            faked = run_cli("build-zip", str(mod), "--out", str(fake_out), "--pndm", str(fake))
            self.assertEqual(faked.returncode, 0, faked.stdout + faked.stderr)
            self.assertIn(f"Installer CLI: {fake}", faked.stdout)
            self.assertIn("pndm validate: OK", faked.stdout)
            # Both paths publish identical rooted ZIP bytes and recomputed checksums.
            bzip = bundled_out / "SafeBrew-1.0.0.zip"
            fzip = fake_out / "SafeBrew-1.0.0.zip"
            self.assertEqual(bzip.read_bytes(), fzip.read_bytes())
            for out in (bundled_out, fake_out):
                payload = (out / "SafeBrew-1.0.0.zip").read_bytes()
                self.assertEqual(
                    (out / "SHA256SUMS").read_text(encoding="utf-8"),
                    f"{hashlib.sha256(payload).hexdigest()}  SafeBrew-1.0.0.zip\n",
                )
            with zipfile.ZipFile(bzip) as archive:
                names = archive.namelist()
                self.assertTrue(all(name.startswith("SafeBrew/") for name in names))
                self.assertIn("SafeBrew/mod.json", names)
                self.assertEqual(archive.read("SafeBrew/mod.json"), (mod / "mod.json").read_bytes())
                self.assertEqual(archive.read("SafeBrew/main.lua"), (mod / "main.lua").read_bytes())
                self.assertEqual(archive.read("SafeBrew/drinks.json"), (mod / "drinks.json").read_bytes())
            # Direct extraction into clean Mods/ yields exactly ModId/mod.json.
            clean_mods = root / "clean-Mods"
            clean_mods.mkdir()
            with zipfile.ZipFile(fzip) as archive:
                archive.extractall(clean_mods)
            self.assertEqual(sorted(path.name for path in clean_mods.iterdir()), ["SafeBrew"])
            self.assertTrue((clean_mods / "SafeBrew" / "mod.json").is_file())
            self.assertFalse((clean_mods / "SafeBrew" / "SafeBrew").exists())
            self.assertEqual((clean_mods / "SafeBrew" / "main.lua").read_bytes(), (mod / "main.lua").read_bytes())
            # No staging directories leak into the output folder or its parent.
            self.assertFalse(any(path.name.startswith(".pndm-pack-") for path in root.iterdir()))
            calls = [json.loads(line)["argv"] for line in marker.read_text(encoding="utf-8").splitlines()]
            self.assertTrue(any(call and call[0] == "pack" and "--out" in call for call in calls), calls)
            self.assertTrue(any("validate" in call for call in calls), calls)

    def test_bad_backend_artifacts_fail_and_preserve_prior_good_outputs(self) -> None:
        if os.name == "nt":
            self.skipTest("POSIX fake executable wrapper")
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            marker = root / "pndm-calls.jsonl"
            fake = make_fake_pndm(root / "tools", marker=marker)
            out = root / "dist"
            good = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(good.returncode, 0, good.stdout)
            unrelated = out / "unrelated.txt"
            unrelated.write_text("keep\n", encoding="utf-8")
            good_zip = (out / "SafeBrew-1.0.0.zip").read_bytes()
            good_sums = (out / "SHA256SUMS").read_bytes()
            for mode, needle in (
                ("altered", "bytes differ from the staged preview"),
                ("missing-entry", "entries differ from the staged preview"),
                ("fail-after-write", "pndm pack exited 7"),
            ):
                env = {**clean_env(), "FAKE_PNDM_MODE": mode}
                result = run_cli("build-zip", str(mod), "--out", str(out), "--pndm", str(fake), env=env)
                self.assertEqual(result.returncode, 1, f"{mode}: {result.stdout}")
                self.assertIn("packaging failed:", result.stdout)
                if mode != "fail-after-write":
                    self.assertIn(needle, result.stdout)
                    self.assertIn("no output was published", result.stdout)
                self.assertEqual((out / "SafeBrew-1.0.0.zip").read_bytes(), good_zip, mode)
                self.assertEqual((out / "SHA256SUMS").read_bytes(), good_sums, mode)
                self.assertEqual(unrelated.read_text(encoding="utf-8"), "keep\n")
                self.assertEqual(sorted(path.name for path in out.iterdir()),
                                 ["SHA256SUMS", "SafeBrew-1.0.0.zip", "unrelated.txt"])
            # A fresh output folder is not created when a backend artifact fails.
            fresh = root / "fresh-dist"
            env = {**clean_env(), "FAKE_PNDM_MODE": "altered"}
            failed = run_cli("build-zip", str(mod), "--out", str(fresh), "--pndm", str(fake), env=env)
            self.assertEqual(failed.returncode, 1, failed.stdout)
            self.assertFalse(fresh.exists())
            self.assertFalse(any(path.name.startswith(".pndm-pack-") for path in root.iterdir()))
            # The bundled backend is also verified against staged preview bytes (not just names/checksum).
            result = check_mod.check_mod(mod, discover_installer=False)
            self.assertTrue(result.ok)
            original = check_mod.modpack.pack_mod
            def altered_pack(stage, out_dir):
                zip_path, sums_path, count = original(stage, out_dir)
                def mutate(files):
                    name = next(name for name in files if name.endswith("mod.json"))
                    files[name] += b" "
                rewrite_flat_zip(zip_path, mutate)
                return zip_path, sums_path, count
            from unittest import mock
            with mock.patch.object(check_mod.modpack, "pack_mod", side_effect=altered_pack):
                built, zip_path, sums_path, message = check_mod.build_zip(
                    result, out_dir=out, discover_installer=False
                )
            self.assertFalse(built)
            self.assertIn("bytes differ from the staged preview", message)
            self.assertIn("no output was published", message)
            self.assertEqual((out / "SafeBrew-1.0.0.zip").read_bytes(), good_zip)
            self.assertEqual((out / "SHA256SUMS").read_bytes(), good_sums)
            self.assertEqual(unrelated.read_text(encoding="utf-8"), "keep\n")


    def test_publish_rollback_restores_prior_files_on_replace_failure(self) -> None:
        from unittest import mock
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            out = root / "dist"
            out.mkdir()
            old_zip = out / "SafeBrew-1.0.0.zip"
            old_sums = out / "SHA256SUMS"
            old_zip.write_bytes(b"old-zip")
            old_sums.write_bytes(b"old-sums")
            stage_root = root / "stage"
            stage_root.mkdir()
            new_zip = stage_root / "new.zip"
            new_sums = stage_root / "new.sums"
            new_zip.write_bytes(b"new-zip")
            new_sums.write_bytes(b"new-sums")
            real_replace = os.replace
            calls = {"count": 0}
            def flaky_replace(source, target):
                calls["count"] += 1
                if calls["count"] == 2:
                    raise OSError("simulated second publication failure")
                return real_replace(source, target)
            with mock.patch.object(check_mod.os, "replace", side_effect=flaky_replace):
                published, problem = check_mod._publish_outputs(
                    out,
                    [(old_zip, new_zip), (old_sums, new_sums)],
                    stage_root,
                )
            self.assertFalse(published)
            self.assertIn("simulated second publication failure", problem)
            self.assertEqual(old_zip.read_bytes(), b"old-zip")
            self.assertEqual(old_sums.read_bytes(), b"old-sums")


class DefensiveInstallerDiscoveryTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(root, "--create-mod", "--mod-name", "Discover Brew", "--mod-id", "DiscoverBrew",
                                 "--author", "Tester", "--template", "drink", "--drink-name", "Discover Brew")
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "DiscoverBrew"

    def test_project_workspace_and_cwd_binaries_are_never_run_automatically(self) -> None:
        if os.name == "nt":
            self.skipTest("POSIX fake executable wrapper")
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            workspace = root
            marker = root / "implicit-calls.jsonl"
            # Fake binaries in the workspace root, .pandemonium/, project/mod folder, and cwd.
            for directory in (workspace, workspace / ".pandemonium", mod, root / "cwd"):
                make_fake_pndm(directory, name="PandemoniumInstaller", marker=marker)
                make_fake_pndm(directory, name="pndm", marker=marker)
            (workspace / ".pandemonium-workspace.json").write_text(
                json.dumps({"format": 1, "moddersTools": str(workspace), "repository": str(workspace)}),
                encoding="utf-8",
            )
            env = {**clean_env(), "PATH": os.pathsep.join([
                "", ".", str(workspace), str(workspace / ".pandemonium"), str(mod),
                str(root / "cwd"), clean_env().get("PATH", ""),
            ])}
            for cwd in (workspace, root / "cwd", root):
                result = run_cli("check-mod", str(mod), cwd=cwd, env=env)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("Installer CLI: not found", result.stdout)
                self.assertIn("Bundled checker/packer used instead", result.stdout)
                self.assertIn("Project, workspace and current-folder binaries are never run automatically", result.stdout)
            out = root / "dist"
            built = run_cli("build-zip", str(mod), "--out", str(out), cwd=workspace, env=env)
            self.assertEqual(built.returncode, 0, built.stdout)
            self.assertIn("Installer CLI: not found", built.stdout)
            self.assertFalse(marker.exists(), "project/workspace/cwd installer binaries must not execute")

    def test_trusted_path_env_and_explicit_opt_in_execute(self) -> None:
        if os.name == "nt":
            self.skipTest("POSIX fake executable wrapper")
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            tool_dir = Path(tmp) / "trusted-bin"
            path_marker = root / "path-calls.jsonl"
            make_fake_pndm(tool_dir, name="pndm", marker=path_marker)
            env = {**clean_env(), "PATH": str(tool_dir) + os.pathsep + os.environ.get("PATH", "")}
            on_path = run_cli("check-mod", str(mod), env=env)
            self.assertEqual(on_path.returncode, 0, on_path.stdout + on_path.stderr)
            self.assertIn("pndm validate: OK", on_path.stdout)
            built = run_cli("build-zip", str(mod), "--out", str(root / "path-dist"), env=env)
            self.assertEqual(built.returncode, 0, built.stdout + built.stderr)
            self.assertIn("pndm validate: OK", built.stdout)
            calls = [(json.loads(line)["argv"], json.loads(line)["mode"]) for line in path_marker.read_text(encoding="utf-8").splitlines()]
            self.assertTrue(any("validate" in argv for argv, _ in calls))
            self.assertTrue(any("pack" in argv for argv, _ in calls))
            self.assertTrue((root / "path-dist" / "DiscoverBrew-1.0.0.zip").is_file())

            env_marker = root / "env-calls.jsonl"
            env_tool = make_fake_pndm(root / "env-bin", name="PandemoniumInstaller", marker=env_marker)
            env = {**clean_env(), "PANDEMONIUM_PNDM": str(env_tool), "PATH": os.environ.get("PATH", "")}
            by_env = run_cli("check-mod", str(mod), env=env)
            self.assertEqual(by_env.returncode, 0, by_env.stdout + by_env.stderr)
            self.assertIn("pndm validate: OK", by_env.stdout)
            self.assertIn("Installer CLI: " + str(env_tool), by_env.stdout)
            self.assertTrue(env_marker.is_file())

            # Env pointing to a missing path is an error with a specific fix, not silent fallback.
            missing_env = {**clean_env(), "PANDEMONIUM_PNDM": str(root / "missing-pndm")}
            missing = run_cli("check-mod", str(mod), env=missing_env)
            self.assertEqual(missing.returncode, 1, missing.stdout)
            self.assertIn("PANDEMONIUM_PNDM points to missing installer CLI", missing.stdout)
            self.assertIn("fix:", missing.stdout)
            # A directory on PATH without the binary is not used; an invalid explicit dir is usage exit 2.
            bad_dir = run_cli("check-mod", str(mod), "--pndm", str(root / "empty-dir"), env=clean_env())
            self.assertEqual(bad_dir.returncode, 2)
            self.assertIn("installer CLI not found", bad_dir.stderr)
            (root / "empty-dir").mkdir()
            no_binary = run_cli("check-mod", str(mod), "--pndm", str(root / "empty-dir"), env=clean_env())
            self.assertEqual(no_binary.returncode, 2)
            self.assertIn("no pndm/PandemoniumInstaller executable", no_binary.stderr)




class ReviewFixTests(unittest.TestCase):
    def _workspace(self, tmp: str) -> tuple[Path, Path]:
        root = Path(tmp) / "setup"
        result = setup_workspace(
            root, "--create-mod", "--mod-name", "Review Brew", "--mod-id", "ReviewBrew",
            "--author", "Tester", "--template", "drink", "--drink-name", "Review Brew",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        return root, root / "mods" / "ReviewBrew"

    def _write_manifest(self, mod: Path, manifest: dict) -> None:
        write_json(mod / "mod.json", manifest)

    def test_malformed_game_version_blocks_distinct_from_optional_check(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            _root, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            bad_values = ["", "1..2", "1.", "x1.2", "1.2.3beta", "1.2.3.4", "V1.2.3", "1.2.3 beta"]
            for value in bad_values:
                self._write_manifest(mod, dict(base, game=value))
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, f"{value!r}: {result.stdout}")
                self.assertIn("ERROR [ReviewBrew] mod.json: field game", result.stdout)
                self.assertIn(f"observed {json.dumps(value)}", result.stdout)
                self.assertIn("game version such as", result.stdout)
                self.assertIn("fix:", result.stdout)
                self.assertNotIn("OPTIONAL [ReviewBrew] mod.json: field game", result.stdout)
            for value in ("1", "1.2", "0.0.1", "v1.2.3", " 1.2.3 ", "1.2.3-beta+meta", "1.2-beta"):
                self._write_manifest(mod, dict(base, game=value))
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 0, f"{value!r}: {result.stdout}")
                self.assertIn("OPTIONAL [ReviewBrew] mod.json: field game", result.stdout)
            # A malformed game version blocks Build ZIP rather than only being optional.
            self._write_manifest(mod, dict(base, game="1..2"))
            out = Path(tmp) / "dist"
            blocked = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertIn("field game", blocked.stdout)
            self.assertFalse(out.exists())

    def test_empty_choices_and_update_asset_parent_reference_block(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            self._write_manifest(mod, dict(base, settings=[
                {"key": "mode", "type": "choice", "choices": []},
            ]))
            empty = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(empty.returncode, 1, empty.stdout)
            self.assertIn("ERROR [ReviewBrew] mod.json: field settings[0].choices", empty.stdout)
            self.assertIn("observed []", empty.stdout)
            self.assertIn("at least one choice string", empty.stdout)
            self.assertIn("empty choices list", empty.stdout)
            out = root / "dist"
            blocked = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertFalse(out.exists())

            for asset in ("..", "a..b"):
                self._write_manifest(mod, dict(base, update={"github": "owner/repo", "asset": asset}))
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, f"{asset!r}: {result.stdout}")
                self.assertIn("ERROR [ReviewBrew] mod.json: field update.asset", result.stdout)
                self.assertIn(f"observed {json.dumps(asset)}", result.stdout)
                self.assertIn("contains '..'", result.stdout)
                self.assertIn("parent references", result.stdout)
            for asset in ("ReviewBrew-*.zip", "a.b.zip"):
                self._write_manifest(mod, dict(base, update={"github": "owner/repo", "asset": asset}))
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 0, f"{asset!r}: {result.stdout}")

    def test_urls_validate_hosts_without_rejecting_at_in_path_or_query(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            _root, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            bad_urls = [
                "https://", "https:///x", "https://?x", "https://#x",
                "https://user@example.com", "https://example.com@evil",
                "https://exa mple.com/path", "http://example.com",
            ]
            good_urls = [
                "https://example.com", "https://example.com/a@b",
                "https://example.com/x?u=a@b", "https://example.com:8080/path?q=@x",
                "https://example.com/x#frag@ment",
            ]
            for field in ("homepage", "issues"):
                for url in bad_urls:
                    self._write_manifest(mod, dict(base, **{field: url}))
                    result = run_cli("check-mod", str(mod), "--no-installer")
                    self.assertEqual(result.returncode, 1, f"{field} {url!r}: {result.stdout}")
                    self.assertIn(f"ERROR [ReviewBrew] mod.json: field {field}", result.stdout)
                    self.assertIn(f"observed {json.dumps(url)}", result.stdout)
                    self.assertIn("host", result.stdout)
                    self.assertIn("loader rejects", result.stdout)
                for url in good_urls:
                    self._write_manifest(mod, dict(base, **{field: url}))
                    result = run_cli("check-mod", str(mod), "--no-installer")
                    self.assertEqual(result.returncode, 0, f"{field} {url!r}: {result.stdout}")
            for url in bad_urls:
                self._write_manifest(mod, dict(base, update={"url": url}))
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 1, f"update.url {url!r}: {result.stdout}")
                self.assertIn("ERROR [ReviewBrew] mod.json: field update.url", result.stdout)
                self.assertIn("host", result.stdout)
                self.assertIn("loader rejects", result.stdout)
            for url in good_urls:
                self._write_manifest(mod, dict(base, update={"url": url}))
                result = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(result.returncode, 0, f"update.url {url!r}: {result.stdout}")

    def test_required_schemas_missing_or_malformed_block_check_and_pack(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            write_json(mod / "cards.json", {"cards": [{"id": 2101, "name": "Card Brew"}]})
            schemas = root / "schemas"
            shutil.copytree(ROOT / "api", schemas)
            original = {path.name: path.read_text(encoding="utf-8") for path in schemas.glob("*.json")}
            out = root / "dist"
            for name, observed_part in (
                ("cards.schema.json", "shipped schema file missing"),
                ("drinks.schema.json", "shipped schema file missing"),
                ("mod.schema.json", "shipped schema file missing"),
            ):
                path = schemas / name
                path.unlink()
                result = run_cli("check-mod", str(mod), "--no-installer", "--schemas", str(schemas))
                self.assertEqual(result.returncode, 1, f"missing {name}: {result.stdout}")
                self.assertIn(f"ERROR [ReviewBrew] api/{name}", result.stdout)
                self.assertIn(observed_part, result.stdout)
                self.assertIn("not skipped silently", result.stdout)
                blocked = run_cli(
                    "build-zip", str(mod), "--out", str(out), "--no-installer", "--schemas", str(schemas)
                )
                self.assertEqual(blocked.returncode, 1, f"missing {name}: {blocked.stdout}")
                self.assertFalse(out.exists())
                path.write_text(original[name], encoding="utf-8")
            for name, replacement, needle in (
                ("cards.schema.json", "{bad", "malformed JSON"),
                ("cards.schema.json", "[]", "expected a JSON object"),
                ("drinks.schema.json", "{bad", "malformed JSON"),
                ("mod.schema.json", "{bad", "malformed JSON"),
                ("mod.schema.json", "null", "expected a JSON object"),
            ):
                path = schemas / name
                path.write_text(replacement, encoding="utf-8")
                result = run_cli("check-mod", str(mod), "--no-installer", "--schemas", str(schemas))
                self.assertEqual(result.returncode, 1, f"{name} {replacement}: {result.stdout}")
                self.assertIn(f"ERROR [ReviewBrew] api/{name}", result.stdout)
                self.assertIn(needle, result.stdout)
                blocked = run_cli(
                    "build-zip", str(mod), "--out", str(out), "--no-installer", "--schemas", str(schemas)
                )
                self.assertEqual(blocked.returncode, 1, f"{name} {replacement}: {blocked.stdout}")
                self.assertFalse(out.exists())
                path.write_text(original[name], encoding="utf-8")
            ok = run_cli("check-mod", str(mod), "--no-installer", "--schemas", str(schemas))
            self.assertEqual(ok.returncode, 0, ok.stdout)
            # An empty explicit --schemas folder is not silently replaced by the checkout copy.
            empty_dir = root / "empty-schemas"
            empty_dir.mkdir()
            missing_explicit = run_cli(
                "check-mod", str(mod), "--no-installer", "--schemas", str(empty_dir)
            )
            self.assertEqual(missing_explicit.returncode, 1, missing_explicit.stdout)
            self.assertIn("ERROR [ReviewBrew] api/mod.schema.json", missing_explicit.stdout)
            self.assertIn("shipped schema file missing", missing_explicit.stdout)

    def test_final_rooted_zip_entries_and_output_basename_portability(self) -> None:
        if os.name == "nt":
            self.skipTest("reserved/control-character file names need POSIX")
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            base = read_json(mod / "mod.json")
            out = root / "dist"

            # A reserved Windows device ModId blocks even though the relative names look safe.
            reserved = mod.parent / "CON"
            mod.rename(reserved)
            self._write_manifest(reserved, dict(base, id="CON"))
            checked = run_cli("check-mod", str(reserved), "--no-installer")
            self.assertEqual(checked.returncode, 1, checked.stdout)
            self.assertIn("ERROR [CON] CON/", checked.stdout)
            self.assertIn("reserved Windows device name 'CON'", checked.stdout)
            self.assertIn("rename the mod folder/id", checked.stdout)
            blocked = run_cli("build-zip", str(reserved), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertFalse(out.exists())
            flat_zip = modpack._zip_bytes({"mod.json": Path(__file__)},)
            with self.assertRaisesRegex(modpack.PackError, "reserved Windows device name"):
                modpack.with_root(flat_zip, "CON")
            reserved.rename(mod)

            # The 240-byte limit applies to the final rooted entry <ModId>/<path>.
            long_id = "A" * 230
            long_mod = mod.parent / long_id
            mod.rename(long_mod)
            self._write_manifest(long_mod, dict(base, id=long_id))
            (long_mod / ("b" * 20 + ".txt")).write_text("long\n", encoding="utf-8")
            checked = run_cli("check-mod", str(long_mod), "--no-installer")
            self.assertEqual(checked.returncode, 1, checked.stdout)
            self.assertIn("ERROR [", checked.stdout)
            self.assertIn("portable limit 240", checked.stdout)
            self.assertIn("every rooted ZIP entry", checked.stdout)
            blocked = run_cli("build-zip", str(long_mod), "--out", str(out), "--no-installer")
            self.assertEqual(blocked.returncode, 1, blocked.stdout)
            self.assertFalse(out.exists())
            flat = modpack._zip_bytes({"mod.json": long_mod / "mod.json", ("b" * 20 + ".txt"): long_mod / ("b" * 20 + ".txt")})
            with self.assertRaisesRegex(modpack.PackError, "portable limit 240"):
                modpack.with_root(flat, long_id)
            long_mod.rename(mod)

            # Output basename control characters and portability reject nonportable versions
            # without imposing semver on ordinary text versions.
            for version in ("1.0\n", "1.0\t", "1.0\x01", "x" * 240):
                self._write_manifest(mod, dict(base, version=version))
                checked = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(checked.returncode, 1, f"{version!r}: {checked.stdout}")
                self.assertIn("ERROR [ReviewBrew] mod.json: field version", checked.stdout)
                self.assertIn("safe in a ZIP file name", checked.stdout)
                blocked = run_cli("build-zip", str(mod), "--out", str(out), "--no-installer")
                self.assertEqual(blocked.returncode, 1, blocked.stdout)
                self.assertFalse(out.exists())
            for version in ("1.0.", "build 7", "v2 custom"):
                self._write_manifest(mod, dict(base, version=version))
                checked = run_cli("check-mod", str(mod), "--no-installer")
                self.assertEqual(checked.returncode, 0, f"{version!r}: {checked.stdout}")
                built = run_cli(
                    "build-zip", str(mod), "--out", str(root / ("dist-" + re.sub(r"[^A-Za-z0-9]", "_", version))),
                    "--no-installer",
                )
                self.assertEqual(built.returncode, 0, f"{version!r}: {built.stdout}")

    def test_mods_case_siblings_and_local_dependency(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            old_mods = mod.parent
            mods = old_mods.parent / "Mods"
            old_mods.rename(mods)
            mod = mods / "ReviewBrew"
            sibling = mods / "OtherBrew"
            sibling.mkdir()
            write_json(sibling / "mod.json", {
                "format": 1, "id": "OtherBrew", "name": "Other Brew", "version": "1.0.0", "api": "^1.5",
            })
            (sibling / "main.lua").write_text("Mod.log('other')\n", encoding="utf-8")
            drinks = read_json(mod / "drinks.json")
            write_json(sibling / "drinks.json", drinks)
            manifest = read_json(mod / "mod.json")
            manifest["dependencies"] = ["OtherBrew"]
            self._write_manifest(mod, manifest)
            checked = run_cli("check-mod", str(mod), "--no-installer")
            self.assertEqual(checked.returncode, 0, checked.stdout)
            self.assertIn("WARNING [ReviewBrew] drinks.json: field drinks[0].id", checked.stdout)
            self.assertIn("also OtherBrew/drinks.json drinks[0].id", checked.stdout)
            self.assertNotIn("OPTIONAL [ReviewBrew] mod.json: field dependencies[0]", checked.stdout)

    def test_path_discovery_uses_only_trusted_absolute_entries_and_skips_aliases(self) -> None:
        from unittest import mock
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ws = root / "workspace"
            mod = ws / "mods" / "PathMod"
            mod.mkdir(parents=True)
            cwd = root / "cwd"
            cwd.mkdir()
            name = "pndm.exe" if os.name == "nt" else "pndm"
            for directory in (cwd / "relative-bin", ws, ws / ".pandemonium", mod, cwd):
                directory.mkdir(parents=True, exist_ok=True)
                fake = directory / name
                fake.write_text("# fake\n", encoding="utf-8")
                if os.name != "nt":
                    fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
            trusted = root / "trusted-bin"
            trusted.mkdir()
            real = trusted / name
            real.write_text("# fake\n", encoding="utf-8")
            if os.name != "nt":
                real.chmod(real.stat().st_mode | stat.S_IEXEC)
            old_cwd = Path.cwd()
            os.chdir(cwd)
            try:
                path_value = os.pathsep.join([
                    "", ".", "relative-bin", str(cwd), str(ws), str(ws / ".pandemonium"),
                    str(mod), str(trusted),
                ])
                with mock.patch.dict(os.environ, {"PATH": path_value}, clear=False):
                    found = check_mod._trusted_path_installers(workspace=ws, mod_dir=mod)
                    self.assertIsNotNone(found)
                    self.assertEqual(found.resolve(), real.resolve())
                    # Without the trusted entry, none of the excluded/relative entries are used.
                    excluded_path = os.pathsep.join([
                        "", ".", "relative-bin", str(cwd), str(ws), str(ws / ".pandemonium"), str(mod),
                    ])
                    with mock.patch.dict(os.environ, {"PATH": excluded_path}, clear=False):
                        self.assertIsNone(check_mod._trusted_path_installers(workspace=ws, mod_dir=mod))
                    if os.name != "nt":
                        try:
                            alias_dir = root / "alias-bin"
                            alias_dir.mkdir()
                            (alias_dir / name).symlink_to(ws / name)
                            dir_link = root / "workspace-link"
                            dir_link.symlink_to(ws, target_is_directory=True)
                        except (OSError, NotImplementedError):
                            pass
                        else:
                            alias_path = os.pathsep.join([
                                str(alias_dir), str(dir_link), str(trusted),
                            ])
                            with mock.patch.dict(os.environ, {"PATH": alias_path}, clear=False):
                                found = check_mod._trusted_path_installers(workspace=ws, mod_dir=mod)
                                self.assertIsNotNone(found)
                                self.assertEqual(found.resolve(), real.resolve())
                            only_alias = os.pathsep.join([str(alias_dir), str(dir_link)])
                            with mock.patch.dict(os.environ, {"PATH": only_alias}, clear=False):
                                self.assertIsNone(check_mod._trusted_path_installers(workspace=ws, mod_dir=mod))
            finally:
                os.chdir(old_cwd)

    def test_explicit_opt_in_still_runs_inside_workspace(self) -> None:
        if os.name == "nt":
            self.skipTest("POSIX fake executable wrapper")
        with tempfile.TemporaryDirectory() as tmp:
            root, mod = self._workspace(tmp)
            marker = root / "explicit-calls.jsonl"
            inner = mod / "tools"
            fake = make_fake_pndm(inner, marker=marker)
            explicit = run_cli("check-mod", str(mod), "--pndm", str(fake))
            self.assertEqual(explicit.returncode, 0, explicit.stdout + explicit.stderr)
            self.assertIn("pndm validate: OK", explicit.stdout)
            self.assertTrue(marker.is_file())
            marker.unlink()
            env_tool = make_fake_pndm(mod / "env-tools", marker=marker)
            env = {**clean_env(), "PANDEMONIUM_PNDM": str(env_tool)}
            # An absolute trusted PATH path still excludes the workspace, but the trusted env
            # opt-in is explicit and preserved.
            by_env = run_cli("check-mod", str(mod), env=env)
            self.assertEqual(by_env.returncode, 0, by_env.stdout + by_env.stderr)
            self.assertIn("pndm validate: OK", by_env.stdout)
            self.assertTrue(marker.is_file())


if __name__ == "__main__":
    unittest.main()
