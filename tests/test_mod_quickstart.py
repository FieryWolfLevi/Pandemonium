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
        self.assertEqual(create_mod.normalize_template("drinks"), "drink")
        self.assertEqual(create_mod.normalize_template("custom-drink"), "drink")
        with self.assertRaises(ValueError):
            create_mod.normalize_template("bogus")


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

    def test_starter_minimum_versions_and_generated_guards(self) -> None:
        inventory = json.loads((ROOT / "api" / "inventory.json").read_text(encoding="utf-8"))
        self.assertEqual(create_mod.STARTER_MIN_LOADER, inventory["starters"]["workspace.basic"]["minimumLoader"])
        self.assertEqual(create_mod.DRINK_MIN_LOADER, inventory["starters"]["workspace.drink"]["minimumLoader"])
        self.assertEqual(create_mod.STARTER_MIN_LOADER, "1.1.0")
        self.assertEqual(create_mod.DRINK_MIN_LOADER, "1.3.0")
        basic = create_mod.basic_main("Demo")
        language = create_mod.language_main("Demo")
        drink = create_mod.drink_main("Demo", drink_id=2001, effect=False)
        for text in (basic, language):
            self.assertNotIn("requireFeature", text)
        self.assertIn("Compatibility: needs PandemoniumLoader 1.3.0 or newer", drink)
        self.assertIn("Mod.requireFeature", drink)
        self.assertIn("Mod.addDrink", drink)
        self.assertIn("Mod.battle.modifyGlass", drink)
        self.assertIn(create_mod.UPGRADE_URL, drink)

        # Older 1.4.0 hosts lack Mod.requireFeature/addDrink/battle: the generated drink starter
        # logs the actionable upgrade message and stops before calling the absent APIs.
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "drink.lua"
            script.write_text(drink, encoding="utf-8")
            driver = r'''
local messages = {}
local function append(fmt, ...)
    if select("#", ...) > 0 then messages[#messages + 1] = string.format(fmt, ...)
    else messages[#messages + 1] = tostring(fmt) end
end
PNDM = { version = "1.1.0" }
Mod = {
    apiVersion = "1.4.0",
    log = setmetatable({ error = append, warn = append, info = append }, { __call = function(_, ...) append(...) end }),
    game = { drinks = { modify = function() error("must not reach the newer call") end } },
}
assert(loadfile(arg[1]))()
print(table.concat(messages, "\n"))
'''
            result = subprocess.run(["lua", "-", str(script)], input=driver, text=True,
                                    capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Mod.addDrink needs PandemoniumLoader 1.3.0 or newer", result.stdout)
            self.assertIn("this loader is 1.1.0", result.stdout)
            self.assertIn("Update PandemoniumLoader:", result.stdout)
            self.assertIn("https://github.com/FieryWolfLevi/Pandemonium/releases", result.stdout)

            # A newer host with the feature check continues past the guard.
            newer = r'''
PNDM = { version = "1.3.0" }
local added, placed, handlers = false, 0, {}
Mod = {
    apiVersion = "1.5.0",
    log = setmetatable({ error = function(_, fmt, ...) error("unexpected guard error: " .. tostring(fmt)) end,
        warn = function() end, info = function() end }, { __call = function() end }),
    requireFeature = function(id)
        return id == "Mod.addDrink" or id == "Mod.battle.modifyGlass", nil
    end,
    addDrink = function() added = true; return true end,
    game = {
        loadData = function() return { drinks = { { id = 2001, name = "Demo", alcohol = 5 } } } end,
        on = function(event, fn) handlers[event] = fn; return function() end end,
    },
    battle = { modifyGlass = function() placed = placed + 1; return true end },
    delay = function(_, seconds, fn) fn() end,
}
assert(loadfile(arg[1]))()
assert(added, "drink must be registered through Mod.addDrink")
assert(type(handlers.phase) == "function")
handlers.phase("PlayDrinkToBoard")
assert(placed == 3, "expected three glass placements")
'''
            result = subprocess.run(["lua", "-", str(script)], input=newer, text=True,
                                    capture_output=True, timeout=5)
            self.assertEqual(result.returncode, 0, result.stderr)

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


class DrinkStarterTests(unittest.TestCase):
    DRINKS_SCHEMA = ROOT / "api" / "drinks.schema.json"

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
            for setting in manifest.get("settings", []):
                self.assertIn(setting["type"], ("bool", "number", "choice", "key", "string"))

    def _png(self, path: Path) -> Path:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"\x89PNG\r\n\x1a\n" + b"original-test-art")
        return path

    def assert_valid_drinks(self, value: object) -> None:
        if Draft7Validator is not None:
            errors = list(
                Draft7Validator(json.loads(self.DRINKS_SCHEMA.read_text())).iter_errors(value)
            )
            self.assertEqual(errors, [])
        else:
            items = value["drinks"] if isinstance(value, dict) else value
            self.assertTrue(items)
            for item in items:
                self.assertGreaterEqual(item["id"], 1000)
                self.assertLessEqual(item["id"], 99999)
                self.assertTrue(item["name"])

    def test_drink_mod_noninteractive_generates_clean_valid_project(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            art = self._png(Path(tmp) / "my_bottle.png")
            result = run(
                "create-mod",
                "--root",
                str(root),
                "--yes",
                "--name",
                "Frosty Fizz",
                "--id",
                "Frosty_Fizz",
                "--author",
                "Tester",
                "--game-version",
                "1.0.1",
                "--description",
                "A cold custom drink.",
                "--template",
                "drink",
                "--drink-name",
                "Frosty Fizz",
                "--drink-alcohol",
                "7",
                "--drink-id",
                "2301",
                "--drink-art",
                str(art),
                "--drink-effect",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            mod_dir = root / "mods" / "Frosty_Fizz"
            manifest = json.loads((mod_dir / "mod.json").read_text())
            self.assert_valid_manifest(manifest, "Frosty_Fizz")
            self.assertEqual(manifest["api"], "^1.4")
            self.assertEqual(manifest["game"], "1.0.1")
            self.assertEqual(manifest["description"], "A cold custom drink.")
            self.assertNotIn("settings", manifest)
            self.assertEqual(manifest["lua"], "main.lua")

            drinks_text = (mod_dir / "drinks.json").read_text(encoding="utf-8")
            drinks = json.loads(drinks_text)
            self.assert_valid_drinks(drinks)
            self.assertEqual(
                drinks,
                {
                    "drinks": [
                        {
                            "id": 2301,
                            "name": "Frosty Fizz",
                            "alcohol": 7,
                            "icon": "art/my_bottle.png",
                        }
                    ]
                },
            )
            for boilerplate in ('"template"', '"tp"', '"special"', '"unlock"'):
                self.assertNotIn(boilerplate, drinks_text)
            self.assertEqual(
                (mod_dir / "art" / "my_bottle.png").read_bytes(), art.read_bytes()
            )

            main = (mod_dir / "main.lua").read_text(encoding="utf-8")
            self.assertIn('Mod.game.loadData("drinks.json")', main)
            self.assertIn("Mod.addDrink(drink)", main)
            self.assertIn("local DRINK_ID = 2301", main)
            self.assertIn('Mod.game.on("phase"', main)
            self.assertIn("for index = 1, 3 do", main)
            self.assertIn("Mod.battle.modifyGlass(index, { drinkId = DRINK_ID })", main)
            self.assertIn("Mod.delay(0.15", main)
            self.assertIn('Mod.game.on("drink"', main)
            self.assertIn("Mod.ui.toast", main)
            self.assertIn(create_mod.CONSUME_HANDLER, main)
            self.assertNotIn("template = 20", main)
            self.assertNotIn('"template"', main)

            readme = (mod_dir / "README.md").read_text(encoding="utf-8")
            self.assertIn("<game>/Mods/Frosty_Fizz/mod.json", readme)
            self.assertIn("PandemoniumLoader 1.3.0 or newer", readme)
            self.assertIn("Mod API `^1.4`", readme)
            self.assertIn("Enable steps", readme)
            self.assertIn("first glass", readme)
            self.assertIn("Ctrl+R", readme)
            self.assertIn("new battle", readme)
            self.assertIn("restart", readme)
            self.assertIn("not globally unique", readme)
            self.assertIn("1000 to 99999", readme)
            self.assertIn("optional next lesson", readme.lower())
            self.assertIn(create_mod.DRINK_LESSON_URL, readme)
            self.assertIn("Optional next lesson", readme)
            self.assertIn(create_mod.consume_recipe(2301), readme)
            self.assertIn("art/my_bottle.png", readme)

            output = result.stdout
            self.assertIn("Created", output)
            self.assertIn("<game>/Mods/Frosty_Fizz/mod.json", output)
            self.assertIn("PandemoniumLoader 1.3.0 or newer", output)
            self.assertIn("^1.4", output)
            self.assertIn("Enable steps", output)
            self.assertIn("first glass", output)
            self.assertIn("Ctrl+R", output)
            self.assertIn("new battle", output)
            self.assertIn("restart", output)
            self.assertIn(create_mod.DRINK_LESSON_URL, output)

    def test_drink_defaults_and_optional_effect_absent(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            result = run(
                "create-mod",
                "--root",
                str(root),
                "--yes",
                "--name",
                "Plain Sip",
                "--template",
                "drinks",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            mod_dir = root / "mods" / "Plain_Sip"
            manifest = json.loads((mod_dir / "mod.json").read_text())
            self.assertEqual(manifest["api"], "^1.4")
            drinks = json.loads((mod_dir / "drinks.json").read_text())
            self.assert_valid_drinks(drinks)
            self.assertEqual(drinks, {"drinks": [{"id": 2001, "name": "Plain Sip", "alcohol": 5}]})
            self.assertFalse((mod_dir / "art").exists())
            main = (mod_dir / "main.lua").read_text(encoding="utf-8")
            self.assertNotIn('Mod.game.on("drink"', main)
            self.assertNotIn("Mod.ui.toast", main)
            self.assertIn('Mod.game.on("phase"', main)
            readme = (mod_dir / "README.md").read_text(encoding="utf-8")
            self.assertIn("not included", readme)
            self.assertIn(create_mod.DRINK_LESSON_URL, readme)
            self.assertIn(create_mod.consume_recipe(2001), readme)

    def test_drink_artwork_and_recipe_match_site(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            result = run(
                "create-mod",
                "--root",
                str(root),
                "--yes",
                "--name",
                "Site Recipe",
                "--drink-name",
                "Site Recipe",
                "--drink-alcohol",
                "0",
                "--drink-id",
                "2001",
                "--template",
                "drink",
                "--drink-effect",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            mod_dir = root / "mods" / "Site_Recipe"
            drinks = json.loads((mod_dir / "drinks.json").read_text())
            self.assertEqual(drinks["drinks"][0]["alcohol"], 0)
            self.assertNotIn("icon", drinks["drinks"][0])
            recipe = create_mod.consume_recipe(2001)
            self.assertIn(create_mod.CONSUME_HANDLER, (mod_dir / "main.lua").read_text(encoding="utf-8"))
            self.assertIn(recipe, (mod_dir / "README.md").read_text(encoding="utf-8"))
            site = (ROOT / "site" / "modding.html").read_text(encoding="utf-8")
            self.assertIn('id="drink-consume-lesson"', site)
            self.assertIn('id="drink-starter"', site)
            self.assertIn(create_mod.DRINK_LESSON_URL.split("#", 1)[1], site)
            self.assertIn(recipe, site)
            self.assertIn(create_mod.consume_recipe(2001), site)
            self.assertIn("Mod.game.on(\"drink\"", site)

    def test_drink_offers_unused_id_across_several_mods_and_local_definitions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            expected = [2001, 2002, 2003, 2004]
            for index, drink_id in enumerate(expected):
                result = run(
                    "create-mod",
                    "--root",
                    str(root),
                    "--yes",
                    "--name",
                    f"Drink {index}",
                    "--template",
                    "drink",
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                drinks = json.loads(
                    (root / "mods" / f"Drink_{index}" / "drinks.json").read_text()
                )
                self.assertEqual(drinks["drinks"][0]["id"], drink_id)

            # Wrapped and bare arrays, examples/ and duplicate owners all count.
            other = root / "examples" / "Other"
            other.mkdir(parents=True)
            (other / "drinks.json").write_text(
                json.dumps({"drinks": [{"id": 2005, "name": "Five"}, {"id": 2001, "name": "Dup"}]})
            )
            bare = root / "mods" / "Bare"
            bare.mkdir(parents=True)
            (bare / "drinks.json").write_text(
                json.dumps([{"id": 2006, "name": "Six"}, {"id": 2007, "name": "Seven"}])
            )
            broken = root / "mods" / "Broken"
            broken.mkdir(parents=True)
            (broken / "drinks.json").write_text("{not json")
            owners = create_mod.discover_drink_owners(root)
            self.assertEqual(owners[2001], ["mods/Drink_0/drinks.json", "examples/Other/drinks.json"])
            self.assertEqual(owners[2005], ["examples/Other/drinks.json"])
            self.assertEqual(owners[2006], ["mods/Bare/drinks.json"])
            self.assertEqual(create_mod.unused_drink_id(owners), 2008)

    def test_drink_id_collision_is_explained_and_can_be_overridden(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            new_drinks = root / "mods" / "NewDrinks"
            new_drinks.mkdir(parents=True)
            original = json.dumps(
                {
                    "drinks": [
                        {"id": 2001, "name": "Sinoff Ice", "alcohol": 1, "template": 20},
                        {"id": 2002, "name": "Sinoff Classic", "alcohol": 4, "template": 20},
                    ]
                }
            )
            (new_drinks / "drinks.json").write_text(original, encoding="utf-8")
            result = run(
                "create-mod",
                "--root",
                str(root),
                "--yes",
                "--name",
                "Collide",
                "--template",
                "drink",
                "--drink-id",
                "2001",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("Collision", result.stdout)
            self.assertIn("mods/NewDrinks/drinks.json", result.stdout)
            self.assertIn("only one enabled mod", result.stdout)
            self.assertIn("override", result.stdout.lower())
            mod_dir = root / "mods" / "Collide"
            readme = (mod_dir / "README.md").read_text(encoding="utf-8")
            self.assertIn("Collision override", readme)
            self.assertIn("mods/NewDrinks/drinks.json", readme)
            self.assertIn("not globally unique", readme)
            self.assertEqual(
                json.loads((mod_dir / "drinks.json").read_text())["drinks"][0]["id"], 2001
            )
            # The existing project is untouched.
            self.assertEqual((new_drinks / "drinks.json").read_text(encoding="utf-8"), original)

    def test_drink_bad_inputs_are_rejected_without_creating_a_project(self) -> None:
        cases = [
            (["--drink-alcohol", "abc"], "drink alcohol"),
            (["--drink-alcohol", "1.5"], "drink alcohol"),
            (["--drink-alcohol", "100"], "drink alcohol"),
            (["--drink-alcohol", "-100"], "drink alcohol"),
            (["--drink-id", "999"], "drink id"),
            (["--drink-id", "100000"], "drink id"),
            (["--drink-id", "abc"], "drink id"),
            (["--drink-id", "1.5"], "drink id"),
            (["--drink-name", ""], "drink name"),
            (["--drink-name", "x" * 65], "drink name"),
        ]
        for extra, message in cases:
            with self.subTest(extra=extra):
                with tempfile.TemporaryDirectory() as tmp:
                    root = Path(tmp) / "workspace"
                    result = run(
                        "create-mod", "--root", str(root), "--yes", "--name", "Bad", "--template", "drink", *extra
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(message, result.stderr)
                    self.assertFalse((root / "mods" / "Bad").exists())
                    self.assertFalse((root / "mods").exists())

    def test_drink_bad_artwork_is_rejected_without_creating_a_project(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            missing = base / "missing.png"
            wrong_ext = base / "art.jpg"
            wrong_ext.write_bytes(b"\x89PNG\r\n\x1a\n" + b"x")
            fake_png = self._png(base / "fake.png")
            fake_png.write_bytes(b"not a png")
            directory = base / "folder.png"
            directory.mkdir()
            cases = [
                (missing, "artwork not found"),
                (wrong_ext, "PNG"),
                (fake_png, "valid PNG"),
                (directory, "not a file"),
            ]
            for art, message in cases:
                with self.subTest(art=art.name):
                    root = base / ("ws_" + art.stem)
                    result = run(
                        "create-mod",
                        "--root",
                        str(root),
                        "--yes",
                        "--name",
                        "BadArt",
                        "--template",
                        "drink",
                        "--drink-art",
                        str(art),
                    )
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(message, result.stderr)
                    self.assertFalse((root / "mods" / "BadArt").exists())
                    self.assertFalse((root / "mods").exists())

    def test_existing_drink_project_is_refused_and_force_overwrites(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            first = run(
                "create-mod",
                "--root",
                str(root),
                "--yes",
                "--name",
                "Twice Drink",
                "--template",
                "drink",
                "--drink-alcohol",
                "3",
            )
            self.assertEqual(first.returncode, 0, first.stderr)
            mod_dir = root / "mods" / "Twice_Drink"
            original = (mod_dir / "drinks.json").read_text(encoding="utf-8")
            (mod_dir / "notes.txt").write_text("keep me", encoding="utf-8")
            second = run(
                "create-mod",
                "--root",
                str(root),
                "--yes",
                "--name",
                "Twice Drink",
                "--template",
                "drink",
                "--drink-alcohol",
                "9",
            )
            self.assertNotEqual(second.returncode, 0)
            self.assertIn("already exists", second.stderr)
            self.assertEqual((mod_dir / "drinks.json").read_text(encoding="utf-8"), original)

            third = run(
                "create-mod",
                "--root",
                str(root),
                "--yes",
                "--name",
                "Twice Drink",
                "--template",
                "drink",
                "--drink-alcohol",
                "9",
                "--drink-id",
                "2501",
                "--force",
            )
            self.assertEqual(third.returncode, 0, third.stderr)
            drinks = json.loads((mod_dir / "drinks.json").read_text())
            self.assertEqual(drinks["drinks"][0]["alcohol"], 9)
            self.assertEqual(drinks["drinks"][0]["id"], 2501)
            self.assertEqual((mod_dir / "notes.txt").read_text(encoding="utf-8"), "keep me")

    def test_drink_interactive_asks_and_explains_each_setting(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            answers = [
                "Interactive Brew",  # mod name
                "",  # mod id default
                "Tester",  # author
                "1.0.1",  # game version
                "",  # description default
                "drink",  # template
                "",  # drink name default -> mod name
                "",  # offered drink id
                "",  # alcohol default 5
                "",  # skip artwork
                "",  # no consume effect (default false)
            ]
            output = StringIO()
            with mock.patch("builtins.input", side_effect=answers), redirect_stdout(output):
                mod_dir = create_mod.run_interactive(root)
            self.assertTrue((mod_dir / "mod.json").is_file())
            self.assertEqual(mod_dir.name, "Interactive_Brew")
            manifest = json.loads((mod_dir / "mod.json").read_text())
            self.assertEqual(manifest["api"], "^1.4")
            drinks = json.loads((mod_dir / "drinks.json").read_text())
            self.assertEqual(drinks["drinks"][0]["name"], "Interactive Brew")
            self.assertEqual(drinks["drinks"][0]["alcohol"], 5)
            self.assertEqual(drinks["drinks"][0]["id"], 2001)
            text = output.getvalue()
            self.assertIn("Name: shown in the bar", text)
            self.assertIn("Drink ID: custom IDs are 1000 to 99999", text)
            self.assertIn("not globally unique", text)
            self.assertIn("Alcohol: how much one glass raises intoxication", text)
            self.assertIn("Artwork: optional original PNG", text)
            self.assertIn("Consume effect: optional next lesson", text)
            self.assertIn("automatically", text)
            self.assertIn("Shortest route", text)
            self.assertIn(create_mod.DRINK_LESSON_URL, text)
            self.assertNotIn('Mod.game.on("drink"', (mod_dir / "main.lua").read_text())

    def test_drink_interactive_artwork_and_effect_choices(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            root = base / "workspace"
            art = self._png(base / "drawn.png")
            answers = [
                "Art Brew",  # mod name
                "Art_Brew",  # mod id
                "",  # author
                "",  # game version
                "",  # description
                "drink",  # template
                "Painted Sip",  # drink name
                "2222",  # drink id
                "4",  # alcohol
                str(art),  # artwork
                "y",  # consume effect
            ]
            with mock.patch("builtins.input", side_effect=answers), redirect_stdout(StringIO()):
                mod_dir = create_mod.run_interactive(root)
            self.assertTrue((mod_dir / "art" / "drawn.png").is_file())
            drinks = json.loads((mod_dir / "drinks.json").read_text())
            self.assertEqual(
                drinks,
                {
                    "drinks": [
                        {"id": 2222, "name": "Painted Sip", "alcohol": 4, "icon": "art/drawn.png"}
                    ]
                },
            )
            self.assertIn(
                create_mod.CONSUME_HANDLER,
                (mod_dir / "main.lua").read_text(),
            )
            self.assertIn("included", (mod_dir / "README.md").read_text())

    def test_setup_can_create_drink_with_options_and_wrapper(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            workspace = base / "workspace"
            art = self._png(base / "bottle.png")
            result = setup_workspace(
                workspace,
                "--create-mod",
                "--mod-name",
                "Workspace Sip",
                "--author",
                "Tester",
                "--template",
                "drink",
                "--drink-name",
                "Berry Shot",
                "--drink-alcohol",
                "9",
                "--drink-id",
                "2401",
                "--drink-art",
                str(art),
                "--drink-effect",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            mod_dir = workspace / "mods" / "Workspace_Sip"
            manifest = json.loads((mod_dir / "mod.json").read_text())
            self.assertEqual(manifest["api"], "^1.4")
            drinks = json.loads((mod_dir / "drinks.json").read_text())
            self.assert_valid_drinks(drinks)
            self.assertEqual(drinks["drinks"][0]["id"], 2401)
            self.assertEqual(drinks["drinks"][0]["name"], "Berry Shot")
            self.assertEqual(drinks["drinks"][0]["alcohol"], 9)
            self.assertIn("drink-consume-lesson", result.stdout)
            self.assertIn("Workspace_Sip", result.stdout)
            self.assertIn("Make a drink without writing Lua", (workspace / "README.md").read_text())

    def test_drink_alcohol_boundaries_and_special_names(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            for index, alcohol in enumerate((-99, -1, 0, 1, 99)):
                result = run(
                    "create-mod",
                    "--root",
                    str(root),
                    "--yes",
                    "--name",
                    f"Boundary {index}",
                    "--drink-name",
                    f'Fizz "Quote" {index} & Sip',
                    "--drink-alcohol",
                    str(alcohol),
                    "--template",
                    "drink",
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                mod_dir = root / "mods" / f"Boundary_{index}"
                manifest = json.loads((mod_dir / "mod.json").read_text())
                self.assert_valid_manifest(manifest, f"Boundary_{index}")
                drinks = json.loads((mod_dir / "drinks.json").read_text())
                self.assert_valid_drinks(drinks)
                self.assertEqual(drinks["drinks"][0]["alcohol"], alcohol)
                self.assertEqual(drinks["drinks"][0]["name"], f'Fizz "Quote" {index} & Sip')
                self.assertEqual(drinks["drinks"][0]["id"], 2001 + index)

    def test_drink_force_without_id_keeps_existing_choice(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            first = run(
                "create-mod", "--root", str(root), "--yes", "--name", "Keep",
                "--template", "drink", "--drink-alcohol", "3",
            )
            self.assertEqual(first.returncode, 0, first.stderr)
            mod_dir = root / "mods" / "Keep"
            second = run(
                "create-mod", "--root", str(root), "--yes", "--name", "Keep",
                "--template", "drink", "--drink-alcohol", "4", "--force",
            )
            self.assertEqual(second.returncode, 0, second.stderr)
            drinks = json.loads((mod_dir / "drinks.json").read_text())
            self.assertEqual(drinks["drinks"][0]["id"], 2001)
            self.assertEqual(drinks["drinks"][0]["alcohol"], 4)
            self.assertNotIn("Collision", (mod_dir / "README.md").read_text())

    def test_drink_interactive_reprompts_bad_values_and_explains_collision(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            existing = root / "mods" / "NewDrinks"
            existing.mkdir(parents=True)
            (existing / "drinks.json").write_text(
                json.dumps({"drinks": [{"id": 2001, "name": "Sinoff Ice", "alcohol": 1}]})
            )
            answers = [
                "Retry Brew",  # mod name
                "",  # mod id default
                "",  # author default
                "",  # game version
                "",  # description
                "bogus",  # invalid template
                "drink",  # template retry
                "x" * 65,  # too long drink name
                "Retry Sip",  # valid drink name
                "999",  # invalid id
                "2001",  # collision override accepted
                "abc",  # invalid alcohol
                "11",  # valid alcohol
                "",  # skip art
                "n",  # no effect
            ]
            output = StringIO()
            with mock.patch("builtins.input", side_effect=answers), redirect_stdout(output):
                mod_dir = create_mod.run_interactive(root)
            self.assertEqual(mod_dir.name, "Retry_Brew")
            drinks = json.loads((mod_dir / "drinks.json").read_text())
            self.assertEqual(
                drinks,
                {"drinks": [{"id": 2001, "name": "Retry Sip", "alcohol": 11}]},
            )
            text = output.getvalue()
            self.assertIn("Use 1 to 64 characters", text)
            self.assertIn("drink id must be an integer", text)
            self.assertIn("Collision: 2001 is already used by mods/NewDrinks/drinks.json", text)
            self.assertIn("Overriding as requested", text)
            self.assertIn("drink alcohol must be an integer", text)
            self.assertIn("Collision override", (mod_dir / "README.md").read_text())

    def test_drink_help_and_discovery_edges(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "workspace"
            self.assertEqual(create_mod.discover_drink_owners(root), {})
            owners = {i: ["mods/X/drinks.json"] for i in range(1000, 100000)}
            with self.assertRaises(ValueError):
                create_mod.unused_drink_id(owners)
        help_result = run("create-mod", "--help")
        self.assertEqual(help_result.returncode, 0, help_result.stderr)
        for flag in ("--template", "--drink-name", "--drink-alcohol", "--drink-id", "--drink-art", "--drink-effect"):
            self.assertIn(flag, help_result.stdout)
        setup_help = run("setup", "--help")
        self.assertEqual(setup_help.returncode, 0, setup_help.stderr)
        for flag in ("--drink-name", "--drink-alcohol", "--drink-id", "--drink-art", "--drink-effect"):
            self.assertIn(flag, setup_help.stdout)

    @unittest.skipIf(os.name == "nt", "POSIX launcher")
    def test_portable_workspace_wrapper_creates_drink(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            result = setup_workspace(root / "original")
            self.assertEqual(result.returncode, 0, result.stderr)
            workspace = (root / "original").rename(root / "Moved Workspace")
            (workspace / ".pandemonium-workspace.json").write_text('{"moddersTools":"missing"}')
            done = subprocess.run(
                [
                    workspace / "create-mod.sh",
                    "--yes",
                    "--name",
                    "Portable Sip",
                    "--template",
                    "drink",
                    "--drink-name",
                    "Portable Sip",
                    "--drink-alcohol",
                    "2",
                ],
                cwd=root,
                text=True,
                capture_output=True,
                timeout=30,
            )
            self.assertEqual(done.returncode, 0, done.stderr)
            drinks = json.loads((workspace / "mods" / "Portable_Sip" / "drinks.json").read_text())
            self.assertEqual(drinks["drinks"][0]["alcohol"], 2)
            self.assertEqual(drinks["drinks"][0]["id"], 2001)
            self.assertFalse((root / "mods").exists())

class DrinkCollisionTests(unittest.TestCase):
    DRIVER = r'''
local scenario = arg[2] or "accepted"
local messages, added, rejected, placed, delays, toasts, ownerToasts = {}, {}, {}, {}, {}, {}, {}
local handlers = { phase = {}, drink = {} }
local glassCalls, delayTotal = 0, 0
local allowGlass = false
local failIndex2Once = scenario == "accepted_partial"
local board = { [1] = 2301, [2] = 2302, [3] = 2301 }
local function appendMessage(fmt, ...)
    local msg
    if select("#", ...) > 0 then msg = string.format(fmt, ...) else msg = tostring(fmt) end
    messages[#messages + 1] = msg
end
local function logTable()
    return setmetatable({ error = appendMessage, warn = appendMessage, info = appendMessage, debug = appendMessage },
        { __call = function(_, fmt, ...) appendMessage(fmt, ...) end })
end
local function isTable(v) return type(v) == "table" end
local function definitionId(drink)
    if isTable(drink) then return drink.id end
    return nil
end
local function addDrink(drink)
    local id = definitionId(drink)
    if not isTable(drink) then
        rejected[#rejected + 1] = tostring(drink)
        return false, "drink definition must be a table, got " .. type(drink)
    end
    if id == 2301 and (scenario == "rejected" or scenario == "rejected_malformed") then
        rejected[#rejected + 1] = tostring(id)
        return false, "id 2301 is already used by mod Owner"
    end
    if id == 2301 and scenario == "rejected_silent" then
        rejected[#rejected + 1] = tostring(id)
        return false, nil
    end
    if type(id) ~= "number" then
        rejected[#rejected + 1] = tostring(id)
        return false, "drink id must be a number"
    end
    added[#added + 1] = id
    return true
end
local function modifyGlass(index, patch)
    glassCalls = glassCalls + 1
    local id = isTable(patch) and patch.drinkId or nil
    placed[#placed + 1] = tostring(index) .. ":" .. tostring(id)
    if scenario == "accepted_partial" and index == 2 and failIndex2Once then
        failIndex2Once = false
        return false
    end
    if scenario == "accepted_stale" and not allowGlass then
        return false
    end
    if scenario == "accepted_never" then
        return false
    end
    board[index] = id
    return true
end
local function loadList()
    if scenario == "missing" then
        return { drinks = { { id = 2302, name = "Valid Unrelated", alcohol = 2 } } }
    elseif scenario == "rejected" or scenario == "rejected_silent" then
        return { drinks = {
            { id = 2301, name = "Colliding Starter", alcohol = 7 },
            { id = 2302, name = "Valid Unrelated", alcohol = 2 },
        } }
    elseif scenario == "rejected_malformed" then
        return { drinks = {
            42,
            { id = 2301, name = "Colliding Starter", alcohol = 7 },
            { id = 2302, name = "Valid Unrelated", alcohol = 2 },
        } }
    elseif scenario == "accepted_malformed" then
        return { drinks = {
            42,
            { id = 2301, name = "Unique Starter", alcohol = 7 },
            { id = 2302, name = "Valid Unrelated", alcohol = 2 },
        } }
    elseif scenario == "accepted_empty" then
        return { drinks = {} }
    elseif scenario == "accepted_error" then
        return nil, "no drinks file"
    end
    return { drinks = {
        { id = 2301, name = "Unique Starter", alcohol = 7 },
        { id = 2302, name = "Valid Unrelated", alcohol = 2 },
    } }
end
Mod = {
    apiVersion = "1.5.0",
    log = logTable(),
    requireFeature = function(id) return true, nil end,
    addDrink = addDrink,
    game = {
        loadData = function(rel) return loadList() end,
        on = function(event, fn)
            local list = handlers[event]
            if not list then list = {}; handlers[event] = list end
            list[#list + 1] = fn
            return function() end
        end,
    },
    battle = { modifyGlass = modifyGlass },
    delay = function(seconds, fn, opts)
        delayTotal = delayTotal + 1
        delays[#delays + 1] = { seconds = seconds, fn = fn }
        return true
    end,
    ui = { toast = function(text) toasts[#toasts + 1] = tostring(text) end },
}
-- Existing colliding drink owner's consume effect, registered before the starter.
handlers.drink[#handlers.drink + 1] = function(event)
    if event.who ~= "player" then return end
    for _, drink in ipairs(event.drinks or {}) do
        if drink.id == 2301 then ownerToasts[#ownerToasts + 1] = tostring(drink.name) end
    end
end
local function fire(event, ...)
    local list = handlers[event] or {}
    for i = 1, #list do list[i](...) end
end
local function runDelays()
    local pending = delays
    delays = {}
    for i = 1, #pending do pending[i].fn() end
end
assert(loadfile(arg[1]))()
local drinkEvent = { who = "player", drinks = { { id = 2301, name = "Colliding Starter", alcohol = 7 } } }
if scenario == "rejected" or scenario == "rejected_malformed" or scenario == "rejected_silent" or scenario == "missing" then
    fire("phase", "PlayDrinkToBoard")
    fire("phase", "SelectGlassPlayer")
    fire("phase", "ShuffleDrinksOnBoard")
    runDelays()
    runDelays()
    fire("drink", drinkEvent)
    fire("drink", { who = "fam", drinks = drinkEvent.drinks })
elseif scenario == "accepted_partial" then
    fire("phase", "PlayDrinkToBoard")
    runDelays()
    fire("drink", drinkEvent)
    fire("drink", { who = "fam", drinks = drinkEvent.drinks })
    fire("drink", { who = "player", drinks = { { id = 2302, name = "Valid Unrelated", alcohol = 2 } } })
elseif scenario == "accepted_stale" then
    fire("phase", "PlayDrinkToBoard")
    allowGlass = true
    fire("phase", "ShuffleDrinksOnBoard")
    runDelays()
    fire("drink", drinkEvent)
    fire("drink", { who = "fam", drinks = drinkEvent.drinks })
elseif scenario == "accepted" or scenario == "accepted_malformed" then
    fire("phase", "PlayDrinkToBoard")
    runDelays()
    fire("drink", drinkEvent)
    fire("drink", { who = "fam", drinks = drinkEvent.drinks })
    fire("drink", { who = "player", drinks = { { id = 2302, name = "Valid Unrelated", alcohol = 2 } } })
elseif scenario == "accepted_never" then
    fire("phase", "PlayDrinkToBoard")
    while #delays > 0 do runDelays() end
elseif scenario == "accepted_empty" or scenario == "accepted_error" then
    fire("phase", "PlayDrinkToBoard")
    runDelays()
    fire("drink", drinkEvent)
end
for i = 1, #messages do print("LOG=" .. messages[i]) end
print("ADDED=" .. table.concat(added, ","))
print("REJECTED=" .. table.concat(rejected, ","))
print("PLACED=" .. table.concat(placed, ","))
print("GLASS_CALLS=" .. glassCalls)
print("DELAYS=" .. delayTotal)
print("TOASTS=" .. table.concat(toasts, "|"))
print("OWNER_TOASTS=" .. table.concat(ownerToasts, "|"))
print("PHASE_HANDLERS=" .. #(handlers.phase or {}))
print("DRINK_HANDLERS=" .. #(handlers.drink or {}))
for i = 1, 3 do print("BOARD" .. i .. "=" .. tostring(board[i])) end
'''

    def _generate_main(self, root: Path) -> str:
        result = run(
            "create-mod",
            "--root",
            str(root),
            "--yes",
            "--name",
            "Collision Brew",
            "--template",
            "drink",
            "--drink-name",
            "Starter Sip",
            "--drink-id",
            "2301",
            "--drink-alcohol",
            "7",
            "--drink-effect",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        mod_dir = root / "mods" / "Collision_Brew"
        main = (mod_dir / "main.lua").read_text(encoding="utf-8")
        readme = (mod_dir / "README.md").read_text(encoding="utf-8")
        return main, readme

    def _run_driver(self, script_text: str, scenario: str) -> dict[str, object]:
        with tempfile.TemporaryDirectory() as tmp:
            script = Path(tmp) / "main.lua"
            script.write_text(script_text, encoding="utf-8")
            result = subprocess.run(
                ["lua", "-", str(script), scenario],
                input=self.DRIVER,
                text=True,
                capture_output=True,
                timeout=5,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
        data: dict[str, object] = {"logs": []}
        for line in result.stdout.splitlines():
            if line.startswith("LOG="):
                data["logs"].append(line[4:])
            elif "=" in line:
                key, value = line.split("=", 1)
                data[key] = value
        return data

    def test_rejected_target_id_gates_board_retries_and_consume_effect(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, readme = self._generate_main(Path(tmp) / "workspace")
        data = self._run_driver(main, "rejected")
        self.assertEqual(data["ADDED"], "2302", "unrelated definitions must still register")
        self.assertEqual(data["REJECTED"], "2301")
        self.assertEqual(data["GLASS_CALLS"], "0", "rejected target must not write any board glass")
        self.assertEqual(data["DELAYS"], "0", "rejected target must not schedule delayed retries")
        self.assertEqual(data["TOASTS"], "", "our consume effect must stay inactive on rejection")
        self.assertEqual(data["OWNER_TOASTS"], "Colliding Starter", "owner consume effect must still run")
        self.assertEqual(data["BOARD1"], "2301")
        self.assertEqual(data["BOARD2"], "2302")
        self.assertEqual(data["BOARD3"], "2301")
        self.assertEqual(data["PHASE_HANDLERS"], "1", "phase handler stays harmless when target is rejected")
        self.assertEqual(data["DRINK_HANDLERS"], "1", "only the existing owner subscribes to consume")
        logs = "\n".join(data["logs"])
        self.assertIn("2301", logs)
        self.assertIn("already used by mod Owner", logs)
        self.assertIn("Change DRINK_ID in main.lua", logs)
        self.assertIn("drinks.json", logs)
        self.assertIn("skipped", logs)
        self.assertIn("skips board placement, delayed retries and the consume effect", readme)
        self.assertIn("Change `DRINK_ID` in `main.lua`", readme)

    def test_rejected_target_keeps_unrelated_definitions_after_malformed_entry(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, _ = self._generate_main(Path(tmp) / "workspace")
        data = self._run_driver(main, "rejected_malformed")
        self.assertEqual(data["ADDED"], "2302", "malformed entry must not abort following valid definitions")
        self.assertEqual(data["REJECTED"], "42,2301")
        self.assertEqual(data["GLASS_CALLS"], "0")
        self.assertEqual(data["DELAYS"], "0")
        self.assertEqual(data["TOASTS"], "")
        self.assertEqual(data["OWNER_TOASTS"], "Colliding Starter")
        self.assertEqual(data["PHASE_HANDLERS"], "1")
        self.assertEqual(data["DRINK_HANDLERS"], "1")
        logs = "\n".join(data["logs"])
        self.assertIn("entry #1", logs)
        self.assertIn("drink definition must be a table", logs)
        self.assertIn("already used by mod Owner", logs)

    def test_silent_rejection_is_reported_as_rejected_not_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, _ = self._generate_main(Path(tmp) / "workspace")
        data = self._run_driver(main, "rejected_silent")
        self.assertEqual(data["ADDED"], "2302")
        self.assertEqual(data["GLASS_CALLS"], "0")
        self.assertEqual(data["DELAYS"], "0")
        self.assertEqual(data["TOASTS"], "")
        self.assertEqual(data["OWNER_TOASTS"], "Colliding Starter")
        logs = "\n".join(data["logs"])
        self.assertIn("Mod.addDrink rejected it", logs)
        self.assertNotIn("no matching entry", logs)

    def test_missing_target_id_gates_board_retries_and_consume_effect(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, _ = self._generate_main(Path(tmp) / "workspace")
        data = self._run_driver(main, "missing")
        self.assertEqual(data["ADDED"], "2302")
        self.assertEqual(data["GLASS_CALLS"], "0")
        self.assertEqual(data["DELAYS"], "0")
        self.assertEqual(data["TOASTS"], "")
        self.assertEqual(data["OWNER_TOASTS"], "Colliding Starter")
        self.assertEqual(data["PHASE_HANDLERS"], "1")
        self.assertEqual(data["DRINK_HANDLERS"], "1")
        logs = "\n".join(data["logs"])
        self.assertIn("2301", logs)
        self.assertIn("not registered", logs)
        self.assertIn("no matching entry", logs)
        self.assertIn("Change DRINK_ID in main.lua", logs)

    def test_accepted_target_places_retries_consumes_and_keeps_unrelated_definitions(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, _ = self._generate_main(Path(tmp) / "workspace")
        data = self._run_driver(main, "accepted_partial")
        self.assertEqual(data["ADDED"], "2301,2302")
        self.assertEqual(data["GLASS_CALLS"], "6", "first partial placement then one retry")
        self.assertEqual(data["PLACED"], "1:2301,2:2301,3:2301,1:2301,2:2301,3:2301")
        self.assertEqual(data["DELAYS"], "1")
        self.assertEqual(data["BOARD1"], "2301")
        self.assertEqual(data["BOARD2"], "2301")
        self.assertEqual(data["BOARD3"], "2301")
        self.assertEqual(data["TOASTS"], "You drank Colliding Starter!")
        self.assertEqual(data["OWNER_TOASTS"], "Colliding Starter")
        self.assertEqual(data["PHASE_HANDLERS"], "1")
        self.assertEqual(data["DRINK_HANDLERS"], "2")

    def test_zero_target_definitions_and_unreadable_data_do_not_place(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, _ = self._generate_main(Path(tmp) / "workspace")
        empty = self._run_driver(main, "accepted_empty")
        self.assertEqual(empty["ADDED"], "")
        self.assertEqual(empty["GLASS_CALLS"], "0")
        self.assertEqual(empty["DELAYS"], "0")
        self.assertEqual(empty["TOASTS"], "")
        self.assertEqual(empty["OWNER_TOASTS"], "Colliding Starter")
        self.assertEqual(empty["PHASE_HANDLERS"], "1")
        self.assertEqual(empty["DRINK_HANDLERS"], "1")
        empty_logs = "\n".join(empty["logs"])
        self.assertIn("no matching entry", empty_logs)
        self.assertIn("Change DRINK_ID in main.lua", empty_logs)
        broken = self._run_driver(main, "accepted_error")
        self.assertEqual(broken["GLASS_CALLS"], "0")
        self.assertEqual(broken["DELAYS"], "0")
        self.assertEqual(broken["TOASTS"], "")
        self.assertEqual(broken["PHASE_HANDLERS"], "0")
        self.assertEqual(broken["DRINK_HANDLERS"], "1")
        self.assertIn("could not read drinks.json: no drinks file", "\n".join(broken["logs"]))

    def test_accepted_target_ignores_stale_delayed_retry_and_bounds_attempts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, _ = self._generate_main(Path(tmp) / "workspace")
        stale = self._run_driver(main, "accepted_stale")
        self.assertEqual(stale["ADDED"], "2301,2302")
        self.assertEqual(stale["GLASS_CALLS"], "6", "stale timer must not retry after a newer phase")
        self.assertEqual(stale["DELAYS"], "1")
        self.assertEqual(stale["BOARD1"], "2301")
        self.assertEqual(stale["BOARD2"], "2301")
        self.assertEqual(stale["BOARD3"], "2301")
        never = self._run_driver(main, "accepted_never")
        self.assertEqual(never["GLASS_CALLS"], "63", "at most 21 placement attempts (0..20)")
        self.assertIn("could not place drink 2301 on the board", "\n".join(never["logs"]))

    def test_accepted_target_with_malformed_entry_still_places_and_toasts(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            main, _ = self._generate_main(Path(tmp) / "workspace")
        data = self._run_driver(main, "accepted_malformed")
        self.assertEqual(data["ADDED"], "2301,2302", "malformed entry must not abort valid definitions")
        self.assertEqual(data["REJECTED"], "42")
        self.assertEqual(data["GLASS_CALLS"], "3")
        self.assertEqual(data["BOARD1"], "2301")
        self.assertEqual(data["BOARD2"], "2301")
        self.assertEqual(data["BOARD3"], "2301")
        self.assertEqual(data["TOASTS"], "You drank Colliding Starter!")
        logs = "\n".join(data["logs"])
        self.assertIn("entry #1", logs)
        self.assertIn("drink definition must be a table", logs)


if __name__ == "__main__":
    unittest.main()
