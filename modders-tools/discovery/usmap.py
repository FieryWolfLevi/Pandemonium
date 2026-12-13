#!/usr/bin/env python3
"""Read, validate, and write uncompressed Unreal Engine `.usmap` v0/v1 files.

Matches the binary layout produced by `repo/native/pndm-ue/src/dump.rs`.
"""

from __future__ import annotations

import hashlib
import argparse
import json
import struct
from pathlib import Path
from typing import Any

USMAP_MAGIC = 0x30C4
USMAP_VERSION_INITIAL = 0
USMAP_VERSION_PACKAGE = 1
USMAP_COMPRESSION_NONE = 0

TYPE_CODE_TO_KIND: dict[int, str] = {
    0: "ByteProperty",
    1: "BoolProperty",
    2: "IntProperty",
    3: "FloatProperty",
    4: "ObjectProperty",
    5: "NameProperty",
    6: "DelegateProperty",
    7: "DoubleProperty",
    8: "ArrayProperty",
    9: "StructProperty",
    10: "StrProperty",
    11: "TextProperty",
    12: "InterfaceProperty",
    13: "MulticastDelegateProperty",
    14: "WeakObjectProperty",
    15: "LazyObjectProperty",
    16: "AssetObjectProperty",
    17: "SoftObjectProperty",
    18: "UInt64Property",
    19: "UInt32Property",
    20: "UInt16Property",
    21: "Int64Property",
    22: "Int16Property",
    23: "Int8Property",
    24: "MapProperty",
    25: "SetProperty",
    26: "EnumProperty",
    27: "FieldPathProperty",
    28: "OptionalProperty",
    29: "Utf8StrProperty",
    30: "AnsiStrProperty",
    31: "ClassProperty",
    32: "MulticastInlineDelegateProperty",
    33: "SoftClassProperty",
    0xFF: "Unknown",
}

KIND_TO_TYPE_CODE: dict[str, int] = {
    kind: code for code, kind in TYPE_CODE_TO_KIND.items()
}


class UsmapError(ValueError):
    """Raised when a `.usmap` payload is malformed or unsupported."""


class _Cursor:
    def __init__(self, data: bytes) -> None:
        self.data = data
        self.pos = 0

    def remaining(self) -> int:
        return len(self.data) - self.pos

    def read_bytes(self, n: int) -> bytes:
        if n < 0 or self.pos + n > len(self.data):
            raise UsmapError(f"truncated usmap at offset {self.pos} (need {n} bytes)")
        chunk = self.data[self.pos : self.pos + n]
        self.pos += n
        return chunk

    def read_u8(self) -> int:
        return self.read_bytes(1)[0]

    def read_u16(self) -> int:
        return struct.unpack("<H", self.read_bytes(2))[0]

    def read_u32(self) -> int:
        return struct.unpack("<I", self.read_bytes(4))[0]

    def read_i32(self) -> int:
        return struct.unpack("<i", self.read_bytes(4))[0]


def _resolve_name(names: list[str], idx: int, context: str) -> str:
    if idx < 0 or idx >= len(names):
        raise UsmapError(f"invalid name index {idx} in {context} (table len {len(names)})")
    return names[idx]


def _read_type(cur: _Cursor, names: list[str], depth: int = 0) -> dict[str, Any]:
    if depth > 16:
        raise UsmapError("property type nesting exceeded depth 16")
    code = cur.read_u8()
    kind = TYPE_CODE_TO_KIND.get(code, f"Unknown({code:#x})")
    node: dict[str, Any] = {
        "kind": kind,
        "code": code,
        "inner": None,
        "value": None,
        "struct": None,
        "enum": None,
    }
    if kind == "EnumProperty":
        node["inner"] = _read_type(cur, names, depth + 1)
        enum_idx = cur.read_i32()
        node["enum"] = _resolve_name(names, enum_idx, "EnumProperty")
    elif kind == "StructProperty":
        struct_idx = cur.read_i32()
        node["struct"] = _resolve_name(names, struct_idx, "StructProperty")
    elif kind in ("ArrayProperty", "SetProperty", "OptionalProperty"):
        node["inner"] = _read_type(cur, names, depth + 1)
    elif kind == "MapProperty":
        node["inner"] = _read_type(cur, names, depth + 1)
        node["value"] = _read_type(cur, names, depth + 1)
    return node


def read_usmap(data: bytes) -> dict[str, Any]:
    """Parse an uncompressed `.usmap` v0/v1 binary into a structured dict."""
    if len(data) < 12:
        raise UsmapError(f"usmap too short ({len(data)} bytes)")
    cur = _Cursor(data)
    magic = cur.read_u16()
    if magic != USMAP_MAGIC:
        raise UsmapError(f"bad usmap magic 0x{magic:04x} (expected 0x{USMAP_MAGIC:04x})")
    version = cur.read_u8()
    if version not in (USMAP_VERSION_INITIAL, USMAP_VERSION_PACKAGE):
        raise UsmapError(f"unsupported usmap version {version}")
    has_versioning = False
    if version >= USMAP_VERSION_PACKAGE:
        has_versioning = cur.read_u8() != 0
        if has_versioning:
            raise UsmapError("versioned usmap header (HasVersioning=true) is not supported")
    compression = cur.read_u8()
    if compression != USMAP_COMPRESSION_NONE:
        raise UsmapError(f"compressed usmap method {compression} is not supported")
    compressed_size = cur.read_u32()
    decompressed_size = cur.read_u32()
    if compressed_size != decompressed_size:
        raise UsmapError(
            f"uncompressed usmap size mismatch: compressed={compressed_size} decompressed={decompressed_size}"
        )
    if cur.remaining() != decompressed_size:
        raise UsmapError(
            f"payload size mismatch: header={decompressed_size} actual={cur.remaining()}"
        )

    payload = _Cursor(cur.read_bytes(decompressed_size))

    name_count = payload.read_u32()
    names: list[str] = []
    for _ in range(name_count):
        length = payload.read_u8()
        raw = payload.read_bytes(length)
        names.append(raw.decode("utf-8", errors="replace"))

    enum_count = payload.read_u32()
    enums: dict[str, list[str]] = {}
    for _ in range(enum_count):
        enum_name = _resolve_name(names, payload.read_i32(), "enum")
        entry_count = payload.read_u8()
        entries = [
            _resolve_name(names, payload.read_i32(), f"enum {enum_name} entry")
            for _ in range(entry_count)
        ]
        enums[enum_name] = entries

    struct_count = payload.read_u32()
    structs: dict[str, dict[str, Any]] = {}
    for _ in range(struct_count):
        struct_name = _resolve_name(names, payload.read_i32(), "struct")
        super_idx = payload.read_i32()
        super_name = (
            None
            if super_idx == -1
            else _resolve_name(names, super_idx, f"super of {struct_name}")
        )
        prop_count = payload.read_u16()
        serializable_count = payload.read_u16()
        props: list[dict[str, Any]] = []
        for _ in range(serializable_count):
            schema_idx = payload.read_u16()
            array_dim = payload.read_u8()
            prop_name = _resolve_name(names, payload.read_i32(), f"{struct_name} prop")
            prop_type = _read_type(payload, names)
            props.append(
                {
                    "schema_idx": schema_idx,
                    "array_dim": array_dim,
                    "name": prop_name,
                    "type": prop_type,
                }
            )
        structs[struct_name] = {
            "name": struct_name,
            "super": super_name,
            "prop_count": prop_count,
            "serializable_count": serializable_count,
            "properties": props,
        }

    if payload.remaining() != 0:
        raise UsmapError(f"trailing {payload.remaining()} bytes in usmap payload")

    return {
        "magic": magic,
        "version": version,
        "has_versioning": has_versioning,
        "compression": compression,
        "compressed_size": compressed_size,
        "decompressed_size": decompressed_size,
        "names": names,
        "enums": enums,
        "structs": structs,
    }


def _collect_type_names(type_node: dict[str, Any], names: set[str]) -> None:
    kind = type_node.get("kind", "Unknown")
    if kind == "StructProperty":
        names.add(type_node.get("struct") or "UnknownStruct")
    enum_name = type_node.get("enum")
    if enum_name:
        names.add(enum_name)
    if type_node.get("inner"):
        _collect_type_names(type_node["inner"], names)
    if type_node.get("value"):
        _collect_type_names(type_node["value"], names)


def _write_type(out: bytearray, type_node: dict[str, Any], name_index: dict[str, int]) -> None:
    kind = type_node.get("kind", "Unknown")
    enum_name = type_node.get("enum")
    if kind == "EnumProperty" and not enum_name:
        inner = type_node.get("inner") or {}
        kind = inner.get("kind") or "ByteProperty"
    out.append(KIND_TO_TYPE_CODE.get(kind, 0xFF))
    if kind == "EnumProperty":
        inner = type_node.get("inner") or {"kind": "ByteProperty"}
        _write_type(out, inner, name_index)
        if not enum_name or enum_name not in name_index:
            raise UsmapError(f"enum {enum_name!r} missing from name table")
        out.extend(struct.pack("<i", name_index[enum_name]))
    elif kind == "StructProperty":
        struct_name = type_node.get("struct") or "UnknownStruct"
        if struct_name not in name_index:
            raise UsmapError(f"struct {struct_name!r} missing from name table")
        out.extend(struct.pack("<i", name_index[struct_name]))
    elif kind in ("ArrayProperty", "SetProperty", "OptionalProperty"):
        inner = type_node.get("inner") or {"kind": "Unknown"}
        _write_type(out, inner, name_index)
    elif kind == "MapProperty":
        inner = type_node.get("inner") or {"kind": "Unknown"}
        value = type_node.get("value") or {"kind": "Unknown"}
        _write_type(out, inner, name_index)
        _write_type(out, value, name_index)


def _iter_packages(dump: dict[str, Any]) -> list[dict[str, Any]]:
    if "packages" in dump and isinstance(dump["packages"], list):
        return dump["packages"]
    if "classes" in dump or "structs" in dump or "enums" in dump:
        return [dump]
    raise UsmapError("dump dictionary has neither 'packages' nor 'classes'/'structs'/'enums'")


def write_usmap(dump: dict[str, Any], version: int = USMAP_VERSION_INITIAL) -> bytes:
    """Encode a reflection dump or merged snapshot into uncompressed `.usmap` v0/v1."""
    if version not in (USMAP_VERSION_INITIAL, USMAP_VERSION_PACKAGE):
        raise UsmapError(f"unsupported usmap version {version} (expected 0 or 1)")

    packages = _iter_packages(dump)
    names_set: set[str] = set()
    enums_map: dict[str, dict[str, Any]] = {}
    structs_map: dict[str, dict[str, Any]] = {}

    for pkg in packages:
        for st in list(pkg.get("classes", [])) + list(pkg.get("structs", [])):
            name = st["name"]
            if name not in structs_map:
                structs_map[name] = st
            names_set.add(name)
            if st.get("super"):
                names_set.add(st["super"])
            for prop in st.get("properties", []):
                names_set.add(prop["name"])
                type_node = prop.get("type") or {"kind": prop.get("kind", "Unknown")}
                _collect_type_names(type_node, names_set)
        for en in pkg.get("enums", []):
            name = en["name"]
            if name not in enums_map:
                enums_map[name] = en
            names_set.add(name)
            for entry_name in (en.get("values") or {}).keys():
                names_set.add(entry_name)

    sorted_names = sorted(names_set)
    name_index: dict[str, int] = {}
    for idx, name in enumerate(sorted_names):
        encoded = name.encode("utf-8")
        if len(encoded) > 255:
            raise UsmapError(f"name {name!r} exceeds 255 UTF-8 bytes ({len(encoded)})")
        name_index[name] = idx

    payload = bytearray()
    payload.extend(struct.pack("<I", len(sorted_names)))
    for name in sorted_names:
        encoded = name.encode("utf-8")
        payload.append(len(encoded))
        payload.extend(encoded)

    sorted_enums = sorted(enums_map.items())
    payload.extend(struct.pack("<I", len(sorted_enums)))
    for name, en in sorted_enums:
        payload.extend(struct.pack("<i", name_index[name]))
        values = en.get("values") or {}
        if isinstance(values, dict):
            entries = sorted(values.items(), key=lambda kv: (kv[1], kv[0]))
            entry_names = [k for k, _ in entries[:255]]
        else:
            entry_names = [str(item["name"]) for item in values[:255]]
        payload.append(len(entry_names))
        for ename in entry_names:
            payload.extend(struct.pack("<i", name_index[ename]))

    sorted_structs = sorted(structs_map.items())
    payload.extend(struct.pack("<I", len(sorted_structs)))
    for name, st in sorted_structs:
        payload.extend(struct.pack("<i", name_index[name]))
        super_name = st.get("super")
        super_idx = name_index[super_name] if super_name and super_name in name_index else -1
        payload.extend(struct.pack("<i", super_idx))
        props = st.get("properties", [])
        prop_count = sum(max(1, int(p.get("array_dim", 1))) for p in props)
        if prop_count > 65535 or len(props) > 65535:
            raise UsmapError(f"struct {name!r} exceeds 65535 property slots")
        payload.extend(struct.pack("<HH", prop_count, len(props)))
        slot = 0
        for p in props:
            dim = max(1, min(255, int(p.get("array_dim", 1))))
            payload.extend(struct.pack("<HB", slot, dim))
            payload.extend(struct.pack("<i", name_index[p["name"]]))
            type_node = p.get("type") or {"kind": p.get("kind", "Unknown")}
            _write_type(payload, type_node, name_index)
            slot = min(65535, slot + max(1, int(p.get("array_dim", 1))))

    header = bytearray()
    header.extend(struct.pack("<HB", USMAP_MAGIC, version))
    if version >= USMAP_VERSION_PACKAGE:
        header.append(0)  # HasVersioning = false
    header.append(USMAP_COMPRESSION_NONE)
    header.extend(struct.pack("<II", len(payload), len(payload)))
    return bytes(header) + bytes(payload)


def validate_usmap_file(path: Path) -> dict[str, Any]:
    """Read and validate a `.usmap` file, returning summary statistics."""
    raw = path.read_bytes()
    parsed = read_usmap(raw)
    prop_total = sum(len(s["properties"]) for s in parsed["structs"].values())
    return {
        "path": str(path),
        "sha256": hashlib.sha256(raw).hexdigest(),
        "bytes": len(raw),
        "version": parsed["version"],
        "names": len(parsed["names"]),
        "enums": len(parsed["enums"]),
        "structs": len(parsed["structs"]),
        "properties": prop_total,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)
    validate = sub.add_parser("validate", help="Validate a local .usmap and print its summary")
    validate.add_argument("path", type=Path)
    args = parser.parse_args(argv)
    print(json.dumps(validate_usmap_file(args.path), indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
