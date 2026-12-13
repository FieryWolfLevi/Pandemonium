#!/usr/bin/env python3
"""Generate local EmmyLua/LuaLS annotations from a reflection snapshot or index."""

from __future__ import annotations

import argparse
import gzip
import json
import re
import sqlite3
from pathlib import Path
from typing import Any


def ident(value: str) -> str:
    value = re.sub(r"[^A-Za-z0-9_]", "_", value)
    if not value or value[0].isdigit():
        value = "_" + value
    return value


def lua_type(node: dict[str, Any] | None) -> str:
    if not node:
        return "any"
    kind = node.get("kind", "Unknown")
    simple = {
        "BoolProperty": "boolean", "ByteProperty": "integer", "Int8Property": "integer",
        "Int16Property": "integer", "IntProperty": "integer", "Int64Property": "integer",
        "UInt16Property": "integer", "UInt32Property": "integer", "UInt64Property": "integer",
        "FloatProperty": "number", "DoubleProperty": "number", "StrProperty": "string",
        "NameProperty": "string", "TextProperty": "string", "ObjectProperty": "UObject",
        "ClassProperty": "UClass", "SoftObjectProperty": "UObject", "Unknown": "any",
    }
    if kind == "StructProperty": return ident(str(node.get("struct") or "table"))
    if kind == "EnumProperty": return ident(str(node.get("enum") or "integer"))
    if kind in ("ArrayProperty", "SetProperty"): return f"{lua_type(node.get('inner'))}[]"
    if kind == "MapProperty": return f"table<{lua_type(node.get('inner'))}, {lua_type(node.get('value'))}>"
    return simple.get(kind, "any")


def node_from_repr(value: str | None) -> dict[str, Any]:
    """Convert the compact type summary used by discovery.sqlite back to a type node."""
    text = (value or "Unknown").strip()
    if text.startswith("Struct<") and text.endswith(">"):
        return {"kind": "StructProperty", "struct": text[7:-1]}
    if text.startswith("Enum<") and text.endswith(">"):
        return {"kind": "EnumProperty", "enum": text[5:-1]}
    if "<" not in text or not text.endswith(">"):
        return {"kind": text}
    kind, body = text.split("<", 1)
    body = body[:-1]
    if kind == "MapProperty":
        depth = 0
        split_at = None
        for i, char in enumerate(body):
            if char == "<": depth += 1
            elif char == ">": depth -= 1
            elif char == "," and depth == 0:
                split_at = i; break
        if split_at is not None:
            return {"kind": kind, "inner": node_from_repr(body[:split_at]), "value": node_from_repr(body[split_at + 1:])}
    return {"kind": kind, "inner": node_from_repr(body)}


def read_snapshot(path: Path) -> dict[str, Any]:
    if path.is_dir():
        path = next((p for p in (path / "snapshot.json", path / "snapshot.json.gz") if p.is_file()), path / "snapshot.json")
    if path.suffix == ".sqlite":
        return read_index(path)
    opener = gzip.open if path.suffix == ".gz" else open
    with opener(path, "rt", encoding="utf-8") as f:
        return json.load(f)


def read_index(path: Path) -> dict[str, Any]:
    """Rehydrate the public symbol data retained by index_snapshot.py."""
    db = sqlite3.connect(f"file:{path.resolve()}?mode=ro", uri=True)
    db.row_factory = sqlite3.Row
    classes: dict[str, dict[str, Any]] = {}
    structs: dict[str, dict[str, Any]] = {}
    enums: dict[str, dict[str, Any]] = {}
    packages: dict[str, dict[str, Any]] = {}
    try:
        rows = db.execute("SELECT * FROM symbols WHERE kind IN ('class','struct','property','function','param','enum','enum_value') ORDER BY id")
        for r in rows:
            kind, name, full, pkg, owner, owner_path = (r[k] for k in ("kind", "name", "full_name", "package", "owner", "owner_path"))
            pkg = pkg or "Unknown"
            group = packages.setdefault(pkg, {"package": pkg, "classes": [], "structs": [], "enums": []})
            extra = json.loads(r["extra_json"] or "{}")
            if kind in ("class", "struct"):
                obj = {"name": name, "path": full, "package": pkg, "super": extra.get("super"), "properties": [], "functions": []}
                (classes if kind == "class" else structs)[full] = obj
                group["classes" if kind == "class" else "structs"].append(obj)
            elif kind == "enum":
                obj = {"name": name, "path": full, "package": pkg, "values": extra.get("values", {})}
                enums[full] = obj; group["enums"].append(obj)
            elif kind == "property":
                target = classes.get(owner_path) or structs.get(owner_path)
                if target is not None: target["properties"].append({"name": name, "type": node_from_repr(r["type_repr"])})
            elif kind == "function":
                target = classes.get(owner_path) or structs.get(owner_path)
                if target is not None: target["functions"].append({"name": name, "params": [], "return": None, "_path": full})
            elif kind == "param":
                target = classes.get(owner_path.rsplit(":", 1)[0]) or structs.get(owner_path.rsplit(":", 1)[0])
                if target is not None:
                    fn = next((f for f in target["functions"] if f["_path"] == owner_path), None)
                    if fn:
                        if extra.get("role") == "return": fn["return"] = {"name": name, "type": node_from_repr(r["type_repr"])}
                        else: fn["params"].append({"name": name, "type": node_from_repr(r["type_repr"])})
    finally:
        db.close()
    for obj in [*classes.values(), *structs.values()]:
        for fn in obj["functions"]: fn.pop("_path", None)
    return {"packages": list(packages.values()), "classes": classes, "structs": structs, "enums": enums}


def generate(snapshot: dict[str, Any], out_dir: Path, filter_text: str | None = None) -> dict[str, int]:
    if "packages" in snapshot and isinstance(snapshot["packages"], list):
        packages = snapshot["packages"]
    else:
        packages = []
        grouped: dict[str, dict[str, Any]] = {}
        for key in ("classes", "structs", "enums"):
            for value in (snapshot.get(key) or {}).values():
                pkg = value.get("package") or value.get("path", "Unknown").split(".", 1)[0]
                grouped.setdefault(pkg, {"package": pkg, "classes": [], "structs": [], "enums": []})[key].append(value)
        packages = list(grouped.values())
    filt = filter_text.casefold() if filter_text else None
    out_dir = out_dir.resolve()
    if "repo" in (part.lower() for part in out_dir.parts):
        raise ValueError(f"refusing to write local SDK inside repo/: {out_dir}")
    out_dir.mkdir(parents=True, exist_ok=True)
    counts = {"packages": 0, "classes": 0, "structs": 0, "enums": 0}
    for pkg in sorted(packages, key=lambda x: x.get("package", "")):
        package = pkg.get("package", "Unknown")
        if filt and filt not in package.casefold(): continue
        lines = ["---@meta", f"--- Local reflection SDK for {package}", ""]
        for key, label in (("classes", "class"), ("structs", "struct")):
            for obj in sorted(pkg.get(key, []), key=lambda x: x.get("name", "")):
                name = ident(obj.get("name", "Unknown")); parent = obj.get("super")
                lines.append(f"---@class {name}" + (f" : {ident(parent)}" if parent else ""))
                for prop in obj.get("properties", []):
                    typ = lua_type(prop.get("type") or {"kind": prop.get("kind")})
                    lines.append(f"---@field {ident(prop.get('name', 'field'))} {typ}")
                lines.append(f"local {name} = {{}}")
                for fn in sorted(obj.get("functions", []), key=lambda x: x.get("name", "")):
                    params = fn.get("params", [])
                    for p in params: lines.append(f"---@param {ident(p.get('name', 'arg'))} {lua_type(p.get('type') or {'kind': p.get('kind')})}")
                    ret = fn.get("return")
                    if ret: lines.append(f"---@return {lua_type(ret.get('type') or {'kind': ret.get('kind')})}")
                    signature = ", ".join(ident(p.get("name", "arg")) for p in params)
                    lines.extend((f"function {name}:{ident(fn.get('name', 'Function'))}({signature}) end", ""))
                lines.append(""); counts[key] += 1
        for en in sorted(pkg.get("enums", []), key=lambda x: x.get("name", "")):
            name = ident(en.get("name", "Enum")); lines.append(f"---@enum {name}")
            lines.append(f"local {name} = {{")
            for key, value in sorted((en.get("values") or {}).items()): lines.append(f"    {ident(str(key))} = {value},")
            lines.extend(("}", "")); counts["enums"] += 1
        filename = re.sub(r"[^A-Za-z0-9_.-]+", "_", package.strip("/")) or "Unknown"
        (out_dir / f"{filename}.lua").write_text("\n".join(lines).rstrip() + "\n", encoding="utf-8")
        counts["packages"] += 1
    return counts


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--input", type=Path, required=True, help="snapshot.json[.gz], snapshot directory, or discovery.sqlite")
    parser.add_argument("--out", type=Path, required=True, help="local SDK output folder (outside repo/)")
    parser.add_argument("--filter", help="case-insensitive package substring, e.g. /Script/Bacchus")
    args = parser.parse_args(argv)
    print(json.dumps(generate(read_snapshot(args.input), args.out, args.filter), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
