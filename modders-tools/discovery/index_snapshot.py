#!/usr/bin/env python3
"""B05 searchable private SQLite/FTS5 index over versioned discovery snapshots."""

from __future__ import annotations

import argparse
import gzip
import json
import sqlite3
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[2]


def ensure_outside_repo(path: Path) -> Path:
    """Enforce RULE 2: private index files must never be written inside `repo/`."""
    resolved = path.resolve()
    parts = [p.lower() for p in resolved.parts]
    if "repo" in parts:
        raise ValueError(f"refusing to write private index inside repo/: {resolved}")
    return resolved


def _type_repr(t: dict[str, Any] | None) -> str:
    if t is None:
        return "void"
    kind = t.get("kind", "Unknown")
    if kind == "StructProperty" and t.get("struct"):
        return f"Struct<{t['struct']}>"
    if kind == "EnumProperty" and t.get("enum"):
        return f"Enum<{t['enum']}>"
    if kind in ("ArrayProperty", "SetProperty", "OptionalProperty"):
        return f"{kind}<{_type_repr(t.get('inner'))}>"
    if kind == "MapProperty":
        return f"MapProperty<{_type_repr(t.get('inner'))}, {_type_repr(t.get('value'))}>"
    return str(kind)


def _func_sig_repr(fn: dict[str, Any]) -> str:
    params = ", ".join(
        f"{p.get('name')}: {_type_repr(p.get('type') or {'kind': p.get('kind')})}"
        for p in fn.get("params", [])
    )
    ret = fn.get("return")
    ret_str = _type_repr(ret.get("type") or {"kind": ret.get("kind")}) if ret else "void"
    return f"({params}) -> {ret_str}"


def build_index(
    snapshot_dir: Path,
    db_path: Path,
    *,
    omissions_path: Path | None = None,
) -> dict[str, Any]:
    """Build (or rebuild atomically) the SQLite FTS5 private index for a snapshot."""
    db_path = ensure_outside_repo(db_path)
    if snapshot_dir.is_dir():
        snap_path = snapshot_dir / "snapshot.json"
        if not snap_path.is_file():
            snap_path = snapshot_dir / "snapshot.json.gz"
    else:
        snap_path = snapshot_dir
    if snap_path.suffix == ".gz":
        with gzip.open(snap_path, "rt", encoding="utf-8") as gz:
            snap = json.load(gz)
    else:
        snap = json.loads(snap_path.read_text(encoding="utf-8"))
    if omissions_path is None and snapshot_dir.is_dir():
        cand = snapshot_dir / "omissions.json"
        if cand.is_file():
            omissions_path = cand
    omissions = (
        json.loads(omissions_path.read_text(encoding="utf-8"))
        if omissions_path and omissions_path.is_file()
        else None
    )

    db_path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = db_path.with_suffix(db_path.suffix + ".tmp")
    if tmp_path.exists():
        tmp_path.unlink()

    conn = sqlite3.connect(str(tmp_path))
    try:
        conn.execute("PRAGMA journal_mode=OFF")
        conn.execute("PRAGMA synchronous=OFF")
        conn.executescript(
            """
            CREATE TABLE metadata (
                key TEXT PRIMARY KEY,
                value TEXT NOT NULL
            );
            CREATE TABLE symbols (
                id INTEGER PRIMARY KEY,
                kind TEXT NOT NULL,
                name TEXT NOT NULL,
                full_name TEXT NOT NULL,
                package TEXT,
                owner TEXT,
                owner_path TEXT,
                type_repr TEXT,
                offset INTEGER,
                offset_hex TEXT,
                size INTEGER,
                flags INTEGER,
                extra_json TEXT
            );
            CREATE INDEX idx_symbols_kind ON symbols(kind);
            CREATE INDEX idx_symbols_name ON symbols(name);
            CREATE INDEX idx_symbols_owner ON symbols(owner);
            CREATE INDEX idx_symbols_package ON symbols(package);
            CREATE TABLE inheritance (
                class_path TEXT NOT NULL,
                class_name TEXT NOT NULL,
                super_name TEXT,
                depth INTEGER NOT NULL,
                ancestor_name TEXT NOT NULL
            );
            CREATE INDEX idx_inh_class ON inheritance(class_name);
            CREATE INDEX idx_inh_ancestor ON inheritance(ancestor_name);
            CREATE VIRTUAL TABLE symbols_fts USING fts5(
                kind, name, full_name, package, owner, type_repr,
                content='symbols', content_rowid='id',
                tokenize="unicode61 tokenchars '_/.'"
            );
            """
        )

        ver = snap.get("version") or {}
        meta_rows = [
            ("snapshot_id", str(snap.get("snapshot_id") or "")),
            ("schema_version", str(snap.get("schema_version") or "")),
            ("created_at", str(snap.get("created_at") or "")),
            ("game_version", str(ver.get("game_version") or "")),
            ("exe_sha256", str(ver.get("exe_sha256") or "")),
            ("loader_version", str(ver.get("loader_version") or "")),
            ("loader_sha256", str(ver.get("loader_sha256") or "")),
        ]
        conn.executemany("INSERT INTO metadata(key, value) VALUES (?, ?)", meta_rows)

        sym_rows: list[tuple[Any, ...]] = []
        inh_rows: list[tuple[Any, ...]] = []
        counts: dict[str, int] = {}

        def add_sym(
            kind: str,
            name: str,
            full_name: str,
            package: str | None,
            owner: str | None,
            owner_path: str | None,
            type_repr: str | None,
            offset: int | None,
            offset_hex: str | None,
            size: int | None,
            flags: int | None,
            extra: dict[str, Any] | None = None,
        ) -> None:
            counts[kind] = counts.get(kind, 0) + 1
            sym_rows.append(
                (
                    kind,
                    name,
                    full_name,
                    package,
                    owner,
                    owner_path,
                    type_repr,
                    offset,
                    offset_hex,
                    size,
                    flags,
                    json.dumps(extra, separators=(",", ":")) if extra else None,
                )
            )

        for group_key, kind_label in (("classes", "class"), ("structs", "struct")):
            for path, rec in (snap.get(group_key) or {}).items():
                name = rec["name"]
                pkg = rec.get("package")
                sup = rec.get("super")
                chain = rec.get("inheritance_chain") or [name]
                add_sym(
                    kind_label,
                    name,
                    path,
                    pkg,
                    sup,
                    None,
                    " -> ".join(chain),
                    None,
                    None,
                    None,
                    None,
                    {
                        "super": sup,
                        "inheritance_chain": chain,
                        "subclasses": rec.get("subclasses", []),
                        "property_count": len(rec.get("properties", [])),
                        "function_count": len(rec.get("functions", [])),
                    },
                )
                for depth, anc in enumerate(chain):
                    inh_rows.append((path, name, sup, depth, anc))

                for p in rec.get("properties", []):
                    trepr = _type_repr(p.get("type") or {"kind": p.get("kind")})
                    add_sym(
                        "property",
                        p["name"],
                        f"{path}.{p['name']}",
                        pkg,
                        name,
                        path,
                        trepr,
                        p.get("offset"),
                        p.get("offset_hex"),
                        p.get("size"),
                        p.get("flags"),
                        {"array_dim": p.get("array_dim"), "kind": p.get("kind"), "flag_names": p.get("flag_names", [])},
                    )

                for fn in rec.get("functions", []):
                    sig = _func_sig_repr(fn)
                    add_sym(
                        "function",
                        fn["name"],
                        f"{path}:{fn['name']}",
                        pkg,
                        name,
                        path,
                        sig,
                        None,
                        None,
                        fn.get("parms_size"),
                        fn.get("flags"),
                        {
                            "num_parms": fn.get("num_parms"),
                            "flags_hex": fn.get("flags_hex"),
                            "flag_names": fn.get("flag_names", []),
                        },
                    )
                    fn_owner = f"{name}:{fn['name']}"
                    fn_owner_path = f"{path}:{fn['name']}"
                    for param in fn.get("params", []):
                        prepr = _type_repr(param.get("type") or {"kind": param.get("kind")})
                        add_sym(
                            "param",
                            param["name"],
                            f"{fn_owner_path}({param['name']})",
                            pkg,
                            fn_owner,
                            fn_owner_path,
                            prepr,
                            param.get("offset"),
                            param.get("offset_hex"),
                            param.get("size"),
                            param.get("flags"),
                            {"role": "param"},
                        )
                    ret = fn.get("return")
                    if ret is not None:
                        rrepr = _type_repr(ret.get("type") or {"kind": ret.get("kind")})
                        add_sym(
                            "param",
                            ret["name"],
                            f"{fn_owner_path} -> {ret['name']}",
                            pkg,
                            fn_owner,
                            fn_owner_path,
                            rrepr,
                            ret.get("offset"),
                            ret.get("offset_hex"),
                            ret.get("size"),
                            ret.get("flags"),
                            {"role": "return"},
                        )

                for d in rec.get("delegates", []):
                    add_sym(
                        "delegate",
                        d["name"],
                        f"{path}.{d['name']}",
                        pkg,
                        name,
                        path,
                        d.get("kind"),
                        d.get("offset"),
                        d.get("offset_hex"),
                        None,
                        None,
                        {
                            "signature_resolved": d.get("signature_resolved"),
                            "signature_function": d.get("signature_function"),
                        },
                    )

        for path, en in (snap.get("enums") or {}).items():
            values = en.get("values") or {}
            add_sym(
                "enum",
                en["name"],
                path,
                en.get("package"),
                None,
                None,
                f"enum({len(values)} entries)",
                None,
                None,
                len(values),
                None,
                {"values": values},
            )
            for ename, eval_num in values.items():
                add_sym(
                    "enum_value",
                    ename,
                    f"{path}::{ename}",
                    en.get("package"),
                    en["name"],
                    path,
                    str(eval_num),
                    eval_num,
                    None,
                    None,
                    None,
                    {"value": eval_num},
                )

        for asset in snap.get("assets") or []:
            pkg_path = asset.get("package_path") or asset["rel_path"]
            add_sym(
                "asset",
                asset["name"],
                asset["rel_path"],
                pkg_path,
                asset.get("category"),
                None,
                asset.get("extension"),
                None,
                None,
                asset.get("size"),
                None,
                {
                    "loaded_in_reflection": asset.get("loaded_in_reflection"),
                    "companions": asset.get("companions", []),
                },
            )

        if omissions:
            for pkg in omissions.get("unloaded_game_packages", []):
                add_sym(
                    "omission",
                    pkg.rsplit("/", 1)[-1],
                    pkg,
                    pkg,
                    "unloaded_game_package",
                    None,
                    "Not loaded during live extraction",
                    None,
                    None,
                    None,
                    None,
                )
            for item in omissions.get("delegate_signatures_omitted", []):
                add_sym(
                    "omission",
                    item["property"],
                    f"{item['owner']}.{item['property']}",
                    None,
                    "delegate_signature_omitted",
                    item["owner"],
                    item.get("reason"),
                    None,
                    None,
                    None,
                    None,
                )
            for item in omissions.get("unknown_property_types", []):
                add_sym(
                    "omission",
                    item["property"],
                    f"{item['owner']}.{item['property']}",
                    None,
                    "unknown_property_type",
                    item["owner"],
                    item.get("raw_kind"),
                    None,
                    None,
                    None,
                    None,
                )

        conn.executemany(
            """
            INSERT INTO symbols(
                kind, name, full_name, package, owner, owner_path,
                type_repr, offset, offset_hex, size, flags, extra_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            sym_rows,
        )
        conn.executemany(
            "INSERT INTO inheritance(class_path, class_name, super_name, depth, ancestor_name) VALUES (?, ?, ?, ?, ?)",
            inh_rows,
        )
        conn.execute("INSERT INTO symbols_fts(symbols_fts) VALUES('rebuild')")
        conn.commit()
        conn.execute("VACUUM")
    finally:
        conn.close()

    tmp_path.replace(db_path)
    return {
        "db_path": str(db_path),
        "snapshot_id": snap.get("snapshot_id"),
        "total_symbols": len(sym_rows),
        "inheritance_edges": len(inh_rows),
        "counts_by_kind": counts,
    }


def _fts_phrase(q: str) -> str:
    tokens = [tok.strip() for tok in q.replace('"', " ").split() if tok.strip()]
    if not tokens:
        return ""
    parts = []
    for tok in tokens:
        if tok.endswith("*"):
            clean = tok[:-1].replace('"', "")
            if clean:
                parts.append(f'"{clean}"*')
        else:
            clean = tok.replace('"', "")
            parts.append(f'"{clean}"*')
    return " AND ".join(parts)


def query_index(
    db_path: Path,
    *,
    q: str | None = None,
    kind: str | None = None,
    package: str | None = None,
    owner: str | None = None,
    type_filter: str | None = None,
    offset: int | None = None,
    ancestors_of: str | None = None,
    subclasses_of: str | None = None,
    limit: int = 50,
) -> dict[str, Any]:
    """Query the private SQLite/FTS5 index."""
    db_path = ensure_outside_repo(db_path)
    if not db_path.is_file():
        raise FileNotFoundError(f"index not found: {db_path}")

    conn = sqlite3.connect(str(db_path))
    conn.row_factory = sqlite3.Row
    try:
        meta = dict(conn.execute("SELECT key, value FROM metadata").fetchall())

        if ancestors_of:
            rows = conn.execute(
                """
                SELECT class_path, class_name, super_name, depth, ancestor_name
                FROM inheritance
                WHERE class_name = ? OR class_path = ?
                ORDER BY class_path, depth
                """,
                (ancestors_of, ancestors_of),
            ).fetchall()
            return {"meta": meta, "mode": "ancestors", "target": ancestors_of, "results": [dict(r) for r in rows[:limit]]}

        if subclasses_of:
            rows = conn.execute(
                """
                SELECT class_path, class_name, super_name, depth, ancestor_name
                FROM inheritance
                WHERE ancestor_name = ? AND depth > 0
                ORDER BY depth, class_name
                LIMIT ?
                """,
                (subclasses_of, limit),
            ).fetchall()
            return {"meta": meta, "mode": "subclasses", "target": subclasses_of, "results": [dict(r) for r in rows]}

        where: list[str] = []
        params: list[Any] = []
        use_fts = bool(q and q.strip())
        if use_fts:
            fts_q = _fts_phrase(q or "")
            from_clause = "symbols s JOIN symbols_fts f ON f.rowid = s.id"
            where.append("symbols_fts MATCH ?")
            params.append(fts_q)
            order_clause = "ORDER BY CASE WHEN lower(s.name) = lower(?) THEN 0 ELSE 1 END, bm25(symbols_fts), s.kind, s.name"
            order_params = [q.strip()]
        else:
            from_clause = "symbols s"
            order_clause = "ORDER BY s.kind, s.name, s.owner"
            order_params = []

        if kind:
            where.append("s.kind = ?")
            params.append(kind)
        if package:
            where.append("s.package LIKE ?")
            params.append(f"%{package}%")
        if owner:
            where.append("(s.owner = ? OR s.owner LIKE ?)")
            params.extend([owner, f"%{owner}%"])
        if type_filter:
            where.append("s.type_repr LIKE ?")
            params.append(f"%{type_filter}%")
        if offset is not None:
            where.append("s.offset = ?")
            params.append(offset)

        where_sql = ("WHERE " + " AND ".join(where)) if where else ""
        sql = f"""
            SELECT s.kind, s.name, s.full_name, s.package, s.owner, s.owner_path,
                   s.type_repr, s.offset, s.offset_hex, s.size, s.flags, s.extra_json
            FROM {from_clause}
            {where_sql}
            {order_clause}
            LIMIT ?
        """
        rows = conn.execute(sql, [*params, *order_params, limit]).fetchall()
        results = []
        for r in rows:
            item = dict(r)
            if item.get("extra_json"):
                item["extra"] = json.loads(item.pop("extra_json"))
            else:
                item.pop("extra_json", None)
            results.append(item)
        return {"meta": meta, "mode": "search", "count": len(results), "results": results}
    finally:
        conn.close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_build = sub.add_parser("build", help="Build SQLite FTS5 index from a snapshot directory")
    p_build.add_argument("--snapshot", type=Path, required=True)
    p_build.add_argument("--db", type=Path, required=True)
    p_build.add_argument("--omissions", type=Path)

    p_query = sub.add_parser("query", help="Query the private SQLite FTS5 index")
    p_query.add_argument("--db", type=Path, required=True)
    p_query.add_argument("-q", "--query")
    p_query.add_argument("--kind")
    p_query.add_argument("--package")
    p_query.add_argument("--owner")
    p_query.add_argument("--type", dest="type_filter")
    p_query.add_argument("--offset", type=lambda x: int(x, 0))
    p_query.add_argument("--ancestors")
    p_query.add_argument("--subclasses")
    p_query.add_argument("--limit", type=int, default=50)

    args = parser.parse_args(argv)
    if args.cmd == "build":
        res = build_index(args.snapshot, args.db, omissions_path=args.omissions)
        print(json.dumps(res, indent=2))
        return 0
    res = query_index(
        args.db,
        q=args.query,
        kind=args.kind,
        package=args.package,
        owner=args.owner,
        type_filter=args.type_filter,
        offset=args.offset,
        ancestors_of=args.ancestors,
        subclasses_of=args.subclasses,
        limit=args.limit,
    )
    print(json.dumps(res, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
