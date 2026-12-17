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
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
CLI = ROOT / "modders-tools" / "cli.py"
MOD_SCHEMA = ROOT / "api" / "mod.schema.json"

sys.path.insert(0, str(ROOT / "modders-tools" / "workspace"))
sys.path.insert(0, str(ROOT / "modders-tools" / "assets"))

import create_mod  # noqa: E402
import pak_extract  # noqa: E402
import setup_workspace as setup_module  # noqa: E402
import ue_convert  # noqa: E402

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


class PortableWorkspaceTests(unittest.TestCase):
    @unittest.skipIf(os.name == "nt", "POSIX launcher")
    def test_create_from_outside_moved_workspace(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            result = setup_workspace(root / "original")
            self.assertEqual(result.returncode, 0, result.stderr)
            workspace = (root / "original").rename(root / "My Workspace")
            (workspace / ".pandemonium-workspace.json").write_text('{"moddersTools":"missing"}')
            subprocess.run([workspace / "create-mod.sh", "--yes", "--id", "Greeting"],
                           cwd=root, check=True, capture_output=True, timeout=15)
            manifest = json.loads((workspace / "mods/Greeting/mod.json").read_text())
            starter = json.loads((ROOT / "examples/MyMod/mod.json").read_text())
            self.assertEqual(manifest["api"], starter["api"])
            self.assertNotIn("game", manifest)
            self.assertFalse((root / "mods").exists())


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


class SetupPackageTests(unittest.TestCase):
    def test_missing_packages_are_reported(self) -> None:
        def find_spec(name: str):
            return None if name in {"numpy", "PIL"} else object()

        with mock.patch.object(setup_module.importlib.util, "find_spec", side_effect=find_spec):
            self.assertEqual(setup_module.missing_python_packages(), ["numpy", "Pillow"])

    def test_non_interactive_install_invokes_pip(self) -> None:
        completed = mock.Mock(returncode=0)
        with mock.patch.object(
            setup_module, "missing_python_packages", side_effect=[["numpy", "Pillow"], []]
        ), mock.patch.object(setup_module.subprocess, "run", return_value=completed) as run, \
                redirect_stdout(StringIO()), redirect_stderr(StringIO()):
            self.assertTrue(setup_module.ensure_python_packages(yes=True, timeout=5))
        command = run.call_args.args[0]
        self.assertEqual(command[:4], [sys.executable, "-m", "pip", "install"])
        self.assertIn("numpy", command)
        self.assertIn("Pillow", command)

    def test_declined_install_continues_with_note(self) -> None:
        output = StringIO()
        with mock.patch.object(setup_module, "missing_python_packages", return_value=["numpy"]), \
                mock.patch.object(setup_module, "_confirm", return_value=False), \
                mock.patch.object(setup_module.subprocess, "run") as run, \
                redirect_stdout(output), redirect_stderr(StringIO()):
            self.assertFalse(setup_module.ensure_python_packages(yes=False, timeout=5))
        run.assert_not_called()
        self.assertIn("raw .uasset", output.getvalue())

    def test_failed_pip_does_not_raise(self) -> None:
        output = StringIO()
        with mock.patch.object(
            setup_module, "missing_python_packages", side_effect=[["numpy"], ["numpy"]]
        ), mock.patch.object(setup_module.subprocess, "run", side_effect=OSError("no pip")), \
                redirect_stdout(output), redirect_stderr(StringIO()):
            self.assertFalse(setup_module.ensure_python_packages(yes=True, timeout=5))
        self.assertIn("continuing without numpy", output.getvalue())


class UeConvertDependencyTests(unittest.TestCase):
    def test_missing_both_packages_is_reported_with_pip_hint(self) -> None:
        with mock.patch.object(ue_convert, "np", None), \
                mock.patch.object(ue_convert.importlib.util, "find_spec", return_value=None):
            self.assertEqual(ue_convert.missing_dependencies(), ["numpy", "Pillow"])
            note = ue_convert.conversion_dependency_note()
        self.assertIsNotNone(note)
        self.assertIn("numpy, Pillow", note)
        self.assertIn("pip install numpy Pillow", note)
        self.assertIn("kept raw", note)

    def test_texture_decode_raises_missing_dependency(self) -> None:
        with mock.patch.object(ue_convert, "np", None), \
                mock.patch.object(ue_convert, "_pillow", return_value=object()):
            with self.assertRaises(ue_convert.MissingDependency):
                ue_convert._decode_slice("PF_G8", 1, 1, b"\x00")

    def test_process_asset_keeps_textures_raw_without_numpy(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stem = str(Path(tmp) / "tex")
            (Path(tmp) / "tex.uasset").write_bytes(b"raw")
            asset = mock.Mock()
            asset.primary.return_value = {"cname": "Texture2D"}
            with mock.patch.object(ue_convert, "Asset", return_value=asset), \
                    mock.patch.object(
                        ue_convert, "parse_texture",
                        return_value={"w": 1, "h": 1, "slices": 1, "fmt": "PF_G8", "data": b"\x00"},
                    ), \
                    mock.patch.object(
                        ue_convert, "texture_to_image",
                        side_effect=ue_convert.MissingDependency("numpy"),
                    ):
                cls, status, info, err = ue_convert.process_asset((stem, stem, True, True))
            self.assertEqual((cls, status), ("Texture2D", "raw"))
            self.assertTrue((Path(tmp) / "tex.uasset").exists())

    def test_find_vgmstream_searches_canonical_vgmstream_folder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            vg_dir = root / "vgmstream"
            vg = vg_dir / "vgmstream-cli.exe"
            vg_dir.mkdir()
            vg.write_bytes(b"not a real executable")
            with mock.patch.object(ue_convert, "ROOT", str(root)), \
                    mock.patch.object(ue_convert, "REPO_ROOT", str(root)), \
                    mock.patch.object(ue_convert, "VGMSTREAM_DIR", str(vg_dir)), \
                    mock.patch.object(ue_convert.shutil, "which", return_value=None), \
                    mock.patch.dict(os.environ, {"PANDEMONIUM_VGMSTREAM": "", "VGMSTREAM": ""}):
                self.assertEqual(ue_convert.find_vgmstream(), str(vg))

    def test_find_vgmstream_accepts_directory_hint(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            custom = Path(tmp) / "custom"
            custom.mkdir()
            vg = custom / "vgmstream-cli.exe"
            vg.write_bytes(b"not a real executable")
            self.assertEqual(ue_convert.find_vgmstream(str(custom)), str(vg))

    def test_process_asset_falls_back_to_binka_when_vgmstream_fails_to_start(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            stem = str(Path(tmp) / "voice")
            (Path(tmp) / "voice.uasset").write_bytes(b"raw")
            asset = mock.Mock()
            asset.primary.return_value = {"cname": "SoundWave"}
            with mock.patch.object(ue_convert, "Asset", return_value=asset), \
                    mock.patch.object(
                        ue_convert, "parse_soundwave",
                        return_value=(".binka", b"UEBA" + b"\x00" * 16, {"rate": 48000, "channels": 1}),
                    ), \
                    mock.patch.object(ue_convert.subprocess, "run", side_effect=OSError("not executable")):
                cls, status, info, err = ue_convert.process_asset(
                    (stem, stem, False, True, str(Path(tmp) / "vgmstream-cli"))
                )
            self.assertEqual((cls, status, err), ("SoundWave", "converted", None))
            self.assertEqual(info["extension"], ".binka")
            self.assertTrue((Path(tmp) / "voice.binka").is_file())


class PakExtractTests(unittest.TestCase):
    def test_find_oodle_searches_canonical_oodle_folder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            oodle_dir = root / "oodle"
            oodle = oodle_dir / "oo2core_9_win64.dll"
            oodle_dir.mkdir()
            oodle.write_bytes(b"not a real library")
            with mock.patch.object(pak_extract, "ROOT", str(root)), \
                    mock.patch.object(pak_extract, "OODLE_DIR", str(oodle_dir)), \
                    mock.patch.dict(os.environ, {"OODLE_LIB": ""}), \
                    mock.patch.object(pak_extract.ctypes, "CDLL") as cdll:
                pak_extract.find_oodle(None)
            cdll.assert_called_once_with(str(oodle))

    def test_find_retoc_searches_canonical_retoc_folder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            retoc_dir = root / "retoc"
            retoc = retoc_dir / "retoc.exe"
            retoc_dir.mkdir()
            retoc.write_bytes(b"not a real executable")
            with mock.patch.object(pak_extract, "ROOT", str(root)), \
                    mock.patch.object(pak_extract, "RETOC_DIR", str(retoc_dir)), \
                    mock.patch.dict(os.environ, {"PANDEMONIUM_RETOC": ""}):
                self.assertEqual(pak_extract.find_retoc(), str(retoc))

    def test_entry_parts_strips_forward_slash_mount(self) -> None:
        self.assertEqual(
            pak_extract.entry_parts("../../../", "Engine/Config/Base.ini"),
            ["Engine", "Config", "Base.ini"],
        )

    def test_entry_parts_strips_windows_backslash_mount(self) -> None:
        # os.path.normpath() used to rewrite the mount to ..\..\..\ on Windows,
        # so the forward-slash strip never ran and every entry was rejected.
        self.assertEqual(
            pak_extract.entry_parts("..\\..\\..\\", "Engine\\Config\\Base.ini"),
            ["Engine", "Config", "Base.ini"],
        )

    def test_entry_parts_rejects_escaping_and_drive_paths(self) -> None:
        self.assertIsNone(pak_extract.entry_parts("../../../", "C:/Windows/win.ini"))
        self.assertIsNone(pak_extract.entry_parts("../../../", "Engine/../../escape.txt"))

    def test_extract_pak_handles_windows_style_mount(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pak = root / "test.pak"
            pak.write_bytes(b"\0" * 128)
            outdir = root / "out"
            with mock.patch.object(
                pak_extract,
                "read_index",
                return_value=(11, "..\\..\\..\\", ["Oodle"], b"", [("Engine\\Config\\Base.ini", 0)]),
            ), mock.patch.object(
                pak_extract, "decode_entry", return_value=(0, False, 0, 0, 4, [])
            ):
                ok, bad, missing = pak_extract.extract_pak(
                    str(pak), str(outdir), None, False
                )
            self.assertEqual((ok, bad, missing), (1, 0, 0))
            self.assertTrue((outdir / "Engine" / "Config" / "Base.ini").is_file())

    def test_missing_oodle_is_quiet_per_entry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pak = root / "test.pak"
            pak.write_bytes(b"\0" * 128)
            outdir = root / "out"
            outdir.mkdir()
            output = StringIO()
            with mock.patch.object(
                pak_extract,
                "read_index",
                return_value=(11, "../../../", ["Oodle"], b"", [("file.bin", 0)]),
            ), mock.patch.object(
                pak_extract, "decode_entry", return_value=(1, False, 0, 0, 10, [10])
            ), redirect_stdout(output):
                ok, bad, missing = pak_extract.extract_pak(
                    str(pak), str(outdir), None, False
                )
            self.assertEqual((ok, bad, missing), (0, 1, 1))
            self.assertEqual(output.getvalue(), "")
            self.assertFalse((outdir / "file.bin").exists())

    def test_cli_prints_one_oodle_summary_without_per_file_failures(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            pak = root / "test.pak"
            pak.write_bytes(b"\0" * 128)
            outdir = root / "out"
            output = StringIO()
            with mock.patch.object(
                pak_extract,
                "read_index",
                return_value=(11, "../../../", ["Oodle"], b"", [("one.bin", 0), ("two.bin", 0)]),
            ), mock.patch.object(
                pak_extract, "decode_entry", return_value=(1, False, 0, 0, 10, [10])
            ), mock.patch.object(
                pak_extract, "find_oodle", return_value=None
            ), mock.patch.object(
                sys, "argv", ["pak_extract.py", str(pak), "-o", str(outdir)]
            ), redirect_stdout(output):
                with self.assertRaises(SystemExit) as raised:
                    pak_extract.main()
            self.assertEqual(raised.exception.code, 1)
            text = output.getvalue()
            self.assertEqual(text.count("note: 2 Oodle-compressed entries were skipped"), 1)
            self.assertNotIn("FAIL one.bin", text)
            self.assertNotIn("FAIL two.bin", text)


class ReferenceExportTests(unittest.TestCase):
    def _fake_game(self, root: Path) -> Path:
        game = root / "game"
        (game / "PUKEY_GODDESS_SHOT_TRICK" / "Binaries" / "Win64").mkdir(parents=True)
        (game / "PUKEY_GODDESS_SHOT_TRICK" / "Binaries" / "Win64" /
         "PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe").write_text("", encoding="utf-8")
        return game

    def test_missing_references_json_skips_voice_export_without_raising(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            calls: list[list[str]] = []

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            (workspace / "reference" / "assets" / "PUKEY_GODDESS_SHOT_TRICK" / "Content" /
             "Bacchus" / "Text").mkdir(parents=True)

            output = StringIO()
            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                    mock.patch.object(setup_module, "find_retoc", return_value=None), \
                    redirect_stdout(output), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5
                )

            self.assertFalse((workspace / "reference" / "references.json").exists())
            joined = [" ".join(call) for call in calls]
            self.assertTrue(any("pak-extract" in call for call in joined))
            self.assertFalse(any("export-voices" in call for call in joined))
            self.assertIn("references.json is unavailable", output.getvalue())
            self.assertIn("skipping voice catalog export", output.getvalue())

    def test_catalog_uses_separate_voices_output(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            reference = workspace / "reference"
            (reference / "assets" / "PUKEY_GODDESS_SHOT_TRICK" / "Content" /
             "Bacchus" / "Text").mkdir(parents=True)
            reference.mkdir(parents=True, exist_ok=True)
            (reference / "references.json").write_text(
                json.dumps({"format": 1, "entries": []}), encoding="utf-8"
            )
            calls: list[list[str]] = []

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                    mock.patch.object(setup_module, "find_retoc", return_value=None), \
                    redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5
                )

            voice_call = next(call for call in calls if "export-voices" in call)
            self.assertIn("--out", voice_call)
            self.assertEqual(
                voice_call[voice_call.index("--out") + 1], str(reference / "voices")
            )
            self.assertEqual(
                voice_call[voice_call.index("catalog") + 2], str(reference)
            )
            self.assertNotIn(str(reference / "voices" / "voices"), voice_call)

    def test_oodle_library_is_autodetected_from_game_directory(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            oodle = game / "PUKEY_GODDESS_SHOT_TRICK" / "Binaries" / "Win64" / "oo2core_9_win64.dll"
            oodle.write_bytes(b"not a real library")
            self.assertEqual(setup_module.find_oodle_library(game), oodle)

    def test_oodle_library_is_autodetected_from_tools_oodle_folder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            tools = root / "modders-tools"
            oodle = tools / "oodle" / "oo2core_9_win64.dll"
            oodle.parent.mkdir(parents=True)
            oodle.write_bytes(b"not a real library")
            with mock.patch.object(setup_module, "TOOLS_ROOT", tools), \
                    mock.patch.dict(os.environ, {"PANDEMONIUM_OODLE": "", "OODLE_LIB": ""}):
                self.assertEqual(setup_module.find_oodle_library(game), oodle)

    def test_oodle_hint_is_passed_to_pak_extract(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            oodle = root / "custom" / "liboo2corelinux64.so.9"
            oodle.parent.mkdir()
            oodle.write_bytes(b"not a real library")
            calls: list[list[str]] = []

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5, oodle_hint=oodle
                )

            pak_call = next(call for call in calls if "pak-extract" in call)
            self.assertIn("--oodle", pak_call)
            self.assertEqual(pak_call[pak_call.index("--oodle") + 1], str(oodle))
            self.assertNotIn("--quiet-missing-oodle", pak_call)

    def test_vgmstream_is_autodetected_from_tools_vgmstream_folder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tools = root / "modders-tools"
            vg = tools / "vgmstream" / "vgmstream-cli.exe"
            vg.parent.mkdir(parents=True)
            vg.write_bytes(b"not a real executable")
            with mock.patch.object(setup_module, "TOOLS_ROOT", tools), \
                    mock.patch.object(setup_module, "REPO_ROOT", root), \
                    mock.patch.object(setup_module, "VGMSTREAM_DIR", tools / "vgmstream"), \
                    mock.patch.object(setup_module.shutil, "which", return_value=None), \
                    mock.patch.dict(os.environ, {"PANDEMONIUM_VGMSTREAM": "", "VGMSTREAM": ""}):
                self.assertEqual(setup_module.find_vgmstream(), vg)

    def test_vgmstream_hint_is_passed_to_pak_extract(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            vg = root / "custom" / "vgmstream-cli.exe"
            vg.parent.mkdir()
            vg.write_bytes(b"not a real executable")
            calls: list[list[str]] = []

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5, vgmstream_hint=vg
                )

            pak_call = next(call for call in calls if "pak-extract" in call)
            self.assertIn("--vgmstream", pak_call)
            self.assertEqual(pak_call[pak_call.index("--vgmstream") + 1], str(vg))
            self.assertNotIn("--quiet-missing-vgmstream", pak_call)

    def test_missing_vgmstream_skips_binka_voice_catalog_with_note(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            reference = workspace / "reference"
            assets = reference / "assets" / "PUKEY_GODDESS_SHOT_TRICK" / "Content" / "Bacchus"
            (assets / "Text").mkdir(parents=True)
            voice_dir = assets / "Audio" / "Voice"
            voice_dir.mkdir(parents=True)
            (voice_dir / "LINE_001.binka").write_bytes(b"UEBA")
            (reference / "references.json").write_text(
                json.dumps({"format": 1, "entries": []}), encoding="utf-8"
            )
            calls: list[list[str]] = []
            output = StringIO()

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                    mock.patch.object(setup_module, "find_retoc", return_value=None), \
                    mock.patch.object(setup_module, "find_vgmstream", return_value=None), \
                    redirect_stdout(output), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5
                )

            pak_call = next(call for call in calls if "pak-extract" in call)
            self.assertNotIn("--vgmstream", pak_call)
            self.assertIn("--quiet-missing-vgmstream", pak_call)
            self.assertFalse(any("export-voices" in call for call in calls))
            text = output.getvalue()
            self.assertIn("vgmstream-cli not found", text)
            self.assertIn(str(setup_module.VGMSTREAM_DIR), text)
            self.assertIn("not decoded to .wav", text)

    def test_wav_voices_still_run_voice_catalog(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            reference = workspace / "reference"
            assets = reference / "assets" / "PUKEY_GODDESS_SHOT_TRICK" / "Content" / "Bacchus"
            (assets / "Text").mkdir(parents=True)
            voice_dir = assets / "Audio" / "Voice"
            voice_dir.mkdir(parents=True)
            (voice_dir / "LINE_001.wav").write_bytes(b"RIFF")
            (reference / "references.json").write_text(
                json.dumps({"format": 1, "entries": []}), encoding="utf-8"
            )
            calls: list[list[str]] = []

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                    mock.patch.object(setup_module, "find_retoc", return_value=None), \
                    redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5
                )

            self.assertTrue(any("export-voices" in call for call in calls))

    def test_retoc_is_autodetected_from_tools_retoc_folder(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tools = root / "modders-tools"
            retoc = tools / "retoc" / "retoc.exe"
            retoc.parent.mkdir(parents=True)
            retoc.write_bytes(b"not a real executable")
            with mock.patch.object(setup_module, "TOOLS_ROOT", tools), \
                    mock.patch.object(setup_module, "RETOC_DIR", tools / "retoc"), \
                    mock.patch.dict(os.environ, {"PANDEMONIUM_RETOC": ""}):
                self.assertEqual(setup_module.find_retoc(), retoc)

    def test_retoc_hint_is_passed_to_pak_extract(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            retoc = root / "custom" / "retoc.exe"
            retoc.parent.mkdir()
            retoc.write_bytes(b"not a real executable")
            calls: list[list[str]] = []

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5, retoc_hint=retoc
                )

            pak_call = next(call for call in calls if "pak-extract" in call)
            self.assertIn("--iostore", pak_call)
            self.assertIn("--retoc", pak_call)
            self.assertEqual(pak_call[pak_call.index("--retoc") + 1], str(retoc))

    def test_missing_retoc_note_mentions_iostore_and_text(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            output = StringIO()

            with mock.patch.object(setup_module, "_run", return_value=True), \
                    mock.patch.object(setup_module, "find_retoc", return_value=None), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                    redirect_stdout(output), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5
                )

            text = output.getvalue()
            self.assertIn("retoc not found", text)
            self.assertIn(".utoc/.ucas", text)
            self.assertIn("Text/localization", text)
            self.assertIn(str(setup_module.RETOC_DIR), text)
            self.assertIn("only loose .pak", text)

    def test_missing_text_directory_skips_locale_export(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            calls: list[list[str]] = []
            output = StringIO()

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    mock.patch.object(setup_module, "find_retoc", return_value=None), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                    redirect_stdout(output), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5
                )

            joined = [" ".join(call) for call in calls]
            self.assertTrue(any("pak-extract" in call for call in joined))
            self.assertFalse(any("export-locales" in call for call in joined))
            self.assertFalse(any("export-voices" in call for call in joined))
            self.assertIn("no Text directory", output.getvalue())
            self.assertIn("retoc did not extract", output.getvalue())

    def test_detected_oodle_is_passed_to_pak_extract(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            oodle = root / "liboo2corelinux64.so.9"
            oodle.write_bytes(b"not a real library")
            calls: list[list[str]] = []

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=oodle), \
                    redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5
                )

            pak_call = next(call for call in calls if "pak-extract" in call)
            self.assertIn("--oodle", pak_call)
            self.assertEqual(pak_call[pak_call.index("--oodle") + 1], str(oodle))
            self.assertNotIn("--quiet-missing-oodle", pak_call)

    def test_missing_oodle_continues_with_one_note_and_quiet_flag(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            calls: list[list[str]] = []

            def fake_run(command, *, timeout, quiet=False):
                calls.append([str(part) for part in command])
                return True

            output = StringIO()
            with mock.patch.object(setup_module, "_run", side_effect=fake_run), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                    redirect_stdout(output), redirect_stderr(StringIO()):
                setup_module._export_reference(
                    workspace, game, copy_voice_reference=False, timeout=5
                )

            pak_call = next(call for call in calls if "pak-extract" in call)
            self.assertNotIn("--oodle", pak_call)
            self.assertIn("--quiet-missing-oodle", pak_call)
            self.assertEqual(output.getvalue().count("Oodle library not found"), 1)

    def test_setup_finishes_and_prints_summary_when_reference_exports_fail(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            output = StringIO()
            errors = StringIO()
            with mock.patch.object(setup_module, "_run", return_value=False), \
                    mock.patch.object(setup_module, "ensure_python_packages", return_value=True), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                    redirect_stdout(output), redirect_stderr(errors):
                code = setup_module.main(
                    [str(workspace), "--yes", "--game", str(game), "--reference"]
                )

            self.assertEqual(code, 0)
            self.assertIn("Workspace ready.", output.getvalue())
            self.assertTrue((workspace / ".luarc.json").is_file())

    def test_check_external_tools_warns_with_impact_when_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            game = self._fake_game(Path(tmp))
            output = StringIO()
            with mock.patch.object(setup_module, "find_retoc", return_value=None), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                    mock.patch.object(setup_module, "find_vgmstream", return_value=None), \
                    redirect_stdout(output):
                ok = setup_module.check_external_tools(game)

            self.assertFalse(ok)
            text = output.getvalue()
            self.assertEqual(text.count("WARNING: not found."), 3)
            self.assertIn("Text/localization", text)
            self.assertIn("Oodle-compressed .pak entries", text)
            self.assertIn("reference/voices/", text)

    def test_check_external_tools_tests_found_tools_and_reports_broken_setup(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            retoc = root / "retoc.exe"
            oodle = root / "oo2core_9_win64.dll"
            vg = root / "vgmstream-cli.exe"
            for item in (retoc, oodle, vg):
                item.write_bytes(b"bad")
                item.chmod(0o755)

            def fake_subproc(cmd, **kwargs):
                if str(vg) in cmd[0]:
                    return mock.Mock(returncode=3221225781, stdout="", stderr="")
                raise OSError("bad executable")

            output = StringIO()
            with mock.patch.object(setup_module, "find_retoc", return_value=retoc), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=oodle), \
                    mock.patch.object(setup_module, "find_vgmstream", return_value=vg), \
                    mock.patch.object(setup_module.subprocess, "run", side_effect=fake_subproc), \
                    mock.patch.object(setup_module.ctypes, "CDLL", side_effect=OSError("bad arch")), \
                    redirect_stdout(output):
                ok = setup_module.check_external_tools(game)

            self.assertFalse(ok)
            text = output.getvalue()
            self.assertEqual(text.count("quick test failed"), 3)
            self.assertIn("companion .dll/.so files may be missing", text)
            self.assertIn("64-bit Python", text)

    def test_check_external_tools_passes_when_all_tools_work(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            retoc = root / "retoc"
            oodle = root / "liboo2corelinux64.so.9"
            vg = root / "vgmstream-cli"
            for item in (retoc, oodle, vg):
                item.write_bytes(b"ok")
                item.chmod(0o755)

            def fake_subproc(cmd, **kwargs):
                if str(retoc) in cmd[0]:
                    return mock.Mock(returncode=0, stdout="retoc_cli 0.1.5\n", stderr="")
                return mock.Mock(returncode=1, stdout="vgmstream CLI decoder r2168\n", stderr="")

            fake_lib = mock.Mock(OodleLZ_Decompress=object())
            output = StringIO()
            with mock.patch.object(setup_module, "find_retoc", return_value=retoc), \
                    mock.patch.object(setup_module, "find_oodle_library", return_value=oodle), \
                    mock.patch.object(setup_module, "find_vgmstream", return_value=vg), \
                    mock.patch.object(setup_module.subprocess, "run", side_effect=fake_subproc), \
                    mock.patch.object(setup_module.ctypes, "CDLL", return_value=fake_lib), \
                    redirect_stdout(output):
                ok = setup_module.check_external_tools(game)

            self.assertTrue(ok)
            text = output.getvalue()
            self.assertNotIn("WARNING", text)
            self.assertIn("retoc_cli 0.1.5", text)
            self.assertIn("OodleLZ_Decompress loaded", text)
            self.assertIn("vgmstream CLI decoder r2168", text)

    def test_cli_check_tools_returns_nonzero_when_tool_missing(self) -> None:
        output = StringIO()
        with mock.patch.object(setup_module, "find_retoc", return_value=None), \
                mock.patch.object(setup_module, "find_oodle_library", return_value=None), \
                mock.patch.object(setup_module, "find_vgmstream", return_value=None), \
                redirect_stdout(output):
            code = setup_module.main(["--check-tools", "--skip-game"])

        self.assertEqual(code, 1)
        self.assertIn("Checking external tools", output.getvalue())

    def test_declining_reference_export_skips_external_tools(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            game = self._fake_game(root)
            workspace = root / "workspace"
            events: list[str] = []
            with mock.patch.object(
                setup_module, "check_external_tools",
                side_effect=lambda *a, **kw: events.append("check") or False,
            ), mock.patch.object(
                setup_module, "_confirm",
                side_effect=lambda prompt, default=True: events.append("confirm") or False,
            ), redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                code = setup_module.main([str(workspace), "--game", str(game)])

            self.assertEqual(code, 0)
            self.assertNotIn("check", events)
            self.assertIn("confirm", events)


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
            self.assertEqual(manifest["api"], create_mod.STARTER_API)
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
