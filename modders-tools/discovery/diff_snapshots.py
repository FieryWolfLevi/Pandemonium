#!/usr/bin/env python3
"""B04 patch-diff tool: flags broken signatures, offsets, names, and caches."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import json
import sys
from pathlib import Path
from typing import Any

DISCOVERY_DIR = Path(__file__).resolve().parent
if str(DISCOVERY_DIR) not in sys.path:
    sys.path.insert(0, str(DISCOVERY_DIR))

import usmap  # type: ignore  # noqa: E402

FUNC_COMPAT_MASK = (
    0x00000400  # FUNC_Native
    | 0x00000800  # FUNC_Event
    | 0x00002000  # FUNC_Static
    | 0x00010000  # FUNC_MulticastDelegate
    | 0x00100000  # FUNC_Delegate
    | 0x04000000  # FUNC_BlueprintCallable
    | 0x10000000  # FUNC_BlueprintPure
    | 0x40000000  # FUNC_Const
)

PARAM_COMPAT_MASK = (
    0x00000002  # CPF_ConstParm
    | 0x00000080  # CPF_Parm
    | 0x00000100  # CPF_OutParm
    | 0x00000400  # CPF_ReturnParm
    | 0x08000000  # CPF_ReferenceParm
)


def _norm_type(t: dict[str, Any] | None) -> Any:
    if t is None:
        return None
    return {
        "kind": t.get("kind"),
        "inner": _norm_type(t.get("inner")),
        "value": _norm_type(t.get("value")),
        "struct": t.get("struct"),
        "enum": t.get("enum"),
    }


def _type_str(t: dict[str, Any] | None) -> str:
    if t is None:
        return "void"
    kind = t.get("kind", "Unknown")
    if kind == "StructProperty" and t.get("struct"):
        return f"Struct<{t['struct']}>"
    if kind == "EnumProperty" and t.get("enum"):
        return f"Enum<{t['enum']}>"
    if kind in ("ArrayProperty", "SetProperty", "OptionalProperty"):
        return f"{kind}<{_type_str(t.get('inner'))}>"
    if kind == "MapProperty":
        return f"MapProperty<{_type_str(t.get('inner'))}, {_type_str(t.get('value'))}>"
    return str(kind)


def _read_json_file(path: Path) -> dict[str, Any]:
    if path.suffix == ".gz":
        with gzip.open(path, "rt", encoding="utf-8") as gz:
            return json.load(gz)
    return json.loads(path.read_text(encoding="utf-8"))


def _load_snapshot_input(path: Path) -> tuple[dict[str, Any], bytes | None]:
    if path.is_dir():
        snap_path = path / "snapshot.json"
        if not snap_path.is_file():
            snap_path = path / "snapshot.json.gz"
        if not snap_path.is_file():
            raise FileNotFoundError(f"missing snapshot.json(.gz) in {path}")
        snap = _read_json_file(snap_path)
        usmap_path = path / "snapshot.usmap"
        if not usmap_path.is_file():
            usmap_path = path / "reflection.usmap"
        usmap_bytes = usmap_path.read_bytes() if usmap_path.is_file() else None
        return snap, usmap_bytes
    snap = _read_json_file(path)
    usmap_path = path.parent / "snapshot.usmap"
    usmap_bytes = usmap_path.read_bytes() if usmap_path.is_file() else None
    return snap, usmap_bytes


def _flatten_dict(obj: Any, prefix: str = "") -> dict[str, Any]:
    out: dict[str, Any] = {}
    if isinstance(obj, dict):
        for k in sorted(obj):
            sub = f"{prefix}.{k}" if prefix else str(k)
            if isinstance(obj[k], dict):
                out.update(_flatten_dict(obj[k], sub))
            else:
                out[sub] = obj[k]
    return out


def diff_snapshots(
    old_path: Path,
    new_path: Path,
    *,
    old_usmap: Path | None = None,
    new_usmap: Path | None = None,
) -> dict[str, Any]:
    """Compare two versioned snapshots and report signature, offset, name, and cache drift."""
    old_snap, old_ubytes = _load_snapshot_input(old_path)
    new_snap, new_ubytes = _load_snapshot_input(new_path)
    if old_usmap is not None:
        old_ubytes = old_usmap.read_bytes()
    if new_usmap is not None:
        new_ubytes = new_usmap.read_bytes()

    findings: list[dict[str, Any]] = []

    def add(category: str, severity: str, kind: str, target: str, detail: str, **extra: Any) -> None:
        item = {
            "category": category,
            "severity": severity,
            "kind": kind,
            "target": target,
            "detail": detail,
        }
        if extra:
            item.update(extra)
        findings.append(item)

    # 1. Cache & binary identity checks.
    old_ver = old_snap.get("version") or {}
    new_ver = new_snap.get("version") or {}
    if old_ver.get("exe_sha256") != new_ver.get("exe_sha256"):
        add(
            "cache",
            "warning",
            "exe_sha256_changed",
            "version.exe_sha256",
            f"executable hash changed: {old_ver.get('exe_sha256')} -> {new_ver.get('exe_sha256')}",
        )
    if old_ver.get("engine_version") and new_ver.get("engine_version") and (
        old_ver.get("engine_version") != new_ver.get("engine_version")
    ):
        add(
            "cache",
            "warning",
            "engine_version_changed",
            "version.engine_version",
            f"engine version changed: {old_ver.get('engine_version')} -> {new_ver.get('engine_version')}",
        )

    old_cache = (old_snap.get("cache") or {}).get("offsets")
    new_cache = (new_snap.get("cache") or {}).get("offsets")
    if old_cache is not None and new_cache is None:
        add("cache", "breaking", "offsets_cache_missing", "cache.offsets", "offsets cache missing in new snapshot")
    elif isinstance(old_cache, dict) and isinstance(new_cache, dict):
        flat_old = _flatten_dict(old_cache)
        flat_new = _flatten_dict(new_cache)
        for key in sorted(flat_old):
            if key not in flat_new:
                add("cache", "breaking", "cache_entry_removed", key, f"cached offset {key} removed (was {flat_old[key]!r})")
            elif flat_old[key] != flat_new[key]:
                add(
                    "cache",
                    "breaking",
                    "cache_entry_changed",
                    key,
                    f"cached offset {key} drifted: {flat_old[key]!r} -> {flat_new[key]!r}",
                    old=flat_old[key],
                    new=flat_new[key],
                )

    for label, snap, ubytes in (("old", old_snap, old_ubytes), ("new", new_snap, new_ubytes)):
        expected_sha = (snap.get("cache") or {}).get("usmap_sha256")
        if expected_sha and ubytes is not None:
            actual_sha = hashlib.sha256(ubytes).hexdigest()
            if actual_sha != expected_sha:
                add(
                    "cache",
                    "breaking",
                    "usmap_cache_checksum_mismatch",
                    f"{label}.snapshot.usmap",
                    f"usmap sha256 mismatch: expected {expected_sha}, actual {actual_sha}",
                )

    parsed_old_u = parsed_new_u = None
    if old_ubytes is not None:
        try:
            parsed_old_u = usmap.read_usmap(old_ubytes)
        except usmap.UsmapError as exc:
            add("cache", "breaking", "usmap_corrupt", "old.snapshot.usmap", str(exc))
    if new_ubytes is not None:
        try:
            parsed_new_u = usmap.read_usmap(new_ubytes)
        except usmap.UsmapError as exc:
            add("cache", "breaking", "usmap_corrupt", "new.snapshot.usmap", str(exc))

    if parsed_old_u and parsed_new_u:
        removed_names = sorted(set(parsed_old_u["names"]) - set(parsed_new_u["names"]))
        if removed_names:
            add(
                "name",
                "warning",
                "usmap_names_removed",
                "snapshot.usmap:names",
                f"{len(removed_names)} usmap name(s) removed (e.g. {', '.join(removed_names[:5])})",
                count=len(removed_names),
                sample=removed_names[:20],
            )
        for sname, old_st in sorted(parsed_old_u["structs"].items()):
            new_st = parsed_new_u["structs"].get(sname)
            if new_st is None:
                add("name", "breaking", "usmap_struct_removed", sname, f"usmap struct {sname} missing in new snapshot")
                continue
            if old_st["super"] != new_st["super"]:
                add(
                    "name",
                    "breaking",
                    "usmap_super_changed",
                    sname,
                    f"usmap super changed on {sname}: {old_st['super']} -> {new_st['super']}",
                )
            old_uprops = {p["name"]: p for p in old_st["properties"]}
            new_uprops = {p["name"]: p for p in new_st["properties"]}
            for pname, op in sorted(old_uprops.items()):
                np = new_uprops.get(pname)
                if np is None:
                    add("offset", "breaking", "usmap_property_removed", f"{sname}.{pname}", f"usmap property removed")
                    continue
                if op["schema_idx"] != np["schema_idx"] or op["array_dim"] != np["array_dim"]:
                    add(
                        "offset",
                        "breaking",
                        "usmap_schema_slot_changed",
                        f"{sname}.{pname}",
                        f"usmap schema/dim changed: slot {op['schema_idx']} dim {op['array_dim']} -> slot {np['schema_idx']} dim {np['array_dim']}",
                    )
                if _norm_type(op["type"]) != _norm_type(np["type"]):
                    add(
                        "offset",
                        "breaking",
                        "usmap_property_type_changed",
                        f"{sname}.{pname}",
                        f"usmap type changed: {_type_str(op['type'])} -> {_type_str(np['type'])}",
                    )

    # 2. Class & struct comparisons (names, inheritance, offsets, signatures, delegates).
    for group in ("classes", "structs"):
        old_map = old_snap.get(group) or {}
        new_map = new_snap.get(group) or {}
        # Index fallback by short name for detecting renames/relocations.
        new_by_name = {v.get("name"): k for k, v in new_map.items()}
        for path, old_rec in sorted(old_map.items()):
            new_rec = new_map.get(path)
            if new_rec is None:
                moved = new_by_name.get(old_rec.get("name"))
                if moved:
                    add(
                        "name",
                        "breaking",
                        "type_moved",
                        path,
                        f"{group[:-1]} moved package/path: {path} -> {moved}",
                    )
                else:
                    add(
                        "name",
                        "breaking",
                        "type_removed",
                        path,
                        f"{group[:-1]} removed: {path}",
                    )
                continue

            if old_rec.get("super") != new_rec.get("super"):
                add(
                    "name",
                    "breaking",
                    "super_changed",
                    path,
                    f"super changed: {old_rec.get('super')} -> {new_rec.get('super')}",
                )
            elif old_rec.get("inheritance_chain") != new_rec.get("inheritance_chain"):
                add(
                    "name",
                    "breaking",
                    "inheritance_chain_changed",
                    path,
                    f"inheritance chain changed: {old_rec.get('inheritance_chain')} -> {new_rec.get('inheritance_chain')}",
                )

            # Properties (offsets, sizes, types, delegates).
            old_props = {p["name"]: p for p in old_rec.get("properties", [])}
            new_props = {p["name"]: p for p in new_rec.get("properties", [])}
            for pname, op in sorted(old_props.items()):
                np = new_props.get(pname)
                target = f"{path}.{pname}"
                if np is None:
                    add("offset", "breaking", "property_removed", target, f"property removed (was offset {op.get('offset_hex')})")
                    continue
                if op.get("offset") != np.get("offset"):
                    add(
                        "offset",
                        "breaking",
                        "property_offset_changed",
                        target,
                        f"offset drifted: {op.get('offset_hex')} ({op.get('offset')}) -> {np.get('offset_hex')} ({np.get('offset')})",
                        old_offset=op.get("offset"),
                        new_offset=np.get("offset"),
                    )
                if op.get("size") != np.get("size") or op.get("array_dim") != np.get("array_dim"):
                    add(
                        "offset",
                        "breaking",
                        "property_size_changed",
                        target,
                        f"size/dim changed: size={op.get('size')} dim={op.get('array_dim')} -> size={np.get('size')} dim={np.get('array_dim')}",
                    )
                ot = _norm_type(op.get("type") or {"kind": op.get("kind")})
                nt = _norm_type(np.get("type") or {"kind": np.get("kind")})
                if op.get("kind") != np.get("kind") or ot != nt:
                    add(
                        "offset",
                        "breaking",
                        "property_type_changed",
                        target,
                        f"property type changed: {op.get('kind')} ({_type_str(ot)}) -> {np.get('kind')} ({_type_str(nt)})",
                    )

            # Functions & signatures.
            old_funcs = {f["name"]: f for f in old_rec.get("functions", [])}
            new_funcs = {f["name"]: f for f in new_rec.get("functions", [])}
            for fname, ofn in sorted(old_funcs.items()):
                nfn = new_funcs.get(fname)
                target = f"{path}:{fname}"
                if nfn is None:
                    add("signature", "breaking", "function_removed", target, f"function removed: {target}")
                    continue
                if ofn.get("num_parms") != nfn.get("num_parms") or ofn.get("parms_size") != nfn.get("parms_size"):
                    add(
                        "signature",
                        "breaking",
                        "function_parms_layout_changed",
                        target,
                        f"num_parms/parms_size changed: ({ofn.get('num_parms')}, {ofn.get('parms_size')}) -> ({nfn.get('num_parms')}, {nfn.get('parms_size')})",
                    )
                o_compat = int(ofn.get("flags", 0)) & FUNC_COMPAT_MASK
                n_compat = int(nfn.get("flags", 0)) & FUNC_COMPAT_MASK
                if o_compat != n_compat:
                    add(
                        "signature",
                        "breaking",
                        "function_flags_changed",
                        target,
                        f"compatibility flags changed: 0x{o_compat:x} -> 0x{n_compat:x}",
                    )
                o_ret = ofn.get("return")
                n_ret = nfn.get("return")
                if (o_ret is None) != (n_ret is None):
                    add(
                        "signature",
                        "breaking",
                        "function_return_changed",
                        target,
                        f"return value presence changed: {bool(o_ret)} -> {bool(n_ret)}",
                    )
                elif o_ret is not None and n_ret is not None:
                    ort = _norm_type(o_ret.get("type") or {"kind": o_ret.get("kind")})
                    nrt = _norm_type(n_ret.get("type") or {"kind": n_ret.get("kind")})
                    if ort != nrt or o_ret.get("offset") != n_ret.get("offset") or o_ret.get("size") != n_ret.get("size"):
                        add(
                            "signature",
                            "breaking",
                            "function_return_changed",
                            target,
                            f"return changed: {_type_str(ort)}@{o_ret.get('offset')} -> {_type_str(nrt)}@{n_ret.get('offset')}",
                        )

                o_params = ofn.get("params", [])
                n_params = nfn.get("params", [])
                if len(o_params) != len(n_params):
                    add(
                        "signature",
                        "breaking",
                        "function_param_count_changed",
                        target,
                        f"param count changed: {len(o_params)} -> {len(n_params)}",
                    )
                for idx, (op, np) in enumerate(zip(o_params, n_params)):
                    ptarget = f"{target}({op.get('name')})"
                    if op.get("name") != np.get("name"):
                        add(
                            "signature",
                            "breaking",
                            "function_param_renamed",
                            ptarget,
                            f"param[{idx}] renamed: {op.get('name')} -> {np.get('name')}",
                        )
                    opt = _norm_type(op.get("type") or {"kind": op.get("kind")})
                    npt = _norm_type(np.get("type") or {"kind": np.get("kind")})
                    if opt != npt or op.get("offset") != np.get("offset") or op.get("size") != np.get("size"):
                        add(
                            "signature",
                            "breaking",
                            "function_param_signature_changed",
                            ptarget,
                            f"param[{idx}] type/offset/size changed: {_type_str(opt)}@{op.get('offset')} ({op.get('size')}B) -> {_type_str(npt)}@{np.get('offset')} ({np.get('size')}B)",
                        )
                    if (int(op.get("flags", 0)) & PARAM_COMPAT_MASK) != (int(np.get("flags", 0)) & PARAM_COMPAT_MASK):
                        add(
                            "signature",
                            "breaking",
                            "function_param_flags_changed",
                            ptarget,
                            f"param[{idx}] direction/const flags changed: 0x{int(op.get('flags', 0)):x} -> 0x{int(np.get('flags', 0)):x}",
                        )

            # Delegates.
            old_del = {d["name"]: d for d in old_rec.get("delegates", [])}
            new_del = {d["name"]: d for d in new_rec.get("delegates", [])}
            for dname, od in sorted(old_del.items()):
                nd = new_del.get(dname)
                if nd is None:
                    add("signature", "breaking", "delegate_removed", f"{path}.{dname}", f"delegate property removed: {dname}")
                elif od.get("signature_params") != nd.get("signature_params"):
                    add(
                        "signature",
                        "breaking",
                        "delegate_signature_changed",
                        f"{path}.{dname}",
                        f"delegate signature parameters changed on {dname}",
                    )

    # 3. Enums & enum values.
    old_enums = old_snap.get("enums") or {}
    new_enums = new_snap.get("enums") or {}
    for epath, oen in sorted(old_enums.items()):
        nen = new_enums.get(epath)
        if nen is None:
            add("name", "breaking", "enum_removed", epath, f"enum removed: {epath}")
            continue
        ovals = oen.get("values") or {}
        nvals = nen.get("values") or {}
        for k, v in sorted(ovals.items()):
            if k not in nvals:
                add("name", "breaking", "enum_entry_removed", f"{epath}::{k}", f"enum entry removed (was {v})")
            elif nvals[k] != v:
                add("name", "breaking", "enum_value_changed", f"{epath}::{k}", f"enum entry value changed: {v} -> {nvals[k]}")

    # 4. Assets.
    old_assets = {a["rel_path"]: a for a in old_snap.get("assets") or []}
    new_assets = {a["rel_path"]: a for a in new_snap.get("assets") or []}
    for rel, oa in sorted(old_assets.items()):
        if rel not in new_assets:
            add("name", "warning", "asset_removed", rel, f"asset removed: {rel} ({oa.get('category')})")

    by_category: dict[str, int] = {"signature": 0, "offset": 0, "name": 0, "cache": 0}
    by_severity: dict[str, int] = {"breaking": 0, "warning": 0, "info": 0}
    for f in findings:
        by_category[f["category"]] = by_category.get(f["category"], 0) + 1
        by_severity[f["severity"]] = by_severity.get(f["severity"], 0) + 1

    return {
        "old_snapshot": old_snap.get("snapshot_id"),
        "new_snapshot": new_snap.get("snapshot_id"),
        "clean": len(findings) == 0,
        "has_breaking": by_severity["breaking"] > 0,
        "summary": {
            "total": len(findings),
            "by_category": by_category,
            "by_severity": by_severity,
        },
        "findings": findings,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("old", type=Path, help="Old snapshot directory or snapshot.json")
    parser.add_argument("new", type=Path, help="New snapshot directory or snapshot.json")
    parser.add_argument("--old-usmap", type=Path)
    parser.add_argument("--new-usmap", type=Path)
    parser.add_argument("--out", type=Path, help="Optional output JSON report path")
    parser.add_argument("--fail-on-breaking", action="store_true")
    args = parser.parse_args(argv)
    report = diff_snapshots(args.old, args.new, old_usmap=args.old_usmap, new_usmap=args.new_usmap)
    text = json.dumps(report, indent=2) + "\n"
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(text, encoding="utf-8")
    print(text, end="")
    if args.fail_on_breaking and report["has_breaking"]:
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
