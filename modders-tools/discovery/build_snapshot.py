#!/usr/bin/env python3
"""B04 versioned snapshot builder, `.usmap` unifier, and omission reporter."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import io
import json
import os
import sys
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

DISCOVERY_DIR = Path(__file__).resolve().parent
if str(DISCOVERY_DIR) not in sys.path:
    sys.path.insert(0, str(DISCOVERY_DIR))

import usmap  # type: ignore  # noqa: E402

SCHEMA_VERSION = "1.0.0"

MAX_DUMP_PROPERTIES = 4096
MAX_DUMP_FUNCTIONS = 4096
MAX_DUMP_ENUM_ENTRIES = 65535

FUNC_FLAG_NAMES: tuple[tuple[int, str], ...] = (
    (0x00000001, "Final"),
    (0x00000002, "RequiredAPI"),
    (0x00000004, "BlueprintAuthorityOnly"),
    (0x00000008, "BlueprintCosmetic"),
    (0x00000040, "Net"),
    (0x00000080, "NetReliable"),
    (0x00000100, "NetRequest"),
    (0x00000200, "Exec"),
    (0x00000400, "Native"),
    (0x00000800, "Event"),
    (0x00001000, "NetResponse"),
    (0x00002000, "Static"),
    (0x00004000, "NetMulticast"),
    (0x00010000, "MulticastDelegate"),
    (0x00020000, "Public"),
    (0x00040000, "Private"),
    (0x00080000, "Protected"),
    (0x00100000, "Delegate"),
    (0x00200000, "NetServer"),
    (0x00400000, "HasOutParms"),
    (0x00800000, "HasDefaults"),
    (0x01000000, "NetClient"),
    (0x02000000, "DLLImport"),
    (0x04000000, "BlueprintCallable"),
    (0x08000000, "BlueprintEvent"),
    (0x10000000, "BlueprintPure"),
    (0x20000000, "EditorOnly"),
    (0x40000000, "Const"),
    (0x80000000, "NetValidate"),
)

PROP_FLAG_NAMES: tuple[tuple[int, str], ...] = (
    (0x0000000000000001, "Edit"),
    (0x0000000000000002, "ConstParm"),
    (0x0000000000000004, "BlueprintVisible"),
    (0x0000000000000008, "ExportObject"),
    (0x0000000000000010, "BlueprintReadOnly"),
    (0x0000000000000020, "Net"),
    (0x0000000000000080, "Parm"),
    (0x0000000000000100, "OutParm"),
    (0x0000000000000200, "ZeroConstructor"),
    (0x0000000000000400, "ReturnParm"),
    (0x0000000000000800, "DisableEditOnTemplate"),
    (0x0000000000002000, "Transient"),
    (0x0000000000004000, "Config"),
    (0x0000000000080000, "InstancedReference"),
    (0x0000000008000000, "ReferenceParm"),
    (0x0000000010000000, "BlueprintAssignable"),
    (0x0000000080000000, "NativeAccessSpecifierPublic"),
)

DELEGATE_KINDS = {
    "DelegateProperty",
    "MulticastDelegateProperty",
    "MulticastInlineDelegateProperty",
    "MulticastSparseDelegateProperty",
}


def decode_flags(value: int, table: tuple[tuple[int, str], ...]) -> list[str]:
    return [name for mask, name in table if value & mask]


def _pick_richer_struct(a: dict[str, Any], b: dict[str, Any]) -> dict[str, Any]:
    score_a = (len(a.get("properties", [])), len(a.get("functions", [])))
    score_b = (len(b.get("properties", [])), len(b.get("functions", [])))
    return b if score_b > score_a else a


def _pick_richer_enum(a: dict[str, Any], b: dict[str, Any]) -> dict[str, Any]:
    return b if len(b.get("values") or {}) > len(a.get("values") or {}) else a


def load_raw_capture(raw_dir: Path) -> dict[str, Any]:
    """Load bounded scope JSONs, manifests, and cached offsets from a raw extraction root."""
    packages: dict[str, dict[str, Any]] = {}
    phase_packages: dict[str, set[str]] = defaultdict(set)
    manifests: list[dict[str, Any]] = []
    probe_metas: dict[str, Any] = {}
    offsets_cache: dict[str, Any] | None = None
    usmap_files_checked: list[dict[str, Any]] = []

    extraction_summary_path = raw_dir / "extraction_summary.json"
    extraction_summary = (
        json.loads(extraction_summary_path.read_text(encoding="utf-8"))
        if extraction_summary_path.is_file()
        else None
    )

    # Support either raw_dir/{title,battle}/scopes/... or a flat folder of package JSONs.
    phase_dirs = [d for d in sorted(raw_dir.iterdir()) if d.is_dir() and (d / "scopes").is_dir()]
    if not phase_dirs:
        phase_dirs = [raw_dir]

    for phase_dir in phase_dirs:
        phase_name = phase_dir.name
        mpath = phase_dir / "scopes_manifest.json"
        if mpath.is_file():
            mdata = json.loads(mpath.read_text(encoding="utf-8"))
            manifests.append(mdata)
        pmeta_path = phase_dir / "probe_meta.json"
        if pmeta_path.is_file():
            probe_metas[phase_name] = json.loads(pmeta_path.read_text(encoding="utf-8"))
        offsets_path = phase_dir / "offsets.json"
        if offsets_path.is_file() and offsets_cache is None:
            offsets_cache = json.loads(offsets_path.read_text(encoding="utf-8"))

        scopes_root = phase_dir / "scopes"
        json_files = (
            sorted(scopes_root.rglob("*.json"))
            if scopes_root.is_dir()
            else sorted(phase_dir.glob("*.json"))
        )
        for jf in json_files:
            if jf.name in ("scopes_manifest.json", "probe_meta.json", "offsets.json", "extraction_summary.json"):
                continue
            data = json.loads(jf.read_text(encoding="utf-8"))
            pkg_name = data.get("package")
            if not pkg_name:
                continue
            scope_id = jf.parent.name if scopes_root.is_dir() else phase_name
            phase_packages[phase_name].add(pkg_name)
            entry = packages.setdefault(
                pkg_name,
                {
                    "package": pkg_name,
                    "source_phases": [],
                    "source_scopes": [],
                    "classes": {},
                    "structs": {},
                    "enums": {},
                },
            )
            if phase_name not in entry["source_phases"]:
                entry["source_phases"].append(phase_name)
            if scope_id not in entry["source_scopes"]:
                entry["source_scopes"].append(scope_id)

            for cls in data.get("classes", []):
                key = cls.get("path") or f"{pkg_name}.{cls['name']}"
                if key in entry["classes"]:
                    entry["classes"][key] = _pick_richer_struct(entry["classes"][key], cls)
                else:
                    entry["classes"][key] = cls
            for st in data.get("structs", []):
                key = st.get("path") or f"{pkg_name}.{st['name']}"
                if key in entry["structs"]:
                    entry["structs"][key] = _pick_richer_struct(entry["structs"][key], st)
                else:
                    entry["structs"][key] = st
            for en in data.get("enums", []):
                key = en.get("path") or f"{pkg_name}.{en['name']}"
                if key in entry["enums"]:
                    entry["enums"][key] = _pick_richer_enum(entry["enums"][key], en)
                else:
                    entry["enums"][key] = en

        if scopes_root.is_dir():
            for uf in sorted(scopes_root.rglob("*.usmap")):
                usmap_files_checked.append(usmap.validate_usmap_file(uf))

    merged_packages = []
    for pkg_name in sorted(packages):
        p = packages[pkg_name]
        merged_packages.append(
            {
                "package": pkg_name,
                "source_phases": sorted(p["source_phases"]),
                "source_scopes": sorted(p["source_scopes"]),
                "classes": sorted(p["classes"].values(), key=lambda x: x["name"]),
                "structs": sorted(p["structs"].values(), key=lambda x: x["name"]),
                "enums": sorted(p["enums"].values(), key=lambda x: x["name"]),
            }
        )

    return {
        "packages": merged_packages,
        "phase_packages": {k: sorted(v) for k, v in phase_packages.items()},
        "manifests": manifests,
        "probe_metas": probe_metas,
        "offsets_cache": offsets_cache,
        "extraction_summary": extraction_summary,
        "usmap_scopes_checked": usmap_files_checked,
    }


def _enrich_property(prop: dict[str, Any]) -> dict[str, Any]:
    out = dict(prop)
    out["flag_names"] = decode_flags(int(prop.get("flags", 0)), PROP_FLAG_NAMES)
    return out


def _enrich_function(fn: dict[str, Any]) -> dict[str, Any]:
    out = dict(fn)
    flags = int(fn.get("flags", 0))
    out["flag_names"] = decode_flags(flags, FUNC_FLAG_NAMES)
    out["params"] = [_enrich_property(p) for p in fn.get("params", [])]
    if fn.get("return") is not None:
        out["return"] = _enrich_property(fn["return"])
    return out


def scan_assets_export(
    assets_dir: Path | None,
    loaded_package_names: set[str],
    *,
    project_name: str = "PUKEY_GODDESS_SHOT_TRICK",
) -> tuple[list[dict[str, Any]], dict[str, Any]]:
    """Catalog cooked/converted assets under `assets_dir` and cross-reference loaded packages."""
    if assets_dir is None or not assets_dir.is_dir():
        return [], {"total_files": 0, "uasset_packages": [], "raw_unconverted_uassets": []}

    content_root = assets_dir / project_name / "Content"
    engine_content_root = assets_dir / "Engine" / "Content"

    # Group files by asset stem for Content/ to determine raw vs converted companions.
    stem_exts: dict[Path, set[str]] = defaultdict(set)
    all_files: list[Path] = []
    for dp, _, fs in os.walk(assets_dir):
        for fn in fs:
            if fn.endswith(".pyc"):
                continue
            p = Path(dp) / fn
            all_files.append(p)
            stem_exts[p.with_suffix("")].add(p.suffix.lower())
    all_files.sort()

    assets: list[dict[str, Any]] = []
    uasset_packages: list[str] = []
    raw_unconverted: list[str] = []

    for p in all_files:
        rel = p.relative_to(assets_dir).as_posix()
        ext = p.suffix.lower()
        size = p.stat().st_size
        package_path: str | None = None
        if content_root.is_dir() and p.is_relative_to(content_root):
            sub = p.relative_to(content_root).with_suffix("").as_posix()
            package_path = f"/Game/{sub}"
        elif engine_content_root.is_dir() and p.is_relative_to(engine_content_root):
            sub = p.relative_to(engine_content_root).with_suffix("").as_posix()
            package_path = f"/Engine/{sub}"

        if ext == ".png":
            category = "texture"
        elif ext in (".wav", ".binka", ".ogg"):
            category = "audio"
        elif ext == ".mp4":
            category = "media"
        elif ext in (".locres", ".locmeta"):
            category = "localization"
        elif ext in (".ttf", ".otf", ".ufont"):
            category = "font"
        elif ext == ".json":
            category = "data_json"
        elif ext == ".ini":
            category = "config"
        elif ext == ".umap":
            category = "map"
        elif ext == ".uasset":
            category = "uasset"
        elif ext in (".uexp", ".ubulk", ".uptnl"):
            category = "uasset_payload"
        else:
            category = "other"

        loaded = bool(package_path and package_path in loaded_package_names)
        companions = sorted(stem_exts[p.with_suffix("")])
        assets.append(
            {
                "rel_path": rel,
                "name": p.stem,
                "package_path": package_path,
                "category": category,
                "extension": ext,
                "size": size,
                "companions": companions,
                "loaded_in_reflection": loaded,
            }
        )
        if ext in (".uasset", ".umap") and package_path and package_path.startswith("/Game/"):
            uasset_packages.append(package_path)
            if not any(c in companions for c in (".png", ".wav", ".ogg", ".json")):
                raw_unconverted.append(package_path)

    return assets, {
        "total_files": len(assets),
        "uasset_packages": sorted(set(uasset_packages)),
        "raw_unconverted_uassets": sorted(set(raw_unconverted)),
    }


def _resolve_super_chain(
    record: dict[str, Any],
    by_name: dict[str, list[dict[str, Any]]],
) -> list[str]:
    chain = [record["name"]]
    seen = {record["name"]}
    cur = record.get("super")
    for _ in range(64):
        if not cur or cur in seen:
            break
        chain.append(cur)
        seen.add(cur)
        candidates = by_name.get(cur)
        if not candidates:
            break
        cur = candidates[0].get("super")
    return chain


def build_snapshot(
    raw_dir: Path,
    out_dir: Path,
    *,
    assets_dir: Path | None = None,
    version_id: str | None = None,
    game_version: str = "1.0.1",
    loader_version: str = "1.2.0",
    exe_sha256: str | None = None,
    loader_sha256: str | None = None,
    engine_version: str | None = None,
    offsets_cache_path: Path | None = None,
    compress_json: bool = False,
) -> dict[str, Any]:
    """Build a complete versioned JSON + `.usmap` snapshot and omission report."""
    loaded = load_raw_capture(raw_dir)
    merged_packages = loaded["packages"]
    extraction_summary = loaded["extraction_summary"] or {}
    if not exe_sha256:
        exe_sha256 = extraction_summary.get("exe_sha256") or "unknown"
    if not loader_sha256:
        loader_sha256 = extraction_summary.get("loader_sha256") or "unknown"
    if not version_id:
        short_exe = exe_sha256[:8] if exe_sha256 != "unknown" else "local"
        version_id = f"{game_version}-{short_exe}"

    offsets_cache = loaded["offsets_cache"]
    if offsets_cache_path and offsets_cache_path.is_file():
        offsets_cache = json.loads(offsets_cache_path.read_text(encoding="utf-8"))

    # Build global name lookup for inheritance resolution.
    struct_by_name: dict[str, list[dict[str, Any]]] = defaultdict(list)
    for pkg in merged_packages:
        for item in pkg["classes"] + pkg["structs"]:
            struct_by_name[item["name"]].append(item)

    subclasses_map: dict[str, set[str]] = defaultdict(set)
    for pkg in merged_packages:
        for item in pkg["classes"] + pkg["structs"]:
            sup = item.get("super")
            if sup:
                subclasses_map[sup].add(item["name"])

    classes_out: dict[str, dict[str, Any]] = {}
    structs_out: dict[str, dict[str, Any]] = {}
    enums_out: dict[str, dict[str, Any]] = {}
    delegates_out: list[dict[str, Any]] = []

    unknown_property_types: list[dict[str, Any]] = []
    unresolved_type_targets: list[dict[str, Any]] = []
    delegate_signatures_omitted: list[dict[str, Any]] = []
    empty_enums: list[dict[str, Any]] = []
    potential_truncations: list[dict[str, Any]] = []

    total_props = 0
    total_funcs = 0
    total_params = 0
    total_delegate_props = 0
    total_delegate_sigs = 0

    for pkg in merged_packages:
        pkg_name = pkg["package"]
        for group_key, target_map in (("classes", classes_out), ("structs", structs_out)):
            enriched_list = []
            for item in pkg[group_key]:
                props = [_enrich_property(p) for p in item.get("properties", [])]
                funcs = [_enrich_function(f) for f in item.get("functions", [])]
                total_props += len(props)
                total_funcs += len(funcs)
                total_params += sum(len(f["params"]) + (1 if f.get("return") else 0) for f in funcs)

                if len(props) >= MAX_DUMP_PROPERTIES:
                    potential_truncations.append(
                        {"owner": item["path"], "kind": "properties", "count": len(props), "limit": MAX_DUMP_PROPERTIES}
                    )
                if len(funcs) >= MAX_DUMP_FUNCTIONS:
                    potential_truncations.append(
                        {"owner": item["path"], "kind": "functions", "count": len(funcs), "limit": MAX_DUMP_FUNCTIONS}
                    )

                func_by_name = {f["name"]: f for f in funcs}
                class_delegates = []
                for p in props:
                    ptype = p.get("type") or {}
                    tkind = ptype.get("kind") or p.get("kind")
                    if tkind == "Unknown":
                        unknown_property_types.append(
                            {"owner": item["path"], "property": p["name"], "raw_kind": p.get("kind")}
                        )
                    if tkind == "StructProperty" and not (ptype.get("struct") or p.get("struct")):
                        unresolved_type_targets.append(
                            {"owner": item["path"], "property": p["name"], "kind": "StructProperty"}
                        )
                    if tkind == "EnumProperty" and not (ptype.get("enum") or p.get("enum")):
                        unresolved_type_targets.append(
                            {"owner": item["path"], "property": p["name"], "kind": "EnumProperty"}
                        )
                    if p.get("kind") in DELEGATE_KINDS or tkind in DELEGATE_KINDS:
                        total_delegate_props += 1
                        sig_name = f"{p['name']}__DelegateSignature"
                        sig_fn = func_by_name.get(sig_name)
                        d_entry = {
                            "owner": item["name"],
                            "owner_path": item["path"],
                            "package": pkg_name,
                            "name": p["name"],
                            "kind": p["kind"],
                            "offset": p["offset"],
                            "offset_hex": p["offset_hex"],
                            "signature_resolved": sig_fn is not None,
                            "signature_function": sig_fn["name"] if sig_fn else None,
                            "signature_params": sig_fn["params"] if sig_fn else [],
                        }
                        class_delegates.append(d_entry)
                        delegates_out.append(d_entry)
                        if sig_fn is None:
                            delegate_signatures_omitted.append(
                                {
                                    "owner": item["path"],
                                    "property": p["name"],
                                    "kind": p["kind"],
                                    "reason": "SignatureFunction omitted (native DelegateFunction or unlinked signature)",
                                }
                            )

                for f in funcs:
                    flags = int(f.get("flags", 0))
                    if f["name"].endswith("__DelegateSignature") or (flags & 0x00100000):
                        total_delegate_sigs += 1

                rec = {
                    "name": item["name"],
                    "path": item["path"],
                    "package": pkg_name,
                    "kind": item["kind"],
                    "super": item.get("super"),
                    "inheritance_chain": _resolve_super_chain(item, struct_by_name),
                    "subclasses": sorted(subclasses_map.get(item["name"], set())),
                    "properties": props,
                    "functions": funcs,
                    "delegates": class_delegates,
                }
                target_map[item["path"]] = rec
                enriched_list.append(rec)
            pkg[group_key] = enriched_list

        for en in pkg["enums"]:
            values = en.get("values") or {}
            if not values:
                empty_enums.append({"path": en["path"], "name": en["name"]})
            if len(values) >= MAX_DUMP_ENUM_ENTRIES:
                potential_truncations.append(
                    {"owner": en["path"], "kind": "enum_entries", "count": len(values), "limit": MAX_DUMP_ENUM_ENTRIES}
                )
            enums_out[en["path"]] = {
                "name": en["name"],
                "path": en["path"],
                "package": pkg_name,
                "values": values,
            }

    loaded_pkg_names = {p["package"] for p in merged_packages}
    assets_list, asset_stats = scan_assets_export(assets_dir, loaded_pkg_names)
    unloaded_game_packages = sorted(
        pkg for pkg in asset_stats["uasset_packages"] if pkg not in loaded_pkg_names
    )

    # Check failed scopes, watchdogs, crashes, BP_Board status.
    failed_scopes: list[dict[str, Any]] = []
    bp_board_reports: list[dict[str, Any]] = []
    total_scopes = 0
    ok_scopes = 0
    for m in loaded["manifests"]:
        for s in m.get("scopes", []):
            total_scopes += 1
            if s.get("ok"):
                ok_scopes += 1
            else:
                failed_scopes.append({"phase": m.get("phase"), **s})
            if s.get("id") == "bp_board":
                bp_board_reports.append({"phase": m.get("phase"), **s})

    bp_board_path = "/Game/Bacchus/Gameplay/MainGame/ScoreBoard/BP_Board.BP_Board_C"
    bp_board_rec = classes_out.get(bp_board_path)

    watchdogs_total = sum(pm.get("watchdogs", 0) for pm in loaded["probe_metas"].values())
    crashes_total = sum(1 for pm in loaded["probe_metas"].values() if pm.get("crash_marker"))

    out_dir = out_dir.resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    # Write unified `.usmap` and validate it.
    usmap_bytes = usmap.write_usmap({"packages": merged_packages}, version=usmap.USMAP_VERSION_INITIAL)
    usmap_file = out_dir / "snapshot.usmap"
    usmap_file.write_bytes(usmap_bytes)
    usmap_info = usmap.validate_usmap_file(usmap_file)

    snapshot_doc = {
        "schema_version": SCHEMA_VERSION,
        "snapshot_id": version_id,
        "created_at": datetime.now(timezone.utc).isoformat(),
        "version": {
            "game_version": game_version,
            "exe_sha256": exe_sha256,
            "engine_version": engine_version,
            "loader_version": loader_version,
            "loader_sha256": loader_sha256,
        },
        "cache": {
            "offsets": offsets_cache,
            "usmap_sha256": usmap_info["sha256"],
            "usmap_names": usmap_info["names"],
            "usmap_enums": usmap_info["enums"],
            "usmap_structs": usmap_info["structs"],
        },
        "packages": merged_packages,
        "classes": classes_out,
        "structs": structs_out,
        "enums": enums_out,
        "delegates": delegates_out,
        "assets": assets_list,
    }
    if compress_json:
        snapshot_json_name = "snapshot.json.gz"
        snapshot_json_path = out_dir / snapshot_json_name
        with gzip.GzipFile(snapshot_json_path, mode="wb", mtime=0) as gzf:
            with io.TextIOWrapper(gzf, encoding="utf-8") as gz:
                json.dump(snapshot_doc, gz, separators=(",", ":"))
    else:
        snapshot_json_name = "snapshot.json"
        snapshot_json_path = out_dir / snapshot_json_name
        snapshot_json_path.write_text(json.dumps(snapshot_doc, indent=2) + "\n", encoding="utf-8")

    # Build omission report.
    unloaded_by_prefix: Counter[str] = Counter()
    for pkg in unloaded_game_packages:
        parts = pkg.split("/")
        prefix = "/".join(parts[:4]) if len(parts) >= 4 else pkg
        unloaded_by_prefix[prefix] += 1

    phase_pkgs = loaded["phase_packages"]
    phase_deltas = {}
    if "title" in phase_pkgs and "battle" in phase_pkgs:
        tset, bset = set(phase_pkgs["title"]), set(phase_pkgs["battle"])
        phase_deltas = {
            "title_count": len(tset),
            "battle_count": len(bset),
            "only_in_battle": sorted(bset - tset),
            "only_in_title": sorted(tset - bset),
        }

    omissions_doc = {
        "snapshot_id": version_id,
        "summary": {
            "failed_scopes": len(failed_scopes),
            "watchdogs": watchdogs_total,
            "crashes": crashes_total,
            "unloaded_game_packages": len(unloaded_game_packages),
            "delegate_signatures_omitted": len(delegate_signatures_omitted),
            "unknown_property_types": len(unknown_property_types),
            "unresolved_type_targets": len(unresolved_type_targets),
            "empty_enums": len(empty_enums),
            "potential_truncations": len(potential_truncations),
            "raw_unconverted_uassets": len(asset_stats["raw_unconverted_uassets"]),
        },
        "bp_board_status": {
            "extracted": bp_board_rec is not None,
            "path": bp_board_path,
            "super": bp_board_rec.get("super") if bp_board_rec else None,
            "properties": len(bp_board_rec["properties"]) if bp_board_rec else 0,
            "functions": len(bp_board_rec["functions"]) if bp_board_rec else 0,
            "scope_reports": bp_board_reports,
        },
        "failed_scopes": failed_scopes,
        "unloaded_game_packages_by_prefix": dict(sorted(unloaded_by_prefix.items())),
        "unloaded_game_packages": unloaded_game_packages,
        "delegate_signatures_omitted": delegate_signatures_omitted,
        "unknown_property_types": unknown_property_types,
        "unresolved_type_targets": unresolved_type_targets,
        "empty_enums": empty_enums,
        "potential_truncations": potential_truncations,
        "raw_unconverted_uassets": asset_stats["raw_unconverted_uassets"],
        "phase_deltas": phase_deltas,
    }
    omissions_json_path = out_dir / "omissions.json"
    omissions_json_path.write_text(json.dumps(omissions_doc, indent=2) + "\n", encoding="utf-8")

    md_lines = [
        f"# Omission & Extraction Report — `{version_id}`",
        "",
        f"- Generated: `{snapshot_doc['created_at']}`",
        f"- Game version: `{game_version}` (`exe_sha256`: `{exe_sha256}`)",
        f"- Loader version: `{loader_version}` (`loader_sha256`: `{loader_sha256}`)",
        "",
        "## BP_Board Isolation",
        f"- Extracted: `{omissions_doc['bp_board_status']['extracted']}`",
        f"- Class: `{bp_board_path}` (super: `{omissions_doc['bp_board_status']['super']}`, "
        f"properties: `{omissions_doc['bp_board_status']['properties']}`, "
        f"functions: `{omissions_doc['bp_board_status']['functions']}`)",
        "",
        "## Counts",
        f"- Packages: `{len(merged_packages)}` (scopes: `{ok_scopes}/{total_scopes}` ok, `{len(failed_scopes)}` failed, `{watchdogs_total}` watchdogs, `{crashes_total}` crashes)",
        f"- Classes: `{len(classes_out)}` | Structs: `{len(structs_out)}` | Enums: `{len(enums_out)}`",
        f"- Properties: `{total_props}` | Functions: `{total_funcs}` | Parameters: `{total_params}`",
        f"- Delegate properties: `{total_delegate_props}` | Delegate signature functions: `{total_delegate_sigs}`",
        f"- Assets cataloged: `{len(assets_list)}`",
        "",
        "## Omissions Summary",
    ]
    for k, v in omissions_doc["summary"].items():
        md_lines.append(f"- `{k}`: `{v}`")
    if unloaded_by_prefix:
        md_lines.extend(["", "## Unloaded `/Game/` Packages by Prefix"])
        for prefix, cnt in sorted(unloaded_by_prefix.items(), key=lambda kv: (-kv[1], kv[0])):
            md_lines.append(f"- `{prefix}`: {cnt}")
    if delegate_signatures_omitted:
        md_lines.extend(["", "## Sample Omitted Delegate Signatures (first 20)"])
        for item in delegate_signatures_omitted[:20]:
            md_lines.append(f"- `{item['owner']}.{item['property']}` ({item['kind']}): {item['reason']}")
    omissions_md_path = out_dir / "omissions.md"
    omissions_md_path.write_text("\n".join(md_lines) + "\n", encoding="utf-8")

    manifest_doc = {
        "schema_version": SCHEMA_VERSION,
        "snapshot_id": version_id,
        "created_at": snapshot_doc["created_at"],
        "version": snapshot_doc["version"],
        "extraction": {
            "mode": "bounded_package_scoped",
            "bp_board_isolated": omissions_doc["bp_board_status"]["extracted"] and not failed_scopes,
            "scopes_total": total_scopes,
            "scopes_ok": ok_scopes,
            "scopes_failed": len(failed_scopes),
            "watchdogs": watchdogs_total,
            "crashes": crashes_total,
        },
        "counts": {
            "packages": len(merged_packages),
            "classes": len(classes_out),
            "structs": len(structs_out),
            "enums": len(enums_out),
            "properties": total_props,
            "functions": total_funcs,
            "parameters": total_params,
            "delegate_properties": total_delegate_props,
            "delegate_signatures": total_delegate_sigs,
            "assets": len(assets_list),
            "omissions": sum(omissions_doc["summary"].values()),
        },
        "usmap": usmap_info,
        "files": {
            "snapshot_json": snapshot_json_name,
            "snapshot_usmap": "snapshot.usmap",
            "omissions_json": "omissions.json",
            "omissions_md": "omissions.md",
        },
        "sha256": {
            snapshot_json_name: hashlib.sha256(snapshot_json_path.read_bytes()).hexdigest(),
            "snapshot.usmap": usmap_info["sha256"],
            "omissions.json": hashlib.sha256(omissions_json_path.read_bytes()).hexdigest(),
        },
    }
    (out_dir / "manifest.json").write_text(json.dumps(manifest_doc, indent=2) + "\n", encoding="utf-8")
    return manifest_doc


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--raw-dir", "--input", dest="raw_dir", type=Path, required=True)
    parser.add_argument("--out-dir", "--out", dest="out_dir", type=Path, required=True)
    parser.add_argument("--assets-dir", type=Path)
    parser.add_argument("--version-id", "--version", dest="version_id")
    parser.add_argument("--game-version", default="1.0.1")
    parser.add_argument("--loader-version", default="1.2.0")
    parser.add_argument("--exe-sha256")
    parser.add_argument("--loader-sha256")
    parser.add_argument("--engine-version")
    parser.add_argument("--offsets-cache", type=Path)
    parser.add_argument("--compress-json", action="store_true", help="Write snapshot.json.gz instead of snapshot.json")
    args = parser.parse_args(argv)
    manifest = build_snapshot(
        args.raw_dir,
        args.out_dir,
        assets_dir=args.assets_dir,
        version_id=args.version_id,
        game_version=args.game_version,
        loader_version=args.loader_version,
        exe_sha256=args.exe_sha256,
        loader_sha256=args.loader_sha256,
        engine_version=args.engine_version,
        offsets_cache_path=args.offsets_cache,
        compress_json=args.compress_json,
    )
    print(json.dumps(manifest, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
