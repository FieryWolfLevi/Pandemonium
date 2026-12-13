#!/usr/bin/env python3
"""Offline & synthetic tests for B03-B05 discovery, snapshot, diff, and index tools."""

from __future__ import annotations

import copy
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "modders-tools" / "discovery"))

import build_snapshot  # noqa: E402
import diff_snapshots  # noqa: E402
import generate_sdk  # noqa: E402
import index_snapshot  # noqa: E402
import usmap  # noqa: E402


def _prop(
    name: str,
    kind: str,
    offset: int,
    size: int = 4,
    *,
    array_dim: int = 1,
    flags: int = 0x4,
    type_node: dict | None = None,
) -> dict:
    return {
        "name": name,
        "kind": kind,
        "offset": offset,
        "offset_hex": f"0x{offset:x}",
        "size": size,
        "array_dim": array_dim,
        "flags": flags,
        "flags_hex": f"0x{flags:x}",
        "inner": (type_node or {}).get("inner"),
        "key": (type_node or {}).get("inner") if (type_node or {}).get("kind") == "MapProperty" else None,
        "value": (type_node or {}).get("value"),
        "struct": (type_node or {}).get("struct"),
        "enum": (type_node or {}).get("enum"),
        "type": type_node
        or {
            "kind": kind,
            "inner": None,
            "value": None,
            "struct": None,
            "enum": None,
        },
    }


def _func(
    name: str,
    *,
    flags: int = 0x04020401,
    params: list[dict] | None = None,
    ret: dict | None = None,
    parms_size: int = 16,
) -> dict:
    plist = params or []
    return {
        "name": name,
        "flags": flags,
        "flags_hex": f"0x{flags:x}",
        "num_parms": len(plist) + (1 if ret else 0),
        "parms_size": parms_size,
        "params": plist,
        "return": ret,
    }


def _make_synthetic_raw(root: Path) -> tuple[Path, Path]:
    raw = root / "raw"
    title_scopes = raw / "title" / "scopes"
    battle_scopes = raw / "battle" / "scopes"
    (title_scopes / "bp_board").mkdir(parents=True)
    (title_scopes / "Script_Bacchus").mkdir(parents=True)
    (battle_scopes / "bp_board").mkdir(parents=True)
    (battle_scopes / "Game_Bacchus_Gameplay").mkdir(parents=True)

    script_pkg = {
        "package": "/Script/Bacchus",
        "classes": [
            {
                "name": "BCS_Board",
                "path": "/Script/Bacchus.BCS_Board",
                "kind": "class",
                "super": "Actor",
                "properties": [
                    _prop("MaxAlcohol", "IntProperty", 0x2A0, 4),
                    _prop(
                        "OnBoardUpdated",
                        "MulticastInlineDelegateProperty",
                        0x2A8,
                        16,
                    ),
                    _prop(
                        "DrinkMap",
                        "MapProperty",
                        0x2B8,
                        80,
                        type_node={
                            "kind": "MapProperty",
                            "inner": {"kind": "IntProperty", "inner": None, "value": None, "struct": None, "enum": None},
                            "value": {"kind": "StructProperty", "inner": None, "value": None, "struct": "BCS_DrinkEntry", "enum": None},
                            "struct": None,
                            "enum": None,
                        },
                    ),
                ],
                "functions": [
                    _func(
                        "AddAlcohol",
                        params=[_prop("Amount", "IntProperty", 0, 4, flags=0x80)],
                        ret=_prop("ReturnValue", "BoolProperty", 4, 1, flags=0x400),
                        parms_size=8,
                    )
                ],
            },
            {
                "name": "Actor",
                "path": "/Script/Engine.Actor",
                "kind": "class",
                "super": "Object",
                "properties": [_prop("bHidden", "BoolProperty", 0x58, 1)],
                "functions": [],
            },
            {
                "name": "Object",
                "path": "/Script/CoreUObject.Object",
                "kind": "class",
                "super": None,
                "properties": [],
                "functions": [],
            },
        ],
        "structs": [
            {
                "name": "BCS_DrinkEntry",
                "path": "/Script/Bacchus.BCS_DrinkEntry",
                "kind": "struct",
                "super": None,
                "properties": [
                    _prop("DrinkId", "IntProperty", 0x0, 4),
                    _prop(
                        "Phase",
                        "EnumProperty",
                        0x4,
                        1,
                        type_node={
                            "kind": "EnumProperty",
                            "inner": {"kind": "ByteProperty", "inner": None, "value": None, "struct": None, "enum": None},
                            "value": None,
                            "struct": None,
                            "enum": "EGamePhase",
                        },
                    ),
                ],
                "functions": [],
            }
        ],
        "enums": [
            {
                "name": "EGamePhase",
                "path": "/Script/Bacchus.EGamePhase",
                "values": {"DrawCard": 0, "SelectGlass": 1, "Drink": 2},
            },
            {
                "name": "EEmptyEnum",
                "path": "/Script/Bacchus.EEmptyEnum",
                "values": {},
            },
        ],
    }

    bp_board_pkg = {
        "package": "/Game/Bacchus/Gameplay/MainGame/ScoreBoard/BP_Board",
        "classes": [
            {
                "name": "BP_Board_C",
                "path": "/Game/Bacchus/Gameplay/MainGame/ScoreBoard/BP_Board.BP_Board_C",
                "kind": "class",
                "super": "BCS_Board",
                "properties": [
                    _prop("RuleIcon_Right", "ObjectProperty", 0x898, 8),
                    _prop(
                        "OnEyeShown",
                        "MulticastInlineDelegateProperty",
                        0x8B0,
                        16,
                    ),
                    _prop("MysteryField", "UnknownProperty", 0x8C0, 8, type_node={"kind": "Unknown", "inner": None, "value": None, "struct": None, "enum": None}),
                ],
                "functions": [
                    _func(
                        "OnEyeShown__DelegateSignature",
                        flags=0x0C120000,
                        params=[_prop("Index", "IntProperty", 0, 4, flags=0x80)],
                        parms_size=4,
                    ),
                    _func(
                        "ShowScore",
                        flags=0x04020000,
                        params=[_prop("Score", "IntProperty", 0, 4, flags=0x80)],
                        parms_size=4,
                    ),
                ],
            }
        ],
        "structs": [],
        "enums": [],
    }

    extra_battle_pkg = {
        "package": "/Game/Bacchus/Gameplay/Prop/Glass/BP_Glass",
        "classes": [
            {
                "name": "BP_Glass_C",
                "path": "/Game/Bacchus/Gameplay/Prop/Glass/BP_Glass.BP_Glass_C",
                "kind": "class",
                "super": "Actor",
                "properties": [_prop("Alcohol", "IntProperty", 0x300, 4)],
                "functions": [],
            }
        ],
        "structs": [],
        "enums": [],
    }

    (title_scopes / "bp_board" / "BP_Board.json").write_text(json.dumps(bp_board_pkg), encoding="utf-8")
    (title_scopes / "Script_Bacchus" / "Script_Bacchus.json").write_text(json.dumps(script_pkg), encoding="utf-8")
    (battle_scopes / "bp_board" / "BP_Board.json").write_text(json.dumps(bp_board_pkg), encoding="utf-8")
    (battle_scopes / "Game_Bacchus_Gameplay" / "BP_Glass.json").write_text(json.dumps(extra_battle_pkg), encoding="utf-8")

    # Write per-scope valid usmaps and manifests.
    (title_scopes / "bp_board" / "reflection.usmap").write_bytes(usmap.write_usmap(bp_board_pkg))
    (title_scopes / "Script_Bacchus" / "reflection.usmap").write_bytes(usmap.write_usmap(script_pkg))
    (battle_scopes / "bp_board" / "reflection.usmap").write_bytes(usmap.write_usmap(bp_board_pkg))
    (battle_scopes / "Game_Bacchus_Gameplay" / "reflection.usmap").write_bytes(usmap.write_usmap(extra_battle_pkg))

    for pdir, phase, scope_names in (
        (raw / "title", "title", ["bp_board", "Script_Bacchus"]),
        (raw / "battle", "battle", ["bp_board", "Game_Bacchus_Gameplay"]),
    ):
        (pdir / "scopes_manifest.json").write_text(
            json.dumps(
                {
                    "phase": phase,
                    "scopes": [
                        {"id": sid, "filter": "/" + sid, "solo": True, "ok": True, "packages": 1, "classes": 1, "structs": 0, "enums": 0, "elapsed_ms": 12.5, "error": None}
                        for sid in scope_names
                    ],
                }
            ),
            encoding="utf-8",
        )
        (pdir / "probe_meta.json").write_text(
            json.dumps({"phase": phase, "watchdogs": 0, "crash_marker": False, "scopes_failed": 0}),
            encoding="utf-8",
        )
        (pdir / "offsets.json").write_text(
            json.dumps(
                {
                    "rvas": {"ProcessEvent": 0x123400, "GMalloc": 0x456700, "GUObjectArray": 0x789000},
                    "layouts": {"UObject.Class": 0x10, "UStruct.SuperStruct": 0x40, "FProperty.Offset_Internal": 0x44},
                }
            ),
            encoding="utf-8",
        )

    (raw / "extraction_summary.json").write_text(
        json.dumps({"status": "passed", "exe_sha256": "deadbeef" * 8, "loader_sha256": "cafebabe" * 8}),
        encoding="utf-8",
    )

    assets = root / "assets_export"
    content = assets / "PUKEY_GODDESS_SHOT_TRICK" / "Content" / "Bacchus"
    (content / "Gameplay" / "MainGame" / "ScoreBoard").mkdir(parents=True)
    (content / "Gameplay" / "MainGame" / "ScoreBoard" / "BP_Board.uasset").write_bytes(b"uasset")
    (content / "Gameplay" / "MainGame" / "ScoreBoard" / "BP_Board.uexp").write_bytes(b"uexp")
    (content / "Gameplay" / "Rooms" / "Overkill").mkdir(parents=True)
    (content / "Gameplay" / "Rooms" / "Overkill" / "BP_OverkillRoom.uasset").write_bytes(b"uasset")
    (content / "Art" / "UI").mkdir(parents=True)
    (content / "Art" / "UI" / "Logo.png").write_bytes(b"png")
    return raw, assets


class UsmapTests(unittest.TestCase):
    def test_roundtrip_v0_and_v1_all_property_shapes(self) -> None:
        dump = {
            "packages": [
                {
                    "package": "/Script/Test",
                    "classes": [
                        {
                            "name": "TestClass",
                            "path": "/Script/Test.TestClass",
                            "kind": "class",
                            "super": "BaseClass",
                            "properties": [
                                _prop("Flag", "BoolProperty", 0x10, 1),
                                _prop("Items", "ArrayProperty", 0x18, 16, type_node={"kind": "ArrayProperty", "inner": {"kind": "IntProperty", "inner": None, "value": None, "struct": None, "enum": None}, "value": None, "struct": None, "enum": None}),
                                _prop("Lookup", "MapProperty", 0x28, 80, type_node={"kind": "MapProperty", "inner": {"kind": "NameProperty", "inner": None, "value": None, "struct": None, "enum": None}, "value": {"kind": "StructProperty", "inner": None, "value": None, "struct": "Vec", "enum": None}, "struct": None, "enum": None}),
                                _prop("Tags", "SetProperty", 0x78, 80, type_node={"kind": "SetProperty", "inner": {"kind": "EnumProperty", "inner": {"kind": "ByteProperty", "inner": None, "value": None, "struct": None, "enum": None}, "value": None, "struct": None, "enum": "EMode"}, "value": None, "struct": None, "enum": None}),
                                _prop("Pair", "FloatProperty", 0xC8, 4, array_dim=2),
                            ],
                            "functions": [],
                        }
                    ],
                    "structs": [
                        {"name": "Vec", "path": "/Script/Test.Vec", "kind": "struct", "super": None, "properties": [_prop("X", "DoubleProperty", 0, 8)], "functions": []}
                    ],
                    "enums": [
                        {"name": "EMode", "path": "/Script/Test.EMode", "values": {"Off": 0, "On": 1}}
                    ],
                }
            ]
        }
        for ver in (0, 1):
            blob = usmap.write_usmap(dump, version=ver)
            parsed = usmap.read_usmap(blob)
            self.assertEqual(parsed["version"], ver)
            self.assertEqual(parsed["enums"], {"EMode": ["Off", "On"]})
            self.assertIn("TestClass", parsed["structs"])
            tc = parsed["structs"]["TestClass"]
            self.assertEqual(tc["super"], "BaseClass")
            self.assertEqual(tc["prop_count"], 6)  # 4 + array_dim 2
            self.assertEqual(tc["serializable_count"], 5)
            self.assertEqual(tc["properties"][3]["type"]["inner"]["enum"], "EMode")

    def test_rejects_corrupt_usmap(self) -> None:
        with self.assertRaises(usmap.UsmapError):
            usmap.read_usmap(b"BAD!")
        valid = bytearray(usmap.write_usmap({"classes": [], "structs": [], "enums": []}))
        valid[0] = 0xFF
        with self.assertRaises(usmap.UsmapError):
            usmap.read_usmap(bytes(valid))


class SnapshotAndOmissionTests(unittest.TestCase):
    def test_snapshot_builder_and_omission_report(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw, assets = _make_synthetic_raw(root)
            snap_dir = root / "snap_v1"
            manifest = build_snapshot.build_snapshot(raw, snap_dir, assets_dir=assets, version_id="1.0.1-test")
            self.assertTrue(manifest["extraction"]["bp_board_isolated"])
            self.assertEqual(manifest["counts"]["packages"], 3)
            self.assertEqual(manifest["counts"]["classes"], 5)
            self.assertEqual(manifest["counts"]["structs"], 1)
            self.assertEqual(manifest["counts"]["enums"], 2)

            snap = json.loads((snap_dir / "snapshot.json").read_text(encoding="utf-8"))
            bp = snap["classes"]["/Game/Bacchus/Gameplay/MainGame/ScoreBoard/BP_Board.BP_Board_C"]
            self.assertEqual(bp["inheritance_chain"], ["BP_Board_C", "BCS_Board", "Actor", "Object"])
            self.assertEqual(bp["delegates"][0]["signature_resolved"], True)
            self.assertEqual(bp["delegates"][0]["signature_function"], "OnEyeShown__DelegateSignature")

            omissions = json.loads((snap_dir / "omissions.json").read_text(encoding="utf-8"))
            self.assertTrue(omissions["bp_board_status"]["extracted"])
            self.assertEqual(omissions["unloaded_game_packages"], ["/Game/Bacchus/Gameplay/Rooms/Overkill/BP_OverkillRoom"])
            self.assertEqual(omissions["summary"]["delegate_signatures_omitted"], 1)  # BCS_Board.OnBoardUpdated
            self.assertEqual(omissions["summary"]["unknown_property_types"], 1)  # BP_Board_C.MysteryField
            self.assertEqual(omissions["summary"]["empty_enums"], 1)  # EEmptyEnum

            uinfo = usmap.validate_usmap_file(snap_dir / "snapshot.usmap")
            self.assertEqual(uinfo["structs"], 6)
            self.assertEqual(uinfo["enums"], 2)


class PatchDiffTests(unittest.TestCase):
    def test_clean_diff_and_synthetic_patch_drift(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw, assets = _make_synthetic_raw(root)
            old_dir = root / "snap_old"
            new_dir = root / "snap_new"
            build_snapshot.build_snapshot(raw, old_dir, assets_dir=assets, version_id="1.0.1-old")
            build_snapshot.build_snapshot(raw, new_dir, assets_dir=assets, version_id="1.0.1-old")

            clean = diff_snapshots.diff_snapshots(old_dir, new_dir)
            self.assertTrue(clean["clean"])
            self.assertFalse(clean["has_breaking"])

            # Mutate new_dir snapshot + usmap to simulate all 4 patch-drift classes:
            # 1) broken signatures, 2) broken offsets, 3) broken names, 4) broken caches.
            snap = json.loads((new_dir / "snapshot.json").read_text(encoding="utf-8"))
            snap["version"]["exe_sha256"] = "11111111" * 8
            snap["cache"]["offsets"]["rvas"]["ProcessEvent"] = 0x999999
            snap["cache"]["offsets"]["layouts"]["UObject.Class"] = 0x18

            bcs = snap["classes"]["/Script/Bacchus.BCS_Board"]
            # Offset drift on MaxAlcohol.
            bcs["properties"][0]["offset"] = 0x2C0
            bcs["properties"][0]["offset_hex"] = "0x2c0"
            # Signature drift on AddAlcohol (changed param type + return type + parms_size).
            bcs["functions"][0]["parms_size"] = 12
            bcs["functions"][0]["params"][0]["type"]["kind"] = "FloatProperty"
            bcs["functions"][0]["params"][0]["kind"] = "FloatProperty"
            bcs["functions"][0]["return"]["type"]["kind"] = "IntProperty"
            bcs["functions"][0]["return"]["size"] = 4

            # Broken name / inheritance + enum value drift + removed asset.
            bp = snap["classes"]["/Game/Bacchus/Gameplay/MainGame/ScoreBoard/BP_Board.BP_Board_C"]
            bp["super"] = "Pawn"
            bp["functions"] = [f for f in bp["functions"] if f["name"] != "ShowScore"]
            snap["enums"]["/Script/Bacchus.EGamePhase"]["values"]["Drink"] = 9

            snap["assets"] = [a for a in snap["assets"] if a["name"] != "Logo"]

            # Corrupt usmap checksum cache intentionally by rewriting snapshot.usmap with drifted struct.
            drifted_pkg = copy.deepcopy(snap["packages"])
            for p in drifted_pkg:
                for c in p.get("classes", []):
                    if c["name"] == "BP_Board_C":
                        c["super"] = "Pawn"
            (new_dir / "snapshot.usmap").write_bytes(usmap.write_usmap({"packages": drifted_pkg}))
            (new_dir / "snapshot.json").write_text(json.dumps(snap, indent=2), encoding="utf-8")

            drift = diff_snapshots.diff_snapshots(old_dir, new_dir)
            self.assertFalse(drift["clean"])
            self.assertTrue(drift["has_breaking"])
            cats = drift["summary"]["by_category"]
            self.assertGreater(cats["signature"], 0)
            self.assertGreater(cats["offset"], 0)
            self.assertGreater(cats["name"], 0)
            self.assertGreater(cats["cache"], 0)

            kinds = {f["kind"] for f in drift["findings"]}
            self.assertIn("function_removed", kinds)
            self.assertIn("function_param_signature_changed", kinds)
            self.assertIn("function_return_changed", kinds)
            self.assertIn("property_offset_changed", kinds)
            self.assertIn("super_changed", kinds)
            self.assertIn("enum_value_changed", kinds)
            self.assertIn("asset_removed", kinds)
            self.assertIn("cache_entry_changed", kinds)
            self.assertIn("usmap_cache_checksum_mismatch", kinds)
            self.assertIn("usmap_super_changed", kinds)


class PrivateIndexTests(unittest.TestCase):
    def test_refuses_repo_path(self) -> None:
        with self.assertRaises(ValueError):
            index_snapshot.ensure_outside_repo(Path("/tmp/pandemonium/repo/discovery.sqlite"))

    def test_build_and_query_index(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw, assets = _make_synthetic_raw(root)
            snap_dir = root / "snap"
            build_snapshot.build_snapshot(raw, snap_dir, assets_dir=assets, version_id="1.0.1-idx")
            db = root / "private_index" / "discovery.sqlite"
            built = index_snapshot.build_index(snap_dir, db)
            self.assertGreater(built["total_symbols"], 10)

            # Search BP_Board class.
            r1 = index_snapshot.query_index(db, q="BP_Board_C", kind="class")
            self.assertEqual(r1["results"][0]["name"], "BP_Board_C")
            self.assertEqual(r1["results"][0]["owner"], "BCS_Board")

            # Search property by offset.
            r2 = index_snapshot.query_index(db, kind="property", offset=0x898)
            self.assertEqual([x["name"] for x in r2["results"]], ["RuleIcon_Right"])

            # Search function & param.
            r3 = index_snapshot.query_index(db, q="AddAlcohol", kind="function")
            self.assertEqual(r3["results"][0]["owner"], "BCS_Board")

            # Inheritance ancestors & subclasses.
            anc = index_snapshot.query_index(db, ancestors_of="BP_Board_C")
            self.assertEqual([x["ancestor_name"] for x in anc["results"]], ["BP_Board_C", "BCS_Board", "Actor", "Object"])
            sub = index_snapshot.query_index(db, subclasses_of="Actor")
            sub_names = {x["class_name"] for x in sub["results"]}
            self.assertEqual(sub_names, {"BCS_Board", "BP_Board_C", "BP_Glass_C"})

            # Delegates, assets, omissions.
            dels = index_snapshot.query_index(db, kind="delegate", owner="BP_Board_C")
            self.assertEqual(dels["results"][0]["name"], "OnEyeShown")
            assets_q = index_snapshot.query_index(db, q="Logo", kind="asset")
            self.assertEqual(assets_q["results"][0]["type_repr"], ".png")
            om = index_snapshot.query_index(db, q="BP_OverkillRoom", kind="omission")
            self.assertEqual(om["count"], 1)

    def test_compressed_snapshot_roundtrip_diff_and_index(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw, assets = _make_synthetic_raw(root)
            snap_dir = root / "snap_gz"
            manifest = build_snapshot.build_snapshot(
                raw, snap_dir, assets_dir=assets, version_id="1.0.1-gz", compress_json=True
            )
            self.assertTrue((snap_dir / "snapshot.json.gz").is_file())
            self.assertEqual(manifest["files"]["snapshot_json"], "snapshot.json.gz")

            clean = diff_snapshots.diff_snapshots(snap_dir, snap_dir)
            self.assertTrue(clean["clean"])

            db = root / "idx_gz" / "discovery.sqlite"
            built = index_snapshot.build_index(snap_dir, db)
            self.assertGreater(built["total_symbols"], 10)
            res = index_snapshot.query_index(db, q="BP_Board_C", kind="class")
            self.assertEqual(res["count"], 1)


class LocalSdkTests(unittest.TestCase):
    def test_synthetic_snapshot_and_index_emit_luals(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            raw, assets = _make_synthetic_raw(root)
            snap_dir = root / "snapshot"
            build_snapshot.build_snapshot(raw, snap_dir, assets_dir=assets, version_id="sdk-test")
            snap = generate_sdk.read_snapshot(snap_dir / "snapshot.json")
            out = root / "sdk-snapshot"
            counts = generate_sdk.generate(snap, out, "/Script/Bacchus")
            self.assertEqual(counts, {"packages": 1, "classes": 3, "structs": 1, "enums": 2})
            lua = (out / "Script_Bacchus.lua").read_text(encoding="utf-8")
            self.assertIn("---@class BCS_Board : Actor", lua)
            self.assertIn("---@field MaxAlcohol integer", lua)
            self.assertIn("---@param Amount integer", lua)
            self.assertIn("---@return boolean", lua)
            self.assertIn("---@enum EGamePhase", lua)
            self.assertIn("DrawCard = 0", lua)
            # Basic syntax check: generated declarations are deliberately plain Lua.
            import shutil, subprocess
            if shutil.which("luac"):
                check = subprocess.run(["luac", "-p", str(out / "Script_Bacchus.lua")], capture_output=True, text=True)
                self.assertEqual(check.returncode, 0, check.stderr)

            db = root / "discovery.sqlite"
            index_snapshot.build_index(snap_dir, db)
            indexed_out = root / "sdk-index"
            generate_sdk.generate(generate_sdk.read_snapshot(db), indexed_out, "/Script/Bacchus")
            indexed_lua = (indexed_out / "Script_Bacchus.lua").read_text(encoding="utf-8")
            self.assertIn("---@class BCS_Board : Actor", indexed_lua)
            self.assertIn("---@enum EGamePhase", indexed_lua)
            self.assertIn("---@field DrinkMap table<integer, BCS_DrinkEntry>", indexed_lua)


class ModdersToolsCliUnitTests(unittest.TestCase):
    def test_cli_dispatch_help(self) -> None:
        import subprocess

        cli = ROOT / "modders-tools" / "cli.py"
        for args in (
            ["--help"],
            ["assets", "--help"],
            ["locale", "--help"],
            ["snapshot", "--help"],
            ["index", "--help"],
            ["diff", "--help"],
            ["usmap", "--help"],
            ["sdk", "--help"],
        ):
            res = subprocess.run([sys.executable, str(cli), *args], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, msg=f"CLI failed for {args}: {res.stderr}")


if __name__ == "__main__":
    unittest.main()
