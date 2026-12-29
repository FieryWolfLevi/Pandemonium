#!/usr/bin/env python3
"""Check a Pandemonium mod and build a shareable ZIP without launching the game.

Static checks never execute mod Lua and never prove live behaviour. They mirror the
loader manifest rules, the shipped JSON schemas and the installer ``pndm validate``
/ ``pndm pack`` conventions. When the installer CLI is not available the bundled
checker/packer uses the same schemas and ZIP/SHA256SUMS layout, and prints the
setup step for enabling the installer CLI later.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass, field
import hashlib
import json
import math
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Any, Iterable
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
import modpack  # noqa: E402

EXIT_OK = 0
EXIT_ERRORS = 1
EXIT_USAGE = 2

# Must match loader/PandemoniumLoader/Scripts/core/version.lua.
KNOWN_API_VERSION = "1.5.0"
MOD_ID_RE = re.compile(r"^[A-Za-z0-9_]+$")
PATH_BAD_RE = re.compile(r'[<>|"?*]')
SEMVER_DIGITS_RE = re.compile(r"^\d+(?:\.\d+){0,2}$")

ERROR = "error"
WARNING = "warning"
OPTIONAL = "optional"

# Local state / private exports that must never ship in a mod ZIP.
LOCAL_STATE_FILES = {"config.json", "data.json", "state.json", "perf.csv"}
EXCLUDED_TOP_NAMES = {
    "logs": "logs are local state",
    "log": "logs are local state",
    "saves": "saves are local player data",
    "save": "saves are local player data",
    "crash": "crash diagnostics are local state",
    "cache": "cache files are local state",
    "reference": "reference exports contain private game data",
    "references": "reference exports contain private game data",
    ".sdk": "SDK files are workspace-local",
    "sdk": "SDK files are workspace-local",
    "DumpReflection": "reflection dumps are SDK/workspace files",
    "update": "loader update staging is local state",
}
EXCLUDED_SUFFIXES = (".log", ".sav", ".save", ".usmap", ".sqlite")
EXCLUDED_EXACT = {
    ".pandemonium-workspace.json",
    "snapshot.json",
    "snapshot.json.gz",
    "discovery.sqlite",
    "PandemoniumLoader.log",
}
INSTALLER_SETUP = (
    "Install PandemoniumInstaller in an absolute trusted PATH directory outside current-folder, workspace "
    "and project folders (or symlink/rename it as `pndm` there), set PANDEMONIUM_PNDM/PNDM_BIN to a trusted "
    "executable, or opt in with `--pndm /path/to/PandemoniumInstaller`. Relative/empty PATH entries, the "
    "implicit Windows current directory and aliases into current-folder/workspace/project folders are ignored. "
    "Project, workspace and current-folder binaries are never run automatically."
)


ARCHIVE_MAX_ENTRY_BYTES = modpack.ARCHIVE_MAX_ENTRY_BYTES
ARCHIVE_MAX_FILES = modpack.ARCHIVE_MAX_FILES
ARCHIVE_MAX_FILE_BYTES = modpack.ARCHIVE_MAX_FILE_BYTES
ARCHIVE_MAX_TOTAL_BYTES = modpack.ARCHIVE_MAX_TOTAL_BYTES  # packed bytes including header allowance must fit below 4 GiB
RESERVED_WINDOWS_NAMES = modpack.RESERVED_WINDOWS_NAMES
SCHEMA_FILES = ("mod.schema.json", "drinks.schema.json", "cards.schema.json")
INSTALLER_NAMES = ("pndm", "pndm.exe", "PandemoniumInstaller", "PandemoniumInstaller.exe")


def _portable_archive_problem(relative: str) -> str | None:
    """Return why a relative archive entry is unsafe/nonportable, or None."""
    return modpack.portable_entry_problem(relative)


def _validate_archive_sizes(
    sizes: list[tuple[str, int]], issues: list[Issue], mod: str
) -> None:
    """Enforce ZIP/backend file count and size limits using stat sizes only."""
    if len(sizes) > ARCHIVE_MAX_FILES:
        issues.append(
            Issue(
                ERROR,
                mod,
                "(archive)",
                observed=f"{len(sizes)} files (limit {ARCHIVE_MAX_FILES})",
                fix=f"split the mod or remove files so the ZIP has at most {ARCHIVE_MAX_FILES} entries.",
            )
        )
    total = 0
    for relative, size in sorted(sizes):
        if size < 0:
            issues.append(
                Issue(ERROR, mod, relative, observed=f"invalid size {size}", fix="replace the file with a readable regular file")
            )
            continue
        if size > ARCHIVE_MAX_FILE_BYTES:
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    relative,
                    observed=f"{size} bytes (limit {ARCHIVE_MAX_FILE_BYTES})",
                    fix=f"reduce {relative} below 4 GiB (limit {ARCHIVE_MAX_FILE_BYTES} bytes) or split it into smaller original files.",
                )
            )
        total += size
    if total + len(sizes) * 128 > ARCHIVE_MAX_TOTAL_BYTES:
        issues.append(
            Issue(
                ERROR,
                mod,
                "(archive)",
                observed=f"{total} uncompressed bytes in {len(sizes)} files (limit {ARCHIVE_MAX_TOTAL_BYTES})",
                fix=(
                    f"reduce the combined mod size so the ZIP (including header space) fits under {ARCHIVE_MAX_TOTAL_BYTES} bytes (4 GiB)."
                ),
            )
        )


def _validate_archive_limits(
    included: dict[str, Path], issues: list[Issue], mod: str
) -> None:
    sizes: list[tuple[str, int]] = []
    for relative, path in sorted(included.items()):
        try:
            size = path.stat().st_size
        except OSError as exc:
            issues.append(Issue(ERROR, mod, relative, observed=str(exc), fix="make the file readable or remove it"))
            continue
        sizes.append((relative, size))
    _validate_archive_sizes(sizes, issues, mod)


def _validate_rooted_entries(
    included: list[str], mod: str, issues: list[Issue]
) -> None:
    """Validate the final <ModId>/<entry> names and the ModId root component."""
    root_problem = _portable_archive_problem(mod)
    root_reserved = root_problem is not None and "reserved Windows device name" in root_problem
    if root_problem is not None:
        issues.append(
            Issue(
                ERROR,
                mod,
                f"{mod}/",
                observed=_observed_text(mod),
                fix=(
                    f"rename the mod folder/id ({mod}) so the rooted ZIP root is one portable path component "
                    f"({root_problem}; the loader and Windows extraction cannot use a reserved device name, "
                    "control characters, trailing space/dot or a component over 240 UTF-8 bytes)."
                ),
            )
        )
    for relative in included:
        full = f"{mod}/{relative}"
        problem = _portable_archive_problem(full)
        if problem is None:
            continue
        if root_reserved and problem == root_problem:
            continue
        issues.append(
            Issue(
                ERROR,
                mod,
                full,
                observed=_observed_text(full),
                fix=(
                    f"{full} {problem}. Shorten the ModId/folder or file path so every rooted ZIP entry "
                    f"(including {mod}/) is portable (UTF-8, forward slashes, no backslash/colon/control/<>|\"?*, "
                    f"reserved Windows device names or trailing space/dot, at most {ARCHIVE_MAX_ENTRY_BYTES} bytes)."
                ),
            )
        )


def _display_text(value: str) -> str:
    """Make arbitrary file names printable without changing ordinary names."""
    out: list[str] = []
    for char in value:
        code = ord(char)
        if 0xDC80 <= code <= 0xDCFF:
            out.append(f"\\x{code - 0xDC00:02x}")
        elif code < 32 or code == 127:
            out.append(json.dumps(char)[1:-1])
        else:
            out.append(char)
    return "".join(out)


@dataclass
class Issue:
    severity: str
    mod: str
    file: str
    field: str = ""
    line: int | None = None
    column: int | None = None
    observed: str = ""
    fix: str = ""
    note: str = ""

    def render(self) -> str:
        label = self.severity.upper()
        location = _display_text(self.file) if self.file else "(mod)"
        head = f"{label} [{_display_text(self.mod)}] {location}"
        if self.line is not None:
            head += f": line {self.line}"
            if self.column is not None:
                head += f", column {self.column}"
            if self.field:
                head += f" ({_display_text(self.field)})"
        elif self.field:
            head += f": field {_display_text(self.field)}"
        parts: list[str] = []
        if self.observed:
            parts.append(f"observed {self.observed}")
        if self.note:
            parts.append(self.note)
        if self.fix:
            parts.append(f"fix: {self.fix}")
        return head + ": " + "; ".join(parts)

    def to_dict(self) -> dict:
        return {
            "severity": self.severity,
            "mod": self.mod,
            "file": self.file,
            "field": self.field,
            "line": self.line,
            "column": self.column,
            "observed": self.observed,
            "fix": self.fix,
            "note": self.note,
            "message": self.render(),
        }


@dataclass
class SchemaProblem:
    path: list[Any]
    keyword: str
    message: str
    expected: Any = None


def _is_number(value: Any) -> bool:
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return False
    if isinstance(value, int):
        return True
    return math.isfinite(value)


def _is_integer(value: Any) -> bool:
    if isinstance(value, bool) or not _is_number(value):
        return False
    return isinstance(value, int) or value.is_integer()


def _integral_id(value: Any) -> int | None:
    """Normalize a finite integral JSON number (decimal/exponent forms included)."""
    if not _is_integer(value):
        return None
    return int(value)


def _type_ok(value: Any, kind: str) -> bool:
    if kind == "object":
        return isinstance(value, dict)
    if kind == "array":
        return isinstance(value, list)
    if kind == "string":
        return isinstance(value, str)
    if kind == "integer":
        return _is_integer(value)
    if kind == "number":
        return _is_number(value)
    if kind == "boolean":
        return isinstance(value, bool)
    if kind == "null":
        return value is None
    return True


def _json_equal(a: Any, b: Any) -> bool:
    if isinstance(a, bool) or isinstance(b, bool):
        return isinstance(a, bool) and isinstance(b, bool) and a == b
    if _is_number(a) and _is_number(b):
        return a == b
    if type(a) is not type(b):
        return False
    if isinstance(a, list):
        return len(a) == len(b) and all(_json_equal(x, y) for x, y in zip(a, b))
    if isinstance(a, dict):
        return a.keys() == b.keys() and all(_json_equal(a[k], b[k]) for k in a)
    return a == b


def _resolve_ref(root: dict, ref: str) -> dict:
    if not ref.startswith("#/"):
        raise ValueError(f"unsupported schema reference {ref!r}")
    node: Any = root
    for raw in ref[2:].split("/"):
        part = raw.replace("~1", "/").replace("~0", "~")
        node = node[part]
    return node


def _type_matches(value: Any, schema: dict) -> bool:
    kind = schema.get("type")
    return kind is None or _type_ok(value, kind)


def _branch_preference(value: Any, branches: list[dict]) -> int:
    """Pick the branch whose declared shape and fields best match the observed value."""
    best_index = 0
    best_score = -1_000_000
    for index, branch in enumerate(branches):
        score = 0
        if branch.get("type"):
            score += 100 if _type_ok(value, branch["type"]) else -100
        if isinstance(value, dict):
            properties = branch.get("properties")
            if isinstance(properties, dict):
                score += 10 * sum(1 for key in value if key in properties)
                for key in properties:
                    if key in value:
                        score += 1
            for key in branch.get("required", []):
                if key in value:
                    score += 20
                else:
                    score -= 20
            if branch.get("additionalProperties") is False and isinstance(properties, dict):
                unknown = [key for key in value if key not in properties]
                score -= 5 * len(unknown)
        if score > best_score:
            best_score = score
            best_index = index
    return best_index


def _iter_schema_errors(
    value: Any, schema: Any, root: dict, path: list[Any]
) -> Iterable[SchemaProblem]:
    if not isinstance(schema, dict):
        return
    if "$ref" in schema:
        yield from _iter_schema_errors(value, _resolve_ref(root, schema["$ref"]), root, path)
        return
    if "allOf" in schema:
        for part in schema["allOf"]:
            yield from _iter_schema_errors(value, part, root, path)

    if "if" in schema:
        condition = list(_iter_schema_errors(value, schema["if"], root, path))
        if not condition:
            if "then" in schema:
                yield from _iter_schema_errors(value, schema["then"], root, path)
        elif "else" in schema:
            yield from _iter_schema_errors(value, schema["else"], root, path)

    if "oneOf" in schema or "anyOf" in schema:
        keyword = "oneOf" if "oneOf" in schema else "anyOf"
        branches = schema[keyword]
        results = [
            list(_iter_schema_errors(value, branch, root, path)) for branch in branches
        ]
        matches = [index for index, errors in enumerate(results) if not errors]
        if keyword == "oneOf":
            if len(matches) == 1:
                pass
            elif len(matches) > 1:
                yield SchemaProblem(path, keyword, "matches more than one allowed shape", keyword)
            else:
                preferred = _branch_preference(value, branches)
                chosen = results[preferred]
                if not chosen:
                    chosen = min(results, key=len)
                yield from chosen
        elif not matches:
            preferred = _branch_preference(value, branches)
            chosen = results[preferred]
            if not chosen:
                chosen = min(results, key=len)
            yield from chosen

    if "type" in schema and not _type_ok(value, schema["type"]):
        yield SchemaProblem(
            path,
            "type",
            f"expected {schema['type']}",
            schema["type"],
        )
        return

    if "const" in schema and not _json_equal(value, schema["const"]):
        yield SchemaProblem(path, "const", f"must be {schema['const']!r}", schema["const"])
    if "enum" in schema and not any(_json_equal(value, item) for item in schema["enum"]):
        yield SchemaProblem(
            path,
            "enum",
            "must be one of: " + ", ".join(json.dumps(item) for item in schema["enum"]),
            schema["enum"],
        )

    if isinstance(value, str):
        if "minLength" in schema and len(value) < schema["minLength"]:
            yield SchemaProblem(
                path, "minLength", f"must be at least {schema['minLength']} character(s)", schema["minLength"]
            )
        if "maxLength" in schema and len(value) > schema["maxLength"]:
            yield SchemaProblem(
                path, "maxLength", f"must be at most {schema['maxLength']} character(s)", schema["maxLength"]
            )
        if "pattern" in schema:
            try:
                matched = re.search(schema["pattern"], value)
            except re.error:
                matched = True
            if not matched:
                yield SchemaProblem(
                    path, "pattern", f"does not match {schema['pattern']}", schema["pattern"]
                )

    if _is_number(value):
        if "minimum" in schema and value < schema["minimum"]:
            yield SchemaProblem(
                path, "minimum", f"must be >= {schema['minimum']}", schema["minimum"]
            )
        if "maximum" in schema and value > schema["maximum"]:
            yield SchemaProblem(
                path, "maximum", f"must be <= {schema['maximum']}", schema["maximum"]
            )

    if isinstance(value, dict):
        properties = schema.get("properties", {})
        for key in schema.get("required", []):
            if key not in value:
                yield SchemaProblem(path + [key], "required", "is required", key)
        if "minProperties" in schema and len(value) < schema["minProperties"]:
            yield SchemaProblem(
                path, "minProperties", f"needs at least {schema['minProperties']} property(ies)", schema["minProperties"]
            )
        if "propertyNames" in schema:
            for key in value:
                errors = list(_iter_schema_errors(key, schema["propertyNames"], root, path + [key]))
                if errors:
                    yield SchemaProblem(
                        path + [key],
                        "propertyNames",
                        f"property name {key!r} is not allowed",
                        schema["propertyNames"],
                    )
        additional = schema.get("additionalProperties", True)
        for key, item in value.items():
            if key in properties:
                yield from _iter_schema_errors(item, properties[key], root, path + [key])
            elif additional is False:
                yield SchemaProblem(
                    path + [key],
                    "additionalProperties",
                    "is not a documented field",
                    False,
                )
            elif isinstance(additional, dict):
                yield from _iter_schema_errors(item, additional, root, path + [key])

    if isinstance(value, list):
        if "minItems" in schema and len(value) < schema["minItems"]:
            yield SchemaProblem(
                path, "minItems", f"needs at least {schema['minItems']} item(s)", schema["minItems"]
            )
        if "maxItems" in schema and len(value) > schema["maxItems"]:
            yield SchemaProblem(
                path, "maxItems", f"needs at most {schema['maxItems']} item(s)", schema["maxItems"]
            )
        if schema.get("uniqueItems"):
            for index in range(len(value)):
                for earlier in range(index):
                    if _json_equal(value[index], value[earlier]):
                        yield SchemaProblem(
                            path + [index], "uniqueItems", f"duplicates item[{earlier}]", True
                        )
                        break
        items = schema.get("items")
        if isinstance(items, dict):
            for index, item in enumerate(value):
                yield from _iter_schema_errors(item, items, root, path + [index])
        elif isinstance(items, list):
            for index, item in enumerate(value):
                if index < len(items):
                    yield from _iter_schema_errors(item, items[index], root, path + [index])


def _schema_errors(value: Any, schema: dict) -> list[SchemaProblem]:
    return list(_iter_schema_errors(value, schema, schema, []))


def _format_path(parts: list[Any]) -> str:
    text = ""
    for part in parts:
        if isinstance(part, int):
            text += f"[{part}]"
        else:
            text += f".{part}" if text else str(part)
    return text or "(root)"


def _observed_text(value: Any, *, missing: bool = False) -> str:
    if missing:
        return "missing"
    try:
        if isinstance(value, str):
            return json.dumps(_display_text(value), ensure_ascii=False)
        text = json.dumps(value, ensure_ascii=False, separators=(",", ":"))
    except (TypeError, ValueError):
        text = repr(value)
    if len(text) > 160:
        text = text[:157] + "..."
    return text


def _walk(value: Any, parts: list[Any]) -> tuple[Any, bool]:
    node = value
    for part in parts:
        if isinstance(node, dict) and isinstance(part, str) and part in node:
            node = node[part]
        elif isinstance(node, list) and isinstance(part, int) and 0 <= part < len(node):
            node = node[part]
        else:
            return None, False
    return node, True


def _json_error_fix(exc: json.JSONDecodeError, line_text: str, next_text: str = "") -> str:
    message = exc.msg
    lower = message.lower()
    if "trailing comma" in lower:
        return (
            "remove the trailing comma before the closing brace/bracket; strict JSON "
            "does not allow trailing commas or comments"
        )
    if "property name enclosed in double quotes" in lower:
        stripped = line_text.rstrip()
        if ",," in stripped or ", ]" in stripped or ", }" in stripped:
            return "remove the extra comma; separate entries with a single comma"
        if stripped.endswith(",") or line_text.lstrip().startswith("}") or next_text.lstrip().startswith(("}", "]")):
            return (
                "remove the trailing comma before the closing brace/bracket; strict JSON "
                "does not allow trailing commas or comments"
            )
        return (
            "quote the field name with double quotes and add a comma only between entries; "
            "strict JSON does not allow single quotes or unquoted keys"
        )
    if "expecting ',' delimiter" in lower:
        return "add a ',' between the entries, or remove the extra text after the value"
    if "expecting ':' delimiter" in lower:
        return "add ':' between the field name and its value"
    if "unterminated string" in lower:
        return "close the string with a double quote, and escape any inner quote as \\\""
    if "extra data" in lower:
        return "remove the text after the JSON value; one file must contain exactly one JSON value"
    if "expecting value" in lower:
        return (
            "replace the observed token with a valid JSON value: a double-quoted string, "
            "number, true/false/null, array or object"
        )
    if "invalid \\escape" in lower or "escape" in lower:
        return "use a valid JSON escape such as \\n, \\t, \\\" or \\\\"
    return "make the file strict JSON: double-quoted keys and strings, no comments and no trailing commas"


class _StrictNumberError(ValueError):
    pass


def _json_nonfinite_problem(text: str) -> tuple[str, str, int, int] | None:
    """Find NaN/Infinity constants or finite-overflow number tokens outside strings.

    Returns (kind, token, line, column), or None when no such token is present.
    The real parser still validates the rest of the JSON syntax.
    """
    index = 0
    line = 1
    column = 1
    length = len(text)

    def advance(fragment: str) -> None:
        nonlocal line, column
        newlines = fragment.count("\n")
        if newlines:
            line += newlines
            column = len(fragment) - fragment.rfind("\n")
        else:
            column += len(fragment)

    while index < length:
        char = text[index]
        if char == '"':
            try:
                _, end = json.decoder.scanstring(text, index + 1, True)
            except ValueError:
                return None  # malformed string reported by the JSON parser
            advance(text[index:end])
            index = end
            continue
        constant = None
        for candidate in ("-Infinity", "Infinity", "NaN"):
            if text.startswith(candidate, index):
                after = index + len(candidate)
                if after >= length or not (text[after].isalnum() or text[after] == "_"):
                    constant = candidate
                    break
        if constant is not None:
            return ("constant", constant, line, column)
        if char == "-" or char.isdigit():
            match = re.match(r"-?(?:0|[1-9]\d*)(?:\.\d+)?(?:[eE][+-]?\d+)?", text[index:])
            if match:
                token = match.group(0)
                end = index + len(token)
                if end >= length or text[end] not in "0123456789.eE+-" or text[end] in "}], \t\r\n":
                    finite = True
                    try:
                        if any(marker in token for marker in ".eE"):
                            finite = math.isfinite(float(token))
                        else:
                            finite = math.isfinite(float(int(token)))
                    except (OverflowError, ValueError):
                        finite = False
                    if not finite:
                        return ("overflow", token, line, column)
                advance(token)
                index = end
                continue
        advance(char)
        index += 1
    return None


def _strict_json_loads(text: str) -> tuple[Any, str | None]:
    """Strict JSON decoder: rejects NaN/Infinity and numbers that overflow doubles."""
    problem = _json_nonfinite_problem(text)
    if problem is not None:
        kind, token, line, column = problem
        if kind == "constant":
            return None, f"constant:{token}:{line}:{column}"
        return None, f"overflow:{token}:{line}:{column}"

    def reject_constant(token: str) -> Any:
        raise _StrictNumberError(f"invalid JSON constant {token}")

    def parse_float(token: str) -> float:
        value = float(token)
        if not math.isfinite(value):
            raise _StrictNumberError(f"number out of range: {token}")
        return value

    def parse_int(token: str) -> int:
        value = int(token)
        try:
            finite = math.isfinite(float(value))
        except OverflowError:
            finite = False
        if not finite:
            raise _StrictNumberError(f"number out of range: {token}")
        return value

    return json.loads(
        text,
        parse_constant=reject_constant,
        parse_float=parse_float,
        parse_int=parse_int,
    ), None


def _read_json(
    path: Path, mod: str, rel: str, issues: list[Issue]
) -> tuple[Any, bool]:
    """Read a JSON file; report a specific error with line/column and fix. Returns (data, ok)."""
    try:
        text = path.read_text(encoding="utf-8")
    except FileNotFoundError:
        issues.append(
            Issue(
                ERROR,
                mod,
                rel,
                observed="file missing",
                fix=f"create {rel} in the mod folder (exact name and case)",
            )
        )
        return None, False
    except UnicodeDecodeError as exc:
        issues.append(
            Issue(
                ERROR,
                mod,
                rel,
                observed=f"invalid UTF-8 at byte {exc.start}",
                fix=f"save {rel} as UTF-8 text",
            )
        )
        return None, False
    except OSError as exc:
        issues.append(
            Issue(ERROR, mod, rel, observed=str(exc), fix=f"make {rel} readable and try again")
        )
        return None, False
    try:
        data, strict_error = _strict_json_loads(text)
    except json.JSONDecodeError as exc:
        lines = text.splitlines()
        line_text = lines[exc.lineno - 1].strip() if 0 < exc.lineno <= len(lines) else ""
        next_text = lines[exc.lineno].strip() if 0 < exc.lineno < len(lines) else ""
        observed = f"text {json.dumps(line_text, ensure_ascii=False)} ({exc.msg})"
        issues.append(
            Issue(
                ERROR,
                mod,
                rel,
                line=exc.lineno,
                column=exc.colno,
                observed=observed,
                fix=_json_error_fix(exc, line_text, next_text),
            )
        )
        return None, False
    except (_StrictNumberError, ValueError) as exc:
        token_match = re.search(r"(?:constant|out of range:?)\s*(\S+)", str(exc))
        token = token_match.group(1) if token_match else ""
        offset = text.find(token) if token else -1
        if offset >= 0:
            line = text.count("\n", 0, offset) + 1
            column = offset - text.rfind("\n", 0, offset)
        else:
            line, column = 1, 1
        kind = "constant" if "constant" in str(exc).lower() else "overflow"
        observed = f"{'constant' if kind == 'constant' else 'number'} {json.dumps(token or str(exc), ensure_ascii=False)} is not valid strict JSON"
        fix = (
            "replace NaN/Infinity/-Infinity with a finite JSON number or quoted string; strict JSON only accepts finite numbers and has no nonfinite constants"
            if kind == "constant"
            else "use a finite number within about ±1.7976931348623157e308 (or quote it as a string if it is text); numbers that overflow a double are not valid strict JSON"
        )
        issues.append(Issue(ERROR, mod, rel, line=line, column=column, observed=observed, fix=fix))
        return None, False
    if strict_error is not None:
        kind, token, line_text, column_text = strict_error.split(":", 3)
        line, column = int(line_text), int(column_text)
        observed = f"{'constant' if kind == 'constant' else 'number'} {json.dumps(token, ensure_ascii=False)} is not valid strict JSON"
        fix = (
            "replace NaN/Infinity/-Infinity with a finite JSON number or quoted string; strict JSON only accepts finite numbers and has no nonfinite constants"
            if kind == "constant"
            else "use a finite number within about ±1.7976931348623157e308 (or quote it as a string if it is text); numbers that overflow a double are not valid strict JSON"
        )
        issues.append(Issue(ERROR, mod, rel, line=line, column=column, observed=observed, fix=fix))
        return None, False
    return data, True


def _parse_version(value: Any) -> tuple[int, int, int, int] | None:
    if not isinstance(value, str):
        return None
    text = value.strip()
    if text.startswith("v"):
        text = text[1:]
    core = re.split(r"[-+]", text, maxsplit=1)[0]
    if not core or core.endswith(".") or ".." in core:
        return None
    parts = core.split(".")
    if not parts or len(parts) > 3:
        return None
    numbers = [0, 0, 0]
    for index, part in enumerate(parts):
        if not part or not re.fullmatch(r"\d+", part):
            return None
        numbers[index] = int(part)
    return numbers[0], numbers[1], numbers[2], len(parts)


def _compare_versions(a: tuple[int, int, int, int], b: tuple[int, int, int, int]) -> int:
    for index in range(3):
        if a[index] != b[index]:
            return -1 if a[index] < b[index] else 1
    return 0


def _parse_range_token(token: str) -> tuple[list[tuple[str, tuple[int, int, int, int]]] | None, str | None]:
    if token in ("*", "x", "X"):
        return [(">=", (0, 0, 0, 1))], None
    op = "="
    rest = token
    for prefix in (">=", "<="):
        if token.startswith(prefix):
            op, rest = prefix, token[len(prefix):]
            break
    else:
        if token[:1] in (">", "<", "^", "~", "="):
            op, rest = token[0], token[1:]
    stripped = rest
    wild = False
    for _ in range(2):
        for suffix in (".x", ".X", ".*"):
            if stripped.endswith(suffix):
                stripped = stripped[: -len(suffix)]
                wild = True
                break
    version = _parse_version(stripped)
    if version is None:
        return None, f"invalid version '{token}'"
    if wild and op != "=":
        return None, f"wildcards are only allowed in exact ranges ('{token}')"
    major, minor, patch, parts = version
    v = (major, minor, patch, parts)

    def cmp(o: str, number: tuple[int, int, int, int]) -> tuple[str, tuple[int, int, int, int]]:
        return (o, number)

    if op == "^":
        if major > 0 or parts == 1:
            hi = (major + 1, 0, 0, 3)
        elif minor > 0 or parts == 2:
            hi = (0, minor + 1, 0, 3)
        else:
            hi = (0, 0, patch + 1, 3)
        return [cmp(">=", v), cmp("<", hi)], None
    if op == "~":
        hi = (major + 1, 0, 0, 3) if parts == 1 else (major, minor + 1, 0, 3)
        return [cmp(">=", v), cmp("<", hi)], None
    if op == "=":
        if wild or parts < 3:
            hi = (major + 1, 0, 0, 3) if parts == 1 else (major, minor + 1, 0, 3)
            return [cmp(">=", v), cmp("<", hi)], None
        return [cmp("=", v)], None
    if op == ">" and parts < 3:
        lo = (major + 1, 0, 0, 3) if parts == 1 else (major, minor + 1, 0, 3)
        return [cmp(">=", lo)], None
    if op == "<=" and parts < 3:
        hi = (major + 1, 0, 0, 3) if parts == 1 else (major, minor + 1, 0, 3)
        return [cmp("<", hi)], None
    return [cmp(op, v)], None


def _parse_range(text: Any) -> tuple[list[tuple[str, tuple[int, int, int, int]]] | None, str | None]:
    if not isinstance(text, str) or not text.strip():
        return None, "empty range"
    comparators: list[tuple[str, tuple[int, int, int, int]]] = []
    for token in text.split():
        parsed, error = _parse_range_token(token)
        if error is not None or parsed is None:
            return None, error or "invalid range"
        comparators.extend(parsed)
    return comparators, None


def _satisfies(version: str, range_text: str) -> bool:
    parsed_version = _parse_version(version)
    comparators, error = _parse_range(range_text)
    if parsed_version is None or error is not None or comparators is None:
        return False
    for op, target in comparators:
        comparison = _compare_versions(parsed_version, target)
        if op == "=" and comparison != 0:
            return False
        if op == ">=" and comparison < 0:
            return False
        if op == ">" and comparison <= 0:
            return False
        if op == "<=" and comparison > 0:
            return False
        if op == "<" and comparison >= 0:
            return False
    return True


def _find_schemas(start: Path, explicit: Path | None = None) -> Path | None:
    if explicit is not None:
        try:
            return Path(explicit).expanduser().resolve()
        except OSError:
            return Path(explicit).expanduser().absolute()
    candidates: list[Path] = []
    env = os.environ.get("PANDEMONIUM_API_DIR")
    if env:
        candidates.append(Path(env).expanduser())
    here = Path(__file__).resolve()
    candidates.extend(
        [
            start / "api",
            start.parent / "api",
            start.parent.parent / "api",
            here.parent / "api",
            here.parents[1] / "api",
            here.parents[2] / "api",
        ]
    )
    for candidate in candidates:
        try:
            resolved = candidate.resolve()
        except OSError:
            continue
        if any((resolved / name).is_file() for name in SCHEMA_FILES):
            return resolved
    return None


def _load_required_schemas(
    schema_dir: Path | None, issues: list[Issue], mod: str
) -> dict[str, dict]:
    """Load every required shipped schema; missing/malformed files are errors."""
    loaded: dict[str, dict] = {}
    if schema_dir is None:
        return loaded
    for name in SCHEMA_FILES:
        path = schema_dir / name
        rel = f"api/{name}"
        fix = (
            f"restore the shipped {rel} file (re-run setup-workspace.sh or pass --schemas <api dir> "
            "with mod.schema.json, drinks.schema.json and cards.schema.json); required schema validation is not skipped silently."
        )
        try:
            text = path.read_text(encoding="utf-8")
        except FileNotFoundError:
            issues.append(
                Issue(ERROR, mod, rel, observed="shipped schema file missing", fix=fix)
            )
            continue
        except (OSError, UnicodeError) as exc:
            issues.append(
                Issue(ERROR, mod, rel, observed=f"could not read shipped schema: {exc}", fix=fix)
            )
            continue
        try:
            value = json.loads(text)
        except json.JSONDecodeError as exc:
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    rel,
                    observed=f"malformed JSON: {exc.msg} at line {exc.lineno}, column {exc.colno}",
                    fix=fix,
                )
            )
            continue
        if not isinstance(value, dict):
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    rel,
                    observed=f"expected a JSON object, got {type(value).__name__}",
                    fix=fix,
                )
            )
            continue
        loaded[name] = value
    return loaded


def _path_is_relative_file(value: str) -> bool:
    if not value or value.startswith(("/", "\\")):
        return False
    if ".." in value:
        return False
    if len(value) >= 2 and value[0].isalpha() and value[1] == ":":
        return False
    if PATH_BAD_RE.search(value):
        return False
    return True


def _inside(target: Path, root: Path) -> bool:
    try:
        target.relative_to(root)
        return True
    except ValueError:
        return False


def _exact_file(root: Path, relative: str) -> tuple[Path | None, str]:
    """Resolve a relative path component-by-component with exact case.

    Returns (path, reason) where reason is "", "missing", "not_file", "unsafe" or "outside".
    """
    if not _path_is_relative_file(relative):
        return None, "unsafe"
    current = root
    parts = [part for part in relative.replace("\\", "/").split("/") if part not in ("", ".")]
    if not parts:
        return None, "unsafe"
    for index, part in enumerate(parts):
        try:
            names = os.listdir(current)
        except OSError:
            return None, "missing"
        if part not in names:
            return None, "missing"
        current = current / part
        if current.is_symlink():
            try:
                resolved = current.resolve(strict=True)
            except OSError:
                return None, "missing"
            if not _inside(resolved, root.resolve()):
                return None, "outside"
    if not current.is_file():
        return None, "not_file"
    return current, ""


def _case_candidate(root: Path, relative: str, excluded: set[str] | None = None) -> str | None:
    wanted = relative.replace("\\", "/").strip("/").casefold()
    matches: list[str] = []
    for directory, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(
            name for name in dirnames if not name.startswith(".") and name not in {"logs", "saves", "crash", "cache"}
        )
        directory_path = Path(directory)
        for name in sorted(filenames):
            if excluded and name in excluded:
                continue
            try:
                rel = (directory_path / name).relative_to(root).as_posix()
            except ValueError:
                continue
            if rel.casefold() == wanted:
                matches.append(rel)
    return sorted(matches)[0] if matches else None


def _check_asset_path(
    root: Path,
    issues: list[Issue],
    *,
    mod: str,
    file: str,
    field: str,
    value: Any,
    excluded: set[str] | None = None,
) -> None:
    if not isinstance(value, str) or not value:
        return
    target, reason = _exact_file(root, value)
    if target is not None:
        return
    if reason == "unsafe":
        issues.append(
            Issue(
                ERROR,
                mod,
                file,
                field=field,
                observed=_observed_text(value),
                fix=f"{field} points to {value}; use a relative file path inside the mod folder without leading '/' or '\\\\', '..', a drive letter or <>|\\\"?*.",
            )
        )
        return
    if reason == "not_file":
        issues.append(
            Issue(
                ERROR,
                mod,
                file,
                field=field,
                observed=_observed_text(value),
                fix=f"{field} points to {value}; it is a folder, not a file. Point it to a file inside the mod folder.",
            )
        )
        return
    if reason == "outside":
        issues.append(
            Issue(
                ERROR,
                mod,
                file,
                field=field,
                observed=_observed_text(value),
                fix=f"{field} points to {value}; the link leads outside the mod folder, so the file cannot ship. Copy the real file into the mod folder and point to that copy.",
            )
        )
        return
    candidate = _case_candidate(root, value, excluded)
    if candidate is not None:
        issues.append(
            Issue(
                ERROR,
                mod,
                file,
                field=field,
                observed=_observed_text(value),
                fix=f"{field} points to {value}; the file is {candidate}. Match the filename exactly.",
            )
        )
    else:
        issues.append(
            Issue(
                ERROR,
                mod,
                file,
                field=field,
                observed=_observed_text(value),
                fix=f"{field} points to {value}; the file does not exist in the mod folder. Add the file at that exact path or update {field} to an existing relative file.",
            )
        )


def _https_url_problem(value: str) -> str | None:
    """Match the loader's isHttpsUrl: https scheme, host before /?#, no @ user info, no whitespace."""
    if any(char in " \t\n\r\f\v" for char in value):
        return "contains whitespace"
    if not value.startswith("https://"):
        return "does not start with https://"
    rest = value[len("https://"):]
    if not rest:
        return "has no host"
    host = re.match(r"[^/?#]*", rest).group(0)
    if not host:
        return "has no host before /, ? or #"
    if "@" in host:
        return "has user info (name@host) in the host"
    return None


def _update_asset_problem(value: str) -> str | None:
    if not value:
        return "is empty"
    if "/" in value or "\\" in value:
        return "contains a folder separator"
    if ".." in value:
        return "contains '..'"
    return None


def _manifest_fix(path: list[Any], problem: SchemaProblem, folder: str, mod_id: str) -> str:
    field_path = _format_path(path)
    if problem.keyword == "required":
        key = path[-1] if path else ""
        if key == "format":
            return 'add "format": 1 (the manifest format is always 1).'
        if key == "id":
            return f'set "id" to "{folder}" (letters, digits and underscores; it must equal the folder name).'
        if key == "name":
            return f'set "name" to non-empty display text, for example "{folder}".'
        if key == "version":
            return 'add "version": "1.0.0" (non-empty text; semver such as 1.0.0 is recommended).'
        if key in ("choices",):
            return 'add "choices": ["a", "b"] with one or more unique string choices.'
        if key == "default" and "settings" in path:
            return 'add "default" (required for key settings, for example "default": "F6").'
        return f'add the required field "{key}" (see api/mod.schema.json).'
    first = path[0] if path else ""
    if problem.keyword == "additionalProperties":
        key = path[-1] if path else ""
        if first == "update":
            return f'remove "{key}" from update; update accepts only "github", "asset" and "url", with exactly one of github or url.'
        return f'remove "{key}" or use a documented mod.json field (see api/mod.schema.json).'
    if field_path == "format":
        return 'set "format": 1 (always 1 for this manifest format).'
    if field_path == "id":
        return f'use only letters, digits and underscores and make id equal the folder name "{folder}" (for example "{folder if MOD_ID_RE.fullmatch(folder) else "My_Mod"}").'
    if field_path == "name":
        return 'set "name" to non-empty display text, for example "' + (folder or "My Mod") + '".'
    if field_path == "version":
        return 'set "version" to non-empty text such as "1.0.0".'
    if field_path in ("api", "apiVersion"):
        return f'use a semver range such as "^1.4" that includes mod API {KNOWN_API_VERSION} (for example "^1.4" or ">=1.4 <2").'
    if field_path == "game":
        return 'use a three-part game version such as "1.0.1" (for example "1.0.1").'
    if field_path in ("lua", "icon"):
        return f'use a relative file path inside the mod folder, for example "{field_path}": "main.lua" or "art/icon.png" (no "..", leading / or drive letter).'
    if first in ("homepage", "issues"):
        return 'use an https:// URL with a host, no whitespace and no user info (name@host), for example "https://example.com/mod".'
    if first == "update":
        if problem.keyword in ("oneOf", "anyOf"):
            return 'use exactly one of {"github": "owner/repo", "asset": "Mod-*.zip"} or {"url": "https://..."}; do not use both github and url.'
        if problem.keyword == "additionalProperties":
            return f'remove "{path[-1] if path else "extra"}" from update; update accepts only "github", "asset" and "url", with exactly one of github or url.'
        if field_path.endswith("github"):
            return 'set "update.github" to "owner/repo" (letters, digits, hyphen in owner; repo cannot be "." or "..").'
        if field_path.endswith("asset"):
            return f'set "update.asset" to a file-name glob such as "{mod_id or "MyMod"}-*.zip" (no /, \\ or ..).'
        if field_path.endswith("url"):
            return 'set "update.url" to an https:// URL with a host, no whitespace and no user info (name@host), for example "https://example.com/update.json".'
        return 'remove the unknown update field; update accepts only "github", "asset" and "url".'
    if first == "settings":
        return f'fix settings entry at {field_path or "settings[i]"} to match api/mod.schema.json: {problem.message}; see the setting fields key/type/default/choices.'
    if first in ("dependencies", "loadAfter"):
        return f'use mod ids made of letters, digits and underscores, without duplicates or the mod\'s own id (at {field_path or first}).'
    if first == "authors":
        return 'use an array of non-empty names, for example ["Your Name"]; remove duplicates.'
    if first == "permissions":
        return 'use lowercase capability names such as "network" (pattern ^[a-z][a-z0-9_.-]*$), without duplicates.'
    if first == "license":
        return 'set "license" to a short non-empty license name or SPDX id, for example "MIT".'
    if first in ("author", "description"):
        return f'set "{first}" to text (or remove it).'
    if first == "settings" or field_path.startswith("settings["):
        return f'fix the setting at {field_path} to match api/mod.schema.json: {problem.message}.'
    return f'change {field_path or "this field"} to match api/mod.schema.json ({problem.message}).'


def _content_fix(file: str, path: list[Any], problem: SchemaProblem) -> str:
    field_path = _format_path(path)
    last = path[-1] if path else ""
    key = "drinks" if file == "drinks.json" else "cards"
    if problem.keyword == "required" and path == [key]:
        return f'add a "{key}" array to {file} (for example {{"{key}": [{{"id": 2001, "name": "My Entry"}}]}}) or use a bare array of entries.'
    if last == "id":
        if problem.keyword in ("minimum", "maximum", "type"):
            return f"use an integer id from 1000 to 99999 (for example 2001); ids below 1000 belong to the game. Fix {field_path}."
        return f"set {field_path} to an integer from 1000 to 99999."
    if last == "name":
        if problem.keyword == "required":
            return f'add "name" to this {"drink" if file == "drinks.json" else "card"} (non-empty text 1..64 characters or an object of language -> text).'
        return f'set {field_path} to non-empty text (1 to 64 characters) or an object of language -> text.'
    if last == "description":
        return f'set {field_path} to text (or an object of language -> text; 1 to 4096 characters).'
    if last == "alcohol":
        return f'set {field_path} to an integer from -99 to 99 (0 is non-alcoholic, default 5).'
    if last == "tp":
        return f'set {field_path} to an integer from 0 to 99 (default 1; the game expects 1 to 3).'
    if last == "pool":
        return f'set {field_path} to one of: start, special, rule, card.'
    if last == "cards" or last == "weights":
        return f'use integer weights from 0 to 1000 with card keys such as "1", "2" (non-empty object).'
    if last == "reaction":
        return f'use a non-empty string (1..260 characters) or an array of 1..32 unique non-empty strings.'
    if last == "drawRate":
        return f'set {field_path} to an integer from 0 to 1000.'
    if last == "requiredAlcohol":
        return f'use an integer or an array of 1..4 integers for {field_path}.'
    if last in ("icon", "background", "fallback"):
        return f'use a non-empty relative image path inside the mod folder (1..260 characters) for {field_path}.'
    if last in ("icons", "art"):
        return f'use a non-empty relative image path (or list of paths / art object) for {field_path}.'
    if last in ("ranks", "params", "rankParams"):
        return f'fix {field_path} to match api/{file.replace(".json", "")}.schema.json: {problem.message}.'
    if problem.keyword == "required":
        return f'add the required field "{last}" to this object (see api/{file.replace(".json", "")}.schema.json).'
    return f'fix {field_path or "this entry"} to match api/{file.replace(".json", "")}.schema.json ({problem.message}).'


def _content_items(data: Any, key: str) -> list[Any] | None:
    if isinstance(data, list):
        return data
    if isinstance(data, dict) and isinstance(data.get(key), list):
        return data[key]
    return None


def _iter_art_paths(entry: dict, prefix: str) -> Iterable[tuple[str, Any]]:
    for simple in ("icon", "background", "fallback"):
        if simple in entry and isinstance(entry[simple], str):
            yield f"{prefix}.{simple}", entry[simple]
    if "icons" in entry and isinstance(entry["icons"], list):
        for index, value in enumerate(entry["icons"]):
            if isinstance(value, str):
                yield f"{prefix}.icons[{index}]", value
    art = entry.get("art")
    if isinstance(art, str):
        yield f"{prefix}.art", art
    elif isinstance(art, list):
        for index, value in enumerate(art):
            if isinstance(value, str):
                yield f"{prefix}.art[{index}]", value
    elif isinstance(art, dict):
        for key in ("background", "fallback"):
            if isinstance(art.get(key), str):
                yield f"{prefix}.art.{key}", art[key]
        if isinstance(art.get("ranks"), list):
            for index, value in enumerate(art["ranks"]):
                if isinstance(value, str):
                    yield f"{prefix}.art.ranks[{index}]", value
    ranks = entry.get("ranks")
    if isinstance(ranks, dict):
        for rank in sorted(ranks, key=str):
            value = ranks[rank]
            if not isinstance(value, dict):
                continue
            for key in ("icon", "art"):
                if isinstance(value.get(key), str):
                    yield f"{prefix}.ranks.{rank}.{key}", value[key]


@dataclass
class CheckResult:
    mod_id: str
    mod_dir: Path
    issues: list[Issue] = field(default_factory=list)
    manifest: dict | None = None
    included: list[str] = field(default_factory=list)
    excluded: list[tuple[str, str]] = field(default_factory=list)
    installer: dict = field(default_factory=dict)
    schemas: Path | None = None

    @property
    def errors(self) -> list[Issue]:
        return [issue for issue in self.issues if issue.severity == ERROR]

    @property
    def warnings(self) -> list[Issue]:
        return [issue for issue in self.issues if issue.severity == WARNING]

    @property
    def optional(self) -> list[Issue]:
        return [issue for issue in self.issues if issue.severity == OPTIONAL]

    @property
    def ok(self) -> bool:
        return not self.errors

    def release_description(self) -> dict:
        manifest = self.manifest if isinstance(self.manifest, dict) else {}
        authors = manifest.get("authors")
        author = manifest.get("author")
        if isinstance(authors, list) and authors:
            credits = ", ".join(str(item) for item in authors)
            if isinstance(author, str) and author and author not in authors:
                credits = f"{author}; {credits}"
        elif isinstance(author, str) and author:
            credits = author
        else:
            credits = ""
        license_name = manifest.get("license") if isinstance(manifest.get("license"), str) else ""
        dependencies = manifest.get("dependencies") if isinstance(manifest.get("dependencies"), list) else []
        return {
            "id": self.mod_id,
            "name": manifest.get("name", "") if isinstance(manifest.get("name"), str) else "",
            "version": manifest.get("version", "") if isinstance(manifest.get("version"), str) else "",
            "description": manifest.get("description", "") if isinstance(manifest.get("description"), str) else "",
            "credits": credits,
            "license": license_name,
            "dependencies": [str(item) for item in dependencies],
            "tested_game_versions": manifest.get("game", "") if isinstance(manifest.get("game"), str) else "",
            "api": manifest.get("api", manifest.get("apiVersion", "")) if isinstance(manifest.get("api", manifest.get("apiVersion", "")), str) else "",
            "verified_in_game": False,
        }

    def to_dict(self) -> dict:
        return {
            "ok": self.ok,
            "mod": self.mod_id,
            "path": str(self.mod_dir),
            "errors": [issue.to_dict() for issue in self.errors],
            "warnings": [issue.to_dict() for issue in self.warnings],
            "optional": [issue.to_dict() for issue in self.optional],
            "installer": self.installer,
            "archive": {
                "root": f"{self.mod_id}/",
                "entries": [f"{self.mod_id}/{path}" for path in self.included],
                "included": [f"{self.mod_id}/{path}" for path in self.included],
                "excluded": [{"path": path, "reason": reason} for path, reason in self.excluded],
            },
            "release": self.release_description(),
        }


def _excluded_reason(relative: str, is_dir: bool) -> str | None:
    name = relative.rsplit("/", 1)[-1]
    if name in EXCLUDED_EXACT or name.lower() in {item.lower() for item in EXCLUDED_EXACT}:
        return "local state or workspace-private file"
    if is_dir and relative in EXCLUDED_TOP_NAMES:
        return EXCLUDED_TOP_NAMES[relative]
    if is_dir and name in EXCLUDED_TOP_NAMES:
        return EXCLUDED_TOP_NAMES[name]
    if not is_dir:
        if "/" not in relative and name in LOCAL_STATE_FILES:
            return "local state written by the loader/player (config.json/data.json)"
        for suffix in EXCLUDED_SUFFIXES:
            if name.lower().endswith(suffix):
                return f"local state file (*{suffix})"
        if name.lower().endswith(".code-workspace"):
            return "workspace reference file"
    return None


def _collect_archive(
    root: Path, issues: list[Issue], mod: str
) -> tuple[list[str], list[tuple[str, str]], dict[str, Path]]:
    """Collect files to pack with the pndm pack rules plus local-state exclusions."""
    try:
        ignore = modpack.Ignore.load(root)
    except modpack.PackError as exc:
        issues.append(Issue(ERROR, mod, ".pndmignore", observed=str(exc), fix="fix .pndmignore or remove it"))
        ignore = modpack.Ignore()
    included: dict[str, Path] = {}
    excluded: list[tuple[str, str]] = []
    resolved_root = root.resolve()

    def walk(directory: Path) -> None:
        try:
            entries = sorted(directory.iterdir(), key=lambda item: item.name)
        except OSError as exc:
            issues.append(
                Issue(ERROR, mod, directory.relative_to(root).as_posix() or ".", observed=str(exc), fix="make the folder readable")
            )
            return
        for path in entries:
            name = path.name
            try:
                relative = path.relative_to(root).as_posix()
            except ValueError:
                issues.append(
                    Issue(ERROR, mod, str(path), observed="outside the mod folder", fix="keep all packed files inside the mod folder")
                )
                continue
            if name.startswith("."):
                excluded.append((relative, "dotfile or dot-directory (local state/editor/workspace metadata)"))
                continue
            if modpack._is_pack_output(name):
                excluded.append((relative, "existing pack output (*.zip or SHA256SUMS)"))
                continue
            try:
                is_symlink = path.is_symlink()
                is_dir = path.is_dir()
                is_file = path.is_file()
            except OSError as exc:
                issues.append(Issue(ERROR, mod, relative, observed=str(exc), fix="make the file readable or remove it"))
                continue
            reason = _excluded_reason(relative, is_dir)
            if reason is not None:
                excluded.append((relative, reason))
                continue
            if is_symlink:
                try:
                    target = path.resolve(strict=True)
                except OSError as exc:
                    issues.append(Issue(ERROR, mod, relative, observed=str(exc), fix="fix or remove the broken link"))
                    continue
                if not _inside(target, resolved_root):
                    excluded.append((relative, "linked file points outside the mod folder"))
                    continue
                if target.is_dir():
                    excluded.append((relative, "symlinked folder (not supported by pndm pack)"))
                    continue
                if ignore.matches(relative, False):
                    excluded.append((relative, "ignored by .pndmignore"))
                    continue
            elif is_dir:
                if ignore.matches(relative, True):
                    excluded.append((relative, "ignored by .pndmignore"))
                    continue
                walk(path)
                continue
            elif not is_file:
                excluded.append((relative, "not a regular file"))
                continue
            if ignore.matches(relative, False):
                excluded.append((relative, "ignored by .pndmignore"))
                continue
            portable_problem = _portable_archive_problem(relative)
            if portable_problem is not None:
                issues.append(
                    Issue(
                        ERROR,
                        mod,
                        relative,
                        observed=_observed_text(relative),
                        fix=(
                            f"{relative} {portable_problem}. Rename it to a portable relative entry "
                            f"(UTF-8, forward slashes, no backslash/colon/control/<>|\"?*, reserved Windows "
                            f"device names or trailing space/dot, at most {ARCHIVE_MAX_ENTRY_BYTES} bytes)."
                        ),
                    )
                )
                excluded.append((relative, f"unsafe/nonportable archive entry path ({portable_problem})"))
                continue
            try:
                canonical = path.resolve(strict=True)
            except OSError as exc:
                issues.append(Issue(ERROR, mod, relative, observed=str(exc), fix="fix or remove the broken link"))
                continue
            if not _inside(canonical, resolved_root):
                excluded.append((relative, "linked file points outside the mod folder"))
                continue
            included[relative] = path

    walk(root)
    _validate_archive_limits(included, issues, mod)
    _validate_rooted_entries(sorted(included), mod, issues)
    return sorted(included), sorted(excluded), included


PAK_EXTS = ("pak", "utoc", "ucas")


def _scan_pak_groups(root: Path, issues: list[Issue], mod: str) -> tuple[dict[str, dict[str, Path]], list[tuple[str, str]]]:
    """Group paks/ files by base name; reject non-regular members and incomplete sets."""
    paks_dir = root / "paks"
    groups: dict[str, dict[str, Path]] = {}
    incomplete: list[tuple[str, str]] = []
    if not paks_dir.exists() and not paks_dir.is_symlink():
        return groups, incomplete
    if paks_dir.is_symlink() or not paks_dir.is_dir():
        issues.append(
            Issue(
                ERROR,
                mod,
                "paks",
                observed="symlink or not a folder",
                fix="replace paks/ with a real folder inside the mod folder containing matching <Name>.pak, <Name>.utoc and <Name>.ucas regular files.",
            )
        )
        return groups, incomplete
    try:
        entries = sorted(paks_dir.iterdir(), key=lambda item: item.name)
    except OSError as exc:
        issues.append(Issue(ERROR, mod, "paks", observed=str(exc), fix="make the paks/ folder readable"))
        return groups, incomplete
    for path in entries:
        name = path.name
        if name.startswith("."):
            continue
        upper = name.lower()
        if not any(upper.endswith("." + ext) for ext in PAK_EXTS):
            continue
        relative = path.relative_to(root).as_posix()
        if path.is_symlink() or not path.is_file():
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    relative,
                    observed="symlink or not a regular file",
                    fix=f"replace {relative} with a regular file inside the mod folder; pak staging copies real .pak/.utoc/.ucas files only.",
                )
            )
            continue
        base, dot, ext = name.rpartition(".")
        if not base or not dot or ext.lower() not in PAK_EXTS:
            continue
        groups.setdefault(base, {})[ext.lower()] = path
    for base, group in sorted(groups.items()):
        missing = [ext for ext in PAK_EXTS if ext not in group]
        if missing:
            present = sorted(group.values(), key=lambda item: item.name)[0]
            rel = present.relative_to(root).as_posix()
            missing_text = ", ".join("." + ext for ext in missing)
            incomplete.append((base, missing_text))
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    rel,
                    field="paks",
                    observed=f"set '{base}' is incomplete (missing {missing_text})",
                    fix=(
                        f"add the missing {missing_text} files for paks/{base}.pak/.utoc/.ucas "
                        f"(same base name, exact case) or remove the incomplete set; the loader skips "
                        "incomplete triples and only stages complete matching regular-file triples."
                    ),
                )
            )
    return groups, incomplete


def _complete_pak_files(root: Path) -> list[str]:
    groups: dict[str, dict[str, Path]] = {}
    paks_dir = root / "paks"
    if paks_dir.is_symlink() or not paks_dir.is_dir():
        return []
    try:
        entries = sorted(paks_dir.iterdir(), key=lambda item: item.name)
    except OSError:
        return []
    for path in entries:
        name = path.name
        if name.startswith(".") or path.is_symlink() or not path.is_file():
            continue
        base, dot, ext = name.rpartition(".")
        if not base or not dot or ext.lower() not in PAK_EXTS:
            continue
        groups.setdefault(base, {})[ext.lower()] = path
    files: list[str] = []
    for base, group in sorted(groups.items()):
        if all(ext in group for ext in PAK_EXTS):
            for ext in PAK_EXTS:
                files.append(group[ext].relative_to(root).as_posix())
    return sorted(files)


def _check_pak_triples(root: Path, manifest: dict, mod: str, issues: list[Issue]) -> list[str]:
    if manifest.get("paks") is False:
        return []
    groups, _ = _scan_pak_groups(root, issues, mod)
    complete: list[str] = []
    for base, group in sorted(groups.items()):
        if all(ext in group for ext in PAK_EXTS):
            for ext in PAK_EXTS:
                complete.append(group[ext].relative_to(root).as_posix())
    if manifest.get("paks") is True and not complete:
        issues.append(
            Issue(
                ERROR,
                mod,
                "mod.json",
                field="paks",
                observed='"paks": true but no complete pak triple was found',
                fix='add a complete paks/<Name>.pak, paks/<Name>.utoc and paks/<Name>.ucas triple, or remove "paks": true / set "paks": false if the mod has no paks.',
            )
        )
    return sorted(complete)


def _verify_archive_coverage(
    result: CheckResult, manifest: dict | None, referenced: list[tuple[str, Any]]
) -> None:
    """Every loader-consumed file and referenced asset must actually be in the ZIP."""
    root = result.mod_dir
    mod = result.mod_id
    included = set(result.included)
    excluded = dict(result.excluded)
    required: list[tuple[str, str]] = [("mod.json", "mod.json")]
    if isinstance(manifest, dict):
        lua_value = manifest.get("lua")
        if isinstance(lua_value, str):
            required.append((lua_value, "mod.json field lua"))
        elif (root / "main.lua").is_file() or (root / "main.lua").is_symlink():
            required.append(("main.lua", "default entry script main.lua"))
        icon_value = manifest.get("icon")
        if isinstance(icon_value, str):
            required.append((icon_value, "mod.json field icon"))
    for rel in ("drinks.json", "cards.json"):
        if (root / rel).is_file() or (root / rel).is_symlink():
            required.append((rel, rel))
    if isinstance(manifest, dict) and manifest.get("paks") is not False:
        for rel in _complete_pak_files(root):
            required.append((rel, "pak triple member"))
    lang_dir = root / "lang"
    if lang_dir.is_dir():
        for path in sorted(lang_dir.glob("*.json")):
            if path.is_file() or path.is_symlink():
                required.append((path.relative_to(root).as_posix(), "Mod.lang language file"))
    for source, value in referenced:
        if isinstance(value, str) and _path_is_relative_file(value):
            required.append((value, source))

    seen: set[str] = set()
    for raw, source in required:
        key = raw.replace("\\", "/")
        while key.startswith("./"):
            key = key[2:]
        if not key or key in seen or key in included:
            continue
        seen.add(key)
        reason = excluded.get(key)
        prefix = None
        if reason is None:
            for candidate, why in excluded.items():
                if key.startswith(candidate.rstrip("/") + "/"):
                    prefix, reason = candidate, why
                    break
        if reason is None:
            # Missing or unsafe files already have specific path issues.
            continue
        result.issues.append(
            Issue(
                ERROR,
                mod,
                key,
                field=source,
                observed=f"excluded from the ZIP ({reason})",
                fix=(
                    f"{source} needs {key} inside the ZIP, but it would be excluded because {reason}. "
                    f"Remove that exclusion (or copy the real file inside the mod folder and point {source} at it)."
                ),
            )
        )


def _check_manifest(
    root: Path,
    folder: str,
    mod: str,
    issues: list[Issue],
    schema: dict | None,
) -> dict | None:
    manifest_path = root / "mod.json"
    if not manifest_path.is_file():
        if manifest_path.is_symlink():
            issues.append(
                Issue(ERROR, mod, "mod.json", observed="symlink", fix="replace mod.json with a real file inside the mod folder")
            )
        else:
            nested = root / folder / "mod.json"
            if nested.is_file():
                issues.append(
                    Issue(
                        ERROR,
                        mod,
                        "mod.json",
                        observed=f"missing; found {folder}/mod.json",
                        fix=f"move {folder}/mod.json up one level so {folder}/mod.json (the mod root) contains mod.json directly, not {folder}/{folder}/mod.json.",
                    )
                )
            else:
                issues.append(
                    Issue(
                        ERROR,
                        mod,
                        "mod.json",
                        observed="file missing",
                        fix=f"add {folder}/mod.json (the manifest) to this mod folder, or run the command on the folder that directly contains mod.json.",
                    )
                )
        return None
    data, ok = _read_json(manifest_path, mod, "mod.json", issues)
    if not ok:
        return None
    if not isinstance(data, dict):
        issues.append(
            Issue(
                ERROR,
                mod,
                "mod.json",
                observed=_observed_text(data),
                fix="make mod.json contain one JSON object (it starts with { and ends with }).",
            )
        )
        return None

    manifest = data
    mod_id = manifest.get("id") if isinstance(manifest.get("id"), str) else folder
    if isinstance(manifest.get("id"), str) and manifest["id"] != folder:
        issues.append(
            Issue(
                ERROR,
                mod,
                "mod.json",
                field="id",
                observed=_observed_text(manifest["id"]),
                fix=f'id must equal the folder name "{folder}" (case-sensitive). Rename the folder to "{manifest["id"]}" if that is the intended ModId, or change id to "{folder}".',
            )
        )
    covered_fields: set[str] = set()
    version_value = manifest.get("version")
    if isinstance(version_value, str):
        output_name = f"{folder}-{version_value}.zip"
        output_problem = modpack.portable_file_name_problem(output_name)
        if version_value in (".", "..") or output_problem is not None:
            detail = f" ({output_problem})" if output_problem else ""
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    "mod.json",
                    field="version",
                    observed=_observed_text(version_value),
                    fix=(
                        'use version text safe in a ZIP file name such as "1.0.0" (no / \\ : * ? " < > | or '
                        'control characters, not "." or "..", and the output <id>-<version>.zip must be a portable '
                        f"file name{detail})."
                    ),
                )
            )
            covered_fields.add("version")
    if not MOD_ID_RE.fullmatch(folder) or folder.startswith(("_", ".")):
        issues.append(
            Issue(
                ERROR,
                mod,
                "mod.json",
                field="id",
                observed=_observed_text(folder),
                fix=f'rename the folder to use only letters, digits and underscores and do not start with "_", "." or a digit-only special name; for example "My_Mod". The loader ignores folders starting with "_" or ".".',
            )
        )

    game_value = manifest.get("game")
    if isinstance(game_value, str) and _parse_version(game_value) is None:
        issues.append(
            Issue(
                ERROR,
                mod,
                "mod.json",
                field="game",
                observed=_observed_text(game_value),
                fix=(
                    'use a game version such as "1.0.0" (1 to 3 numeric parts; the loader also accepts a leading '
                    '"v", surrounding whitespace and -prerelease/+build suffixes, but not letters in the numeric core).'
                ),
            )
        )
        covered_fields.add("game")

    for key in ("homepage", "issues"):
        url_value = manifest.get(key)
        if isinstance(url_value, str):
            url_problem = _https_url_problem(url_value)
            if url_problem is not None:
                issues.append(
                    Issue(
                        ERROR,
                        mod,
                        "mod.json",
                        field=key,
                        observed=_observed_text(url_value),
                        fix=(
                            'use an https:// URL with a host before /, ? or #, no whitespace and no user info '
                            f'(name@host), for example "https://example.com/mod" ({url_problem}; the loader rejects it).'
                        ),
                    )
                )
                covered_fields.add(key)

    update_value = manifest.get("update")
    if isinstance(update_value, dict):
        has_github = update_value.get("github") is not None
        has_update_url = update_value.get("url") is not None
        if has_github and not has_update_url:
            asset_value = update_value.get("asset")
            if isinstance(asset_value, str):
                asset_problem = _update_asset_problem(asset_value)
                if asset_problem is not None:
                    issues.append(
                        Issue(
                            ERROR,
                            mod,
                            "mod.json",
                            field="update.asset",
                            observed=_observed_text(asset_value),
                            fix=(
                                f'set "update.asset" to a file-name glob such as "{mod_id}-*.zip" with no /, \\ '
                                f"or .. ({asset_problem}; the loader rejects folder paths and parent references)."
                            ),
                        )
                    )
                    covered_fields.add("update.asset")
        elif has_update_url and not has_github:
            url_value = update_value.get("url")
            if isinstance(url_value, str):
                url_problem = _https_url_problem(url_value)
                if url_problem is not None:
                    issues.append(
                        Issue(
                            ERROR,
                            mod,
                            "mod.json",
                            field="update.url",
                            observed=_observed_text(url_value),
                            fix=(
                                'set "update.url" to an https:// URL with a host before /, ? or #, no whitespace and '
                                f'no user info (name@host), for example "https://example.com/update.json" '
                                f"({url_problem}; the loader rejects it)."
                            ),
                        )
                    )
                    covered_fields.add("update.url")

    if isinstance(manifest.get("settings"), list):
        for index, setting in enumerate(manifest["settings"]):
            if not isinstance(setting, dict):
                continue
            if (
                setting.get("type") == "choice"
                and isinstance(setting.get("choices"), list)
                and not setting["choices"]
            ):
                issues.append(
                    Issue(
                        ERROR,
                        mod,
                        "mod.json",
                        field=f"settings[{index}].choices",
                        observed="[]",
                        fix=(
                            f"add at least one choice string to settings[{index}].choices; the loader rejects a "
                            'choice setting with an empty choices list (for example "choices": ["a", "b"]).'
                        ),
                    )
                )
                covered_fields.add(f"settings[{index}].choices")

    schema_problems = _schema_errors(manifest, schema) if schema is not None else []
    for problem in schema_problems:
        field_path = _format_path(problem.path)
        if field_path in covered_fields:
            continue
        observed_value, present = _walk(manifest, problem.path)
        if problem.keyword == "required" or not present:
            observed = "missing"
        else:
            observed = _observed_text(observed_value)
        issues.append(
            Issue(
                ERROR,
                mod,
                "mod.json",
                field=field_path,
                observed=observed,
                fix=_manifest_fix(problem.path, problem, folder, mod_id),
            )
        )

    # Loader-only manifest rules beyond the JSON schema.
    for key, fix in (
        ("name", 'set "name" to non-empty display text, for example the ModId.'),
        ("version", 'set "version" to non-empty text such as "1.0.0".'),
        ("license", 'set "license" to a short non-empty license name or SPDX id (for example "MIT"), or remove it.'),
    ):
        value = manifest.get(key)
        if key in manifest and isinstance(value, str) and value == "":
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    "mod.json",
                    field=key,
                    observed='""',
                    fix=fix,
                )
            )
    id_value = manifest.get("id")
    for key in ("dependencies", "loadAfter"):
        values = manifest.get(key)
        if isinstance(values, list):
            seen: set[str] = set()
            for index, value in enumerate(values):
                if not isinstance(value, str):
                    continue
                if value == id_value:
                    issues.append(
                        Issue(
                            ERROR,
                            mod,
                            "mod.json",
                            field=f"{key}[{index}]",
                            observed=_observed_text(value),
                            fix=f'a mod cannot {("depend on" if key == "dependencies" else "loadAfter")} itself; remove "{value}" from {key}.',
                        )
                    )
                if value in seen and not any(
                    issue.field == f"{key}[{index}]" for issue in issues
                ):
                    issues.append(
                        Issue(
                            ERROR,
                            mod,
                            "mod.json",
                            field=f"{key}[{index}]",
                            observed=_observed_text(value),
                            fix=f'remove the duplicate "{value}" from {key}; each mod id may appear only once.',
                        )
                    )
                seen.add(value)

    if isinstance(manifest.get("settings"), list):
        seen_keys: dict[str, int] = {}
        for index, setting in enumerate(manifest["settings"]):
            if not isinstance(setting, dict):
                continue
            key = setting.get("key")
            if isinstance(key, str):
                if key in seen_keys:
                    issues.append(
                        Issue(
                            ERROR,
                            mod,
                            "mod.json",
                            field=f"settings[{index}].key",
                            observed=_observed_text(key),
                            fix=f'settings[{index}].key duplicates settings[{seen_keys[key]}].key "{key}". Give each setting a unique key.',
                        )
                    )
                else:
                    seen_keys[key] = index
            if setting.get("type") == "choice" and isinstance(setting.get("choices"), list):
                seen_choices: set[str] = set()
                for choice_index, choice in enumerate(setting["choices"]):
                    if isinstance(choice, str):
                        if choice in seen_choices:
                            issues.append(
                                Issue(
                                    ERROR,
                                    mod,
                                    "mod.json",
                                    field=f"settings[{index}].choices[{choice_index}]",
                                    observed=_observed_text(choice),
                                    fix=f'remove the duplicate choice "{choice}" from settings[{index}].choices; every choice must be unique.',
                                )
                            )
                        seen_choices.add(choice)
                default_value = setting.get("default")
                valid_choices = [choice for choice in setting["choices"] if isinstance(choice, str)]
                if (
                    valid_choices
                    and isinstance(default_value, str)
                    and default_value not in valid_choices
                ):
                    issues.append(
                        Issue(
                            ERROR,
                            mod,
                            "mod.json",
                            field=f"settings[{index}].default",
                            observed=_observed_text(default_value),
                            fix=f'set settings[{index}].default to one of: {", ".join(valid_choices)} (the loader rejects a default outside choices).',
                        )
                    )
            if setting.get("type") == "key":
                default_value = setting.get("default")
                if isinstance(default_value, str) and not MOD_ID_RE.fullmatch(default_value):
                    issues.append(
                        Issue(
                            ERROR,
                            mod,
                            "mod.json",
                            field=f"settings[{index}].default",
                            observed=_observed_text(default_value),
                            fix=f'set settings[{index}].default to a key name made of letters, digits and underscores, for example "F6".',
                        )
                    )
            if setting.get("type") == "string":
                raw_max = setting.get("maxLength")
                if _is_number(raw_max) and raw_max >= 1:
                    max_length = math.floor(raw_max)
                    implied = False
                else:
                    max_length = 256
                    implied = True
                default_value = setting.get("default", "")
                if isinstance(default_value, str):
                    byte_length = len(default_value.encode("utf-8"))
                    if byte_length > max_length:
                        limit_text = (
                            "256 (the loader default max when maxLength is omitted)"
                            if implied
                            else str(max_length)
                        )
                        issues.append(
                            Issue(
                                ERROR,
                                mod,
                                "mod.json",
                                field=f"settings[{index}].default",
                                observed=f"{byte_length} UTF-8 bytes (max {limit_text})",
                                fix=(
                                    f"shorten settings[{index}].default to {max_length} UTF-8 bytes or fewer "
                                    f"(real loader limit: {limit_text}) or raise settings[{index}].maxLength "
                                    f"to at least {byte_length}."
                                ),
                            )
                        )
            if setting.get("type") == "number":
                for field in ("min", "max", "step", "default"):
                    if field in setting and not _is_number(setting[field]):
                        issues.append(
                            Issue(
                                ERROR,
                                mod,
                                "mod.json",
                                field=f"settings[{index}].{field}",
                                observed=_observed_text(setting[field]),
                                fix=(
                                    f'set settings[{index}].{field} to a finite JSON number; the loader rejects '
                                    "nonfinite numbers, booleans and text for number settings."
                                ),
                            )
                        )
                low = setting.get("min")
                high = setting.get("max")
                if _is_number(low) and _is_number(high) and low > high:
                    issues.append(
                        Issue(
                            ERROR,
                            mod,
                            "mod.json",
                            field=f"settings[{index}].min",
                            observed=f"{low} > max {high}",
                            fix=f'set settings[{index}].min to a value <= max (or raise max); the loader rejects min greater than max.',
                        )
                    )
                step = setting.get("step")
                if _is_number(step) and step <= 0:
                    issues.append(
                        Issue(
                            ERROR,
                            mod,
                            "mod.json",
                            field=f"settings[{index}].step",
                            observed=_observed_text(step),
                            fix=f'set settings[{index}].step to a number greater than 0, for example 1.',
                        )
                    )

    api_text = manifest.get("api")
    api_version_text = manifest.get("apiVersion")
    if isinstance(api_text, str) and isinstance(api_version_text, str) and api_text != api_version_text:
        issues.append(
            Issue(
                ERROR,
                mod,
                "mod.json",
                field="apiVersion",
                observed=_observed_text(api_version_text),
                fix=f'api is {_observed_text(api_text)} but apiVersion is {_observed_text(api_version_text)}; the loader rejects disagreeing values. Remove apiVersion or make both values identical.',
            )
        )
    for key in ("api", "apiVersion"):
        value = manifest.get(key)
        if value is None:
            continue
        if not isinstance(value, str):
            continue
        range_text = value
        if key == "apiVersion" and isinstance(api_text, str):
            continue
        comparators, error = _parse_range(range_text)
        if error is not None:
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    "mod.json",
                    field=key,
                    observed=_observed_text(value),
                    fix=f"use a semver range such as \"^1.4\", \"~1.4\", \">=1.4 <2\" or \"1.4.x\" ({error}; {range_text!r} is not valid).",
                )
            )
        elif not _satisfies(KNOWN_API_VERSION, range_text):
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    "mod.json",
                    field=key,
                    observed=_observed_text(value),
                    fix=f'mod API {range_text} is not compatible with the known mod API {KNOWN_API_VERSION} (the loader refuses to load it: "needs mod API {range_text}, loader has {KNOWN_API_VERSION}"). Change {key} to a range that includes {KNOWN_API_VERSION}, for example "^1.4".',
                )
            )
    if manifest.get("api") is None and manifest.get("apiVersion") is None:
        issues.append(
            Issue(
                WARNING,
                mod,
                "mod.json",
                field="api",
                observed="missing",
                fix=f'add "api": "^1.4" (or the API range the mod needs). The loader warns "no api declared" and assumes ^1.0.',
            )
        )

    # Required files and referenced paths.
    complete_paks = _check_pak_triples(root, manifest, mod, issues)
    lua_value = manifest.get("lua")
    if isinstance(lua_value, str):
        _check_asset_path(root, issues, mod=mod, file="mod.json", field="lua", value=lua_value)
    else:
        main_lua = root / "main.lua"
        if not main_lua.is_file() and not complete_paks:
            candidate = _case_candidate(root, "main.lua")
            if candidate is not None:
                fix = f'found {candidate}; rename it to main.lua or set "lua": "{candidate}" in mod.json (match the filename exactly).'
            else:
                fix = 'add main.lua (the default entry script) or set "lua" to the entry script path; for a content-only mod add paks/ with complete matching X.pak/X.utoc/X.ucas triples.'
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    "mod.json",
                    field="lua",
                    observed="missing (no main.lua and no complete pak triple)",
                    fix=fix,
                )
            )
    if isinstance(manifest.get("icon"), str):
        before = len(issues)
        _check_asset_path(root, issues, mod=mod, file="mod.json", field="icon", value=manifest["icon"])
        if len(issues) == before and not manifest["icon"].lower().endswith(".png"):
            issues.append(
                Issue(
                    WARNING,
                    mod,
                    "mod.json",
                    field="icon",
                    observed=_observed_text(manifest["icon"]),
                    fix="use a square PNG image (128x128 recommended) for the Mods menu icon; other formats may not import.",
                )
            )

    # Optional checks that need an installed game or enabled mods.
    dependencies = manifest.get("dependencies")
    if isinstance(dependencies, list):
        workspace_mods = root.parent if root.parent.name.casefold() == "mods" and root.parent.is_dir() else None
        for index, dependency in enumerate(dependencies):
            if not isinstance(dependency, str):
                continue
            found_local = (root.parent / dependency / "mod.json").is_file() if (root.parent / dependency).is_dir() else False
            if not found_local and workspace_mods is not None:
                found_local = (workspace_mods / dependency / "mod.json").is_file()
            if not found_local:
                issues.append(
                    Issue(
                        OPTIONAL,
                        mod,
                        "mod.json",
                        field=f"dependencies[{index}]",
                        observed=_observed_text(dependency),
                        fix=f'optional check needs an installed game: make sure "{dependency}" is installed and enabled in <game>/Mods/{dependency}/mod.json (or remove it from dependencies if it is not required).',
                        note="cannot verify installed/enabled mods without the game",
                    )
                )
    if isinstance(manifest.get("game"), str) and _parse_version(manifest["game"]) is not None:
        issues.append(
            Issue(
                OPTIONAL,
                mod,
                "mod.json",
                field="game",
                observed=_observed_text(manifest["game"]),
                note=f"optional check needs an installed game: static checks cannot compare the declared tested game version {manifest['game']} with the running game build; test in game.",
                fix=f"verify the mod with the running game and update \"game\" to the build you actually tested (currently {manifest['game']}).",
            )
        )
    return manifest


def _check_content_file(
    root: Path,
    mod: str,
    rel: str,
    key: str,
    schema: dict | None,
    issues: list[Issue],
) -> tuple[dict[int, list[int]], list[tuple[str, Any]]]:
    """Validate a drinks.json/cards.json file; return (id -> indexes, referenced paths)."""
    path = root / rel
    referenced: list[tuple[str, Any]] = []
    if path.is_symlink() or path.exists():
        if not path.is_file():
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    rel,
                    observed="not a regular file",
                    fix=f"replace {rel} with a regular JSON file inside the mod folder",
                )
            )
            return {}, referenced
    else:
        return {}, referenced
    data, ok = _read_json(path, mod, rel, issues)
    if not ok:
        return {}, referenced
    if schema is not None:
        for problem in _schema_errors(data, schema):
            field_path = _format_path(problem.path)
            value, present = _walk(data, problem.path)
            observed = "missing" if problem.keyword == "required" or not present else _observed_text(value)
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    rel,
                    field=field_path,
                    observed=observed,
                    fix=_content_fix(rel, problem.path, problem),
                )
            )
    items = _content_items(data, key)
    owners: dict[int, list[int]] = {}
    if items is None:
        return owners, referenced
    for index, item in enumerate(items):
        if not isinstance(item, dict):
            continue
        if rel == "drinks.json":
            if "unlockedBySoul" in item and item.get("unlock") not in (None, False):
                issues.append(
                    Issue(
                        ERROR,
                        mod,
                        rel,
                        field=f"drinks[{index}].unlock",
                        observed=_observed_text(item.get("unlock")),
                        fix=f'drinks[{index}].unlockedBySoul requires "unlock" to be omitted or false; remove "unlock": true from this drink.',
                    )
                )
        ident = _integral_id(item.get("id"))
        if ident is not None:
            owners.setdefault(ident, []).append(index)
        for field_name, value in _iter_art_paths(item, f"{key}[{index}]"):
            referenced.append((f"{rel} field {field_name}", value))
            _check_asset_path(root, issues, mod=mod, file=rel, field=field_name, value=value)
    for ident, indexes in sorted(owners.items()):
        if len(indexes) < 2:
            continue
        first = indexes[0]
        for duplicate in indexes[1:]:
            suggestion = ident + 1
            while suggestion in owners:
                suggestion += 1
            if suggestion > 99999:
                suggestion = 2001
                while suggestion in owners and suggestion <= 99999:
                    suggestion += 1
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    rel,
                    field=f"{key}[{duplicate}].id",
                    observed=f"{ident} (also {key}[{first}].id)",
                    fix=f'give every entry a unique id 1000..99999: change {key}[{duplicate}].id from {ident} to an unused id such as {suggestion}.',
                )
            )
    return owners, referenced


def _check_lang_files(root: Path, mod: str, issues: list[Issue]) -> None:
    lang_dir = root / "lang"
    if not lang_dir.is_dir():
        return
    for path in sorted(lang_dir.glob("*.json")):
        rel = path.relative_to(root).as_posix()
        data, ok = _read_json(path, mod, rel, issues)
        if not ok:
            continue
        if not isinstance(data, dict):
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    rel,
                    observed=_observed_text(data),
                    fix=f'make {rel} contain a JSON object of "key": "text" pairs (Mod.lang ignores non-objects).',
                )
            )
            continue
        for key, value in data.items():
            if not isinstance(value, str):
                issues.append(
                    Issue(
                        WARNING,
                        mod,
                        rel,
                        field=key,
                        observed=_observed_text(value),
                        fix=f'use a string for "{key}"; non-string translations are ignored by Mod.lang (they fall back to the key).',
                    )
                )


def _sibling_conflicts(
    root: Path, mod: str, mod_id: str, owners: dict[str, dict[int, list[int]]], issues: list[Issue]
) -> None:
    if root.parent.name.casefold() != "mods" or not root.parent.is_dir():
        return
    for kind, key, rel in (("drink", "drinks", "drinks.json"), ("card", "cards", "cards.json")):
        mine = owners.get(rel, {})
        if not mine:
            continue
        current = root.resolve()
        for sibling in sorted(root.parent.iterdir(), key=lambda item: item.name):
            if not sibling.is_dir():
                continue
            try:
                if sibling.resolve() == current:
                    continue
            except OSError:
                continue
            other = sibling / rel
            if not other.is_file():
                continue
            try:
                data, strict_error = _strict_json_loads(other.read_text(encoding="utf-8"))
            except (OSError, UnicodeError, ValueError, json.JSONDecodeError):
                continue
            if strict_error is not None:
                continue
            items = _content_items(data, key)
            if items is None:
                continue
            for index, item in enumerate(items):
                if not isinstance(item, dict):
                    continue
                ident = _integral_id(item.get("id"))
                if ident is not None and ident in mine:
                    sibling_rel = other.relative_to(root.parent).as_posix()
                    issues.append(
                        Issue(
                            WARNING,
                            mod,
                            rel,
                            field=f"{key}[{mine[ident][0]}].id",
                            observed=f"{ident} (also {sibling_rel} {key}[{index}].id)",
                            fix=f'{kind} id {ident} is also registered by {sibling_rel}. The loader warns "data conflict: {kind} \'{ident}\' is also used by {sibling.name}" and the first loaded mod wins; change one id (1000..99999) if both mods should be enabled together.',
                        )
                    )


def _installer_command(installer: Path, *args: str) -> list[str]:
    stem = installer.stem.lower()
    if stem == "pndm":
        return [str(installer), *args]
    return [str(installer), "pndm", *args]


def _installer_in_dir(path: Path) -> tuple[Path | None, str | None]:
    for name in INSTALLER_NAMES:
        candidate = path / name
        try:
            if candidate.is_file():
                return candidate, None
        except OSError:
            continue
    return None, f"no pndm/PandemoniumInstaller executable in {path}"


def _excluded_installer_roots(
    workspace: Path | None, mod_dir: Path | None
) -> list[Path]:
    """Directories whose binaries are never run through automatic PATH discovery."""
    candidates: list[Path] = [Path.cwd()]
    if workspace is not None:
        candidates.append(Path(workspace).expanduser())
        try:
            ws = Path(workspace).expanduser()
            data = json.loads((ws / ".pandemonium-workspace.json").read_text(encoding="utf-8"))
            if isinstance(data, dict):
                for key in ("moddersTools", "repository"):
                    value = data.get(key)
                    if isinstance(value, str) and value:
                        item = Path(value).expanduser()
                        candidates.append(item if item.is_absolute() else ws / item)
        except (OSError, UnicodeError, ValueError, json.JSONDecodeError):
            pass
    if mod_dir is not None:
        mod_path = Path(mod_dir).expanduser()
        candidates.append(mod_path)
        if mod_path.parent.name.casefold() == "mods":
            candidates.append(mod_path.parent)
            candidates.append(mod_path.parent.parent)
    roots: list[Path] = []
    seen: set[Path] = set()
    for candidate in candidates:
        try:
            resolved = candidate.resolve()
        except OSError:
            resolved = candidate.absolute()
        if resolved == Path(resolved.anchor):
            continue
        if resolved not in seen:
            seen.add(resolved)
            roots.append(resolved)
    return roots


def _is_within_root(path: Path, root: Path) -> bool:
    try:
        candidate = path.resolve()
    except OSError:
        candidate = path.absolute()
    return candidate == root or _inside(candidate, root)


def _trusted_path_installers(
    workspace: Path | None = None, mod_dir: Path | None = None
) -> Path | None:
    """Find an installer only in absolute PATH entries outside cwd/workspace/project roots.

    Empty or relative PATH entries, the implicit Windows current directory and aliases
    (symlinks) that resolve into cwd/workspace/project folders are not trusted for
    automatic discovery. Explicit --pndm or trusted environment opt-ins bypass this.
    """
    roots = _excluded_installer_roots(workspace, mod_dir)
    path_value = os.environ.get("PATH", "")
    for entry in path_value.split(os.pathsep):
        if not entry:
            continue
        directory = Path(entry).expanduser()
        if not directory.is_absolute():
            continue
        if any(_is_within_root(directory, root) for root in roots):
            continue
        try:
            resolved_directory = directory.resolve()
        except OSError:
            resolved_directory = directory.absolute()
        if any(_is_within_root(resolved_directory, root) for root in roots):
            continue
        for name in INSTALLER_NAMES:
            candidate = resolved_directory / name
            try:
                if not candidate.is_file():
                    continue
                if os.name != "nt" and not os.access(candidate, os.X_OK):
                    continue
            except OSError:
                continue
            if any(_is_within_root(candidate, root) for root in roots):
                continue
            return candidate
    return None


def find_installer(
    explicit: Path | None = None,
    *,
    workspace: Path | None = None,
    mod_dir: Path | None = None,
) -> tuple[Path | None, str | None]:
    """Return (path, error) for the installer CLI from a trusted opt-in only.

    Sources are: an explicit ``--pndm PATH`` (file or directory), an explicit
    PANDEMONIUM_PNDM/PNDM_BIN/PANDEMONIUM_INSTALLER environment variable, or an
    executable named pndm/PandemoniumInstaller in an absolute trusted PATH entry
    outside cwd, workspace and project binaries. Relative/empty PATH entries, the
    implicit Windows current directory and aliases (symlinks) into cwd/workspace/
    project folders are ignored. Project, workspace and current-folder binaries are
    never searched or executed automatically.
    """
    if explicit is not None:
        path = Path(explicit).expanduser()
        if path.is_dir():
            found, error = _installer_in_dir(path)
            if found is None:
                return None, error or f"no pndm/PandemoniumInstaller executable in {path}"
            return found, None
        if path.is_file():
            return path, None
        return None, f"installer CLI not found at {path}"
    for variable in ("PANDEMONIUM_PNDM", "PNDM_BIN", "PANDEMONIUM_INSTALLER"):
        value = os.environ.get(variable)
        if value:
            path = Path(value).expanduser()
            if path.is_dir():
                found, error = _installer_in_dir(path)
                if found is not None:
                    return found, None
                return None, f"{variable} points to {path}, but {error}"
            try:
                if path.is_file():
                    return path, None
            except OSError:
                pass
            return None, f"{variable} points to missing installer CLI {path}"
    found = _trusted_path_installers(workspace=workspace, mod_dir=mod_dir)
    if found is not None:
        return found, None
    return None, None


def _run_installer(installer: Path, *args: str, timeout: float = 60.0) -> tuple[int | None, str]:
    command = _installer_command(installer, *args)
    try:
        completed = subprocess.run(command, text=True, capture_output=True, timeout=timeout)
    except OSError as exc:
        return None, f"could not start {installer}: {exc}"
    except subprocess.TimeoutExpired:
        return None, f"installer timed out: {' '.join(command)}"
    output = "\n".join(part for part in (completed.stdout.strip(), completed.stderr.strip()) if part)
    return completed.returncode, output


def _first_line(text: str) -> str:
    for line in text.splitlines():
        if line.strip():
            return line.strip()
    return ""


def check_mod(
    mod_dir: Path,
    *,
    installer: Path | None = None,
    workspace: Path | None = None,
    schemas: Path | None = None,
    discover_installer: bool = True,
) -> CheckResult:
    mod_dir = Path(mod_dir).expanduser()
    try:
        mod_dir = mod_dir.resolve()
    except OSError:
        pass
    folder = mod_dir.name
    result = CheckResult(mod_id=folder, mod_dir=mod_dir)
    issues = result.issues
    if not mod_dir.exists() or not mod_dir.is_dir():
        issues.append(
            Issue(
                ERROR,
                folder,
                str(mod_dir),
                observed="not a folder",
                fix="pass the mod folder that directly contains mod.json (for example mods/MyMod).",
            )
        )
        return result

    schema_dir = _find_schemas(mod_dir, schemas)
    result.schemas = schema_dir
    if schema_dir is None:
        issues.append(
            Issue(
                ERROR,
                folder,
                "api",
                observed="shipped schemas not found (mod.schema.json, drinks.schema.json, cards.schema.json)",
                fix="keep the api/ folder with mod.schema.json, drinks.schema.json and cards.schema.json beside modders-tools or the workspace, or pass --schemas <api dir>; missing required schemas block check and pack.",
            )
        )
    schemas_loaded = _load_required_schemas(schema_dir, issues, folder)

    manifest = _check_manifest(mod_dir, folder, folder, issues, schemas_loaded.get("mod.schema.json"))
    result.manifest = manifest
    if isinstance(manifest, dict) and isinstance(manifest.get("id"), str) and MOD_ID_RE.fullmatch(manifest["id"]):
        result.mod_id = manifest["id"]
    mod = result.mod_id

    drink_schema = schemas_loaded.get("drinks.schema.json")
    card_schema = schemas_loaded.get("cards.schema.json")
    owners: dict[str, dict[int, list[int]]] = {}
    referenced: list[tuple[str, Any]] = []
    owners["drinks.json"], drink_refs = _check_content_file(
        mod_dir, mod, "drinks.json", "drinks", drink_schema, issues
    )
    owners["cards.json"], card_refs = _check_content_file(
        mod_dir, mod, "cards.json", "cards", card_schema, issues
    )
    referenced.extend(drink_refs)
    referenced.extend(card_refs)
    _check_lang_files(mod_dir, mod, issues)
    _sibling_conflicts(mod_dir, mod, result.mod_id, owners, issues)

    result.included, result.excluded, _ = _collect_archive(mod_dir, issues, mod)
    _verify_archive_coverage(result, manifest, referenced)

    # Reuse the installer's `pndm validate` when available.
    installer_info: dict[str, Any] = {
        "available": False,
        "path": None,
        "validate": "skipped (not found)",
        "setup": INSTALLER_SETUP,
    }
    found: Path | None = None
    find_error: str | None = None
    if installer is not None:
        found, find_error = find_installer(installer, workspace=workspace, mod_dir=mod_dir)
        if found is None:
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    "mod.json",
                    observed=find_error or f"installer CLI not found at {installer}",
                    fix="pass a valid PandemoniumInstaller/pndm executable path to --pndm, or remove --pndm to use the bundled checker.",
                )
            )
            installer_info["error"] = find_error or str(installer)
    elif discover_installer:
        found, find_error = find_installer(None, workspace=workspace, mod_dir=mod_dir)
        if found is None and find_error:
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    "mod.json",
                    observed=find_error,
                    fix="fix or unset PANDEMONIUM_PNDM/PNDM_BIN/PANDEMONIUM_INSTALLER, or pass --pndm <valid path>; pass --no-installer to use the bundled checker/packer.",
                )
            )
            installer_info["error"] = find_error

    if found is not None:
        installer_info.update({"available": True, "path": str(found)})
        code, output = _run_installer(found, "validate", str(mod_dir))
        if code is None:
            installer_info["validate"] = f"failed to run ({output})"
            issues.append(
                Issue(
                    ERROR,
                    mod,
                    "mod.json",
                    observed=output,
                    fix="run the installer CLI directly to see why it failed, or pass --no-installer to use the bundled checker; pndm validate was not completed.",
                )
            )
        elif code == 0:
            installer_info["validate"] = "OK"
        else:
            installer_info["validate"] = f"rejected (exit {code})"
            manifest_level_already = any(
                issue.severity == ERROR and issue.file == "mod.json" for issue in issues
            )
            if not manifest_level_already:
                observed = _first_line(output) or f"exit {code}"
                issues.append(
                    Issue(
                        ERROR,
                        mod,
                        "mod.json",
                        observed=observed,
                        note=f"installer pndm validate rejected {mod_dir} (exit {code})",
                        fix="fix mod.json to match the mod schema and loader rules (see api/mod.schema.json and docs/MODDING.md#modjson).",
                    )
                )
    elif not any(
        issue.severity == ERROR and issue.file == "mod.json" and "installer CLI not found" in (issue.observed + issue.fix)
        for issue in issues
    ):
        note = (
            "installer CLI not found; skipped pndm validate and used the bundled schema checker/packer with the same conventions. "
            f"Setup: {INSTALLER_SETUP}"
        )
        installer_info["note"] = note
    result.installer = installer_info
    return result


def _format_excluded(result: CheckResult, limit: int = 80) -> list[str]:
    lines: list[str] = []
    for path, reason in result.excluded[:limit]:
        lines.append(f"  excluded {path}: {reason}")
    if len(result.excluded) > limit:
        lines.append(f"  ... and {len(result.excluded) - limit} more excluded file(s)")
    return lines


def _release_lines(result: CheckResult) -> list[str]:
    release = result.release_description()
    dependencies = ", ".join(release["dependencies"]) if release["dependencies"] else "none"
    tested = release["tested_game_versions"] or "(none declared)"
    api = release["api"] or "(none declared)"
    license_name = release["license"] or "(none declared)"
    credits = release["credits"] or "(none declared)"
    description = release["description"] or "(none declared)"
    return [
        "Release description (static check only; in-game behaviour is unverified):",
        f"  {release['name'] or result.mod_id} {release['version']}".rstrip(),
        f"  {description}",
        f"  Credits: {credits}",
        f"  License: {license_name}",
        f"  Dependencies: {dependencies}",
        f"  Tested game versions: {tested}",
        f"  Mod API: {api}",
    ]


def _print_installer(result: CheckResult, *, stream=None) -> None:
    out = sys.stdout if stream is None else stream
    info = result.installer
    if info.get("available"):
        print(f"Installer CLI: {info.get('path')} (pndm validate: {info.get('validate')})", file=out)
    else:
        print("Installer CLI: not found (pndm validate/pack unavailable)", file=out)
        print(f"  Setup: {INSTALLER_SETUP}", file=out)
        print(
            "  Bundled checker/packer used instead; it follows the same manifest/content schemas "
            "and pndm pack ZIP/SHA256SUMS conventions.",
            file=out,
        )


def _print_preview(result: CheckResult, *, stream=None, zip_name: str | None = None) -> None:
    out = sys.stdout if stream is None else stream
    print("Archive preview:", file=out)
    print(
        f"  Root: {result.mod_id}/mod.json (the ZIP extracts directly into <game>/Mods/)",
        file=out,
    )
    print(f"  Output: {zip_name or '<id>-<version>.zip'} + SHA256SUMS", file=out)
    print(f"  Included ({len(result.included)}):", file=out)
    for path in result.included:
        print(f"    {result.mod_id}/{path}", file=out)
    print(f"  Excluded ({len(result.excluded)}):", file=out)
    for path, reason in result.excluded:
        print(f"    {path}: {reason}", file=out)


def _print_issues(result: CheckResult, *, stream=None) -> None:
    out = sys.stdout if stream is None else stream
    for issue in result.issues:
        print(issue.render(), file=out)


def _normalize_zip_name(result: CheckResult) -> str:
    manifest = result.manifest if isinstance(result.manifest, dict) else {}
    version = manifest.get("version") if isinstance(manifest.get("version"), str) and manifest.get("version") else "0.0.0"
    return f"{result.mod_id}-{version}.zip"


def _stage_files(root: Path, files: dict[str, Path], staging_root: Path) -> Path:
    target = staging_root / root.name
    target.mkdir(parents=True, exist_ok=False)
    for relative in sorted(files):
        destination = target / relative
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(files[relative], destination)
    return target


def _first_diff_offset(actual: bytes, expected: bytes) -> int | None:
    common = min(len(actual), len(expected))
    for index in range(common):
        if actual[index] != expected[index]:
            return index
    if len(actual) != len(expected):
        return common
    return None


def _verify_archive_zip(
    zip_path: Path, expected: dict[str, bytes], *, prefix: str = ""
) -> tuple[bool, str]:
    """Verify actual archive names and member bytes against the staged preview."""
    try:
        payload = zip_path.read_bytes()
    except OSError as exc:
        return False, f"could not read {zip_path}: {exc}"
    expected_names = sorted(prefix + relative for relative in expected)
    try:
        with zipfile.ZipFile(zip_path) as archive:
            names = archive.namelist()
            if len(names) != len(set(names)):
                return False, f"{zip_path.name} contains duplicate entry names"
            if names != expected_names:
                missing = sorted(set(expected_names) - set(names))
                extra = sorted(set(names) - set(expected_names))
                return False, (
                    f"{zip_path.name} entries differ from the staged preview; "
                    f"missing={missing}, extra={extra}, observed={names[:20]}"
                )
            if prefix:
                for name in names:
                    rooted_problem = modpack.portable_entry_problem(name)
                    if rooted_problem is not None:
                        return False, (
                            f"{zip_path.name} contains an unsafe/nonportable rooted entry {name!r}: {rooted_problem}"
                        )
            bad = archive.testzip()
            if bad is not None:
                return False, f"{zip_path.name} member {bad} failed CRC verification"
            for relative in sorted(expected):
                name = prefix + relative
                try:
                    actual = archive.read(name)
                except (OSError, RuntimeError, zipfile.BadZipFile) as exc:
                    return False, f"could not read member {name} from {zip_path.name}: {exc}"
                wanted = expected[relative]
                if actual != wanted:
                    offset = _first_diff_offset(actual, wanted)
                    return False, (
                        f"member {name} bytes differ from the staged preview at offset {offset} "
                        f"(observed {len(actual)} bytes, expected {len(wanted)} bytes)"
                    )
    except (OSError, zipfile.BadZipFile) as exc:
        return False, f"could not read ZIP {zip_path}: {exc}"
    return True, "OK"


def _publish_outputs(
    out: Path,
    staged: list[tuple[Path, Path]],
    staging_root: Path,
) -> tuple[bool, str]:
    """Atomically publish verified temporary files, restoring prior outputs on failure."""
    if out.is_symlink():
        return False, f"output path {out} is a symlink; choose a real output folder"
    if out.exists() and not out.is_dir():
        return False, f"output path {out} exists and is not a folder"
    backups: list[tuple[Path, Path | None]] = []
    backup_dir = staging_root / "previous-outputs"
    backup_dir.mkdir(parents=True, exist_ok=True)
    for target, _ in staged:
        backup: Path | None = None
        if target.is_file():
            backup = backup_dir / target.name
            try:
                shutil.copyfile(target, backup)
            except OSError as exc:
                return False, f"could not preserve existing output {target}: {exc}"
        backups.append((target, backup))
    try:
        out.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        return False, f"could not create output folder {out}: {exc}"
    replaced: list[Path] = []
    try:
        for target, source in staged:
            os.replace(source, target)
            replaced.append(target)
    except OSError as exc:
        rollback_errors: list[str] = []
        for target, backup in backups:
            try:
                if target in replaced:
                    if backup is not None:
                        os.replace(backup, target)
                    elif target.exists():
                        target.unlink()
            except OSError as rollback_exc:
                rollback_errors.append(f"{target}: {rollback_exc}")
        detail = f"; rollback problems: {', '.join(rollback_errors)}" if rollback_errors else ""
        return False, f"could not publish {out}: {exc}{detail}"
    return True, "OK"


def build_zip(
    result: CheckResult,
    *,
    out_dir: Path,
    installer: Path | None = None,
    workspace: Path | None = None,
    discover_installer: bool = True,
) -> tuple[bool, Path | None, Path | None, str]:
    """Preview and build the ZIP only when the static check has no errors.

    Returns (built, zip_path, sums_path, message).
    """
    if not result.ok:
        return False, None, None, "packaging blocked: fix the errors above and run Build ZIP again."
    return _build_zip_unchecked(
        result,
        out_dir=out_dir,
        installer=installer,
        workspace=workspace,
        discover_installer=discover_installer,
    )


def _build_zip_unchecked(
    result: CheckResult,
    *,
    out_dir: Path,
    installer: Path | None,
    workspace: Path | None,
    discover_installer: bool,
) -> tuple[bool, Path | None, Path | None, str]:
    root = result.mod_dir
    included, excluded, files = _collect_archive(root, result.issues, result.mod_id)
    result.included, result.excluded = included, excluded
    if not result.ok:
        return False, None, None, "packaging blocked: fix the errors above and run Build ZIP again."
    if not files:
        return False, None, None, "packaging blocked: the mod folder contains no files to pack."
    if "mod.json" not in files:
        return False, None, None, "packaging blocked: mod.json is missing from the mod folder root."

    out = Path(out_dir).expanduser()
    try:
        out = out.resolve()
    except OSError:
        out = out.absolute()
    if out.is_symlink():
        return False, None, None, f"packaging failed: output path {out} is a symlink; choose a real output folder"
    if out.exists() and not out.is_dir():
        return False, None, None, f"packaging failed: output path {out} exists and is not a folder"
    zip_name = _normalize_zip_name(result)

    found: Path | None = None
    if installer is not None:
        found, error = find_installer(installer, workspace=workspace, mod_dir=root)
        if found is None:
            return False, None, None, f"packaging failed: {error or 'installer CLI not found'}"
    elif discover_installer:
        found, env_error = find_installer(None, workspace=workspace, mod_dir=root)
        if found is None and env_error:
            return False, None, None, f"packaging failed: {env_error}"

    parent = out.parent
    try:
        parent.mkdir(parents=True, exist_ok=True)
        stage_root = Path(tempfile.mkdtemp(prefix=".pndm-pack-", dir=str(parent)))
    except OSError as exc:
        return False, None, None, f"packaging failed: could not create staging folder in {parent}: {exc}"

    try:
        stage = _stage_files(root, files, stage_root)
        expected_bytes: dict[str, bytes] = {}
        try:
            for relative in sorted(files):
                expected_bytes[relative] = (stage / relative).read_bytes()
        except OSError as exc:
            return False, None, None, f"packaging failed: could not read staged preview: {exc}"

        backend_out = stage_root / "backend-out"
        backend_out.mkdir()
        if found is not None:
            code, output = _run_installer(found, "pack", str(stage), "--out", str(backend_out))
            if code is None:
                return False, None, None, f"packaging failed: {output}"
            if code != 0:
                return False, None, None, f"packaging failed: pndm pack exited {code}: {_first_line(output) or output}"
        else:
            try:
                modpack.pack_mod(stage, backend_out)
            except modpack.PackError as exc:
                return False, None, None, f"packaging failed: {exc}"

        backend_zip = backend_out / zip_name
        if not backend_zip.is_file():
            return False, None, None, (
                f"packaging failed: backend exited 0 but did not create {backend_zip}; "
                "no output was published"
            )
        flat_ok, flat_problem = _verify_archive_zip(backend_zip, expected_bytes)
        if not flat_ok:
            return False, None, None, (
                f"packaging failed: backend archive failed preview verification: {flat_problem}; "
                "no output was published"
            )

        try:
            flat_bytes = backend_zip.read_bytes()
            final_bytes = modpack.with_root(flat_bytes, result.mod_id)
        except (OSError, modpack.PackError) as exc:
            return False, None, None, (
                f"packaging failed: could not adapt the flat backend archive to {result.mod_id}/root: {exc}; "
                "no output was published"
            )

        publication = stage_root / "publication"
        publication.mkdir()
        staged_zip = publication / zip_name
        staged_sums = publication / "SHA256SUMS"
        try:
            staged_zip.write_bytes(final_bytes)
            digest = hashlib.sha256(final_bytes).hexdigest()
            sums_text = f"{digest}  {zip_name}\n"
            staged_sums.write_text(sums_text, encoding="utf-8", newline="\n")
        except OSError as exc:
            return False, None, None, f"packaging failed: could not write verified temporary artifacts: {exc}"

        final_ok, final_problem = _verify_archive_zip(staged_zip, expected_bytes, prefix=f"{result.mod_id}/")
        if not final_ok:
            return False, None, None, (
                f"packaging failed: adapted archive failed preview verification: {final_problem}; "
                "no output was published"
            )
        try:
            published_zip = staged_zip.read_bytes()
            published_sums = staged_sums.read_text(encoding="utf-8")
        except OSError as exc:
            return False, None, None, f"packaging failed: could not read back temporary artifacts: {exc}"
        if published_zip != final_bytes:
            return False, None, None, "packaging failed: temporary ZIP changed before publication; no output was published"
        expected_sums = f"{hashlib.sha256(final_bytes).hexdigest()}  {zip_name}\n"
        if published_sums != expected_sums:
            return False, None, None, "packaging failed: temporary SHA256SUMS changed before publication; no output was published"

        published, problem = _publish_outputs(
            out,
            [(out / zip_name, staged_zip), (out / "SHA256SUMS", staged_sums)],
            stage_root,
        )
        if not published:
            return False, None, None, f"packaging failed: {problem}"
        return True, out / zip_name, out / "SHA256SUMS", "OK"
    finally:
        shutil.rmtree(stage_root, ignore_errors=True)


def _print_build_success(result: CheckResult, zip_path: Path, sums_path: Path, *, stream=None) -> None:
    out = sys.stdout if stream is None else stream
    print(f"Built ZIP: {zip_path}", file=out)
    print(f"Checksums: {sums_path}", file=out)
    entries = ", ".join(f"{result.mod_id}/{path}" for path in result.included)
    print(f"Archive entries ({len(result.included)}): {entries}", file=out)
    print("Installation:", file=out)
    print(
        f"  1. Extract this ZIP directly into <game>/Mods/ (Mods sits next to the "
        f"PUKEY_GODDESS_SHOT_TRICK folder); do not create a {result.mod_id} subfolder first, e.g. "
        f"unzip \"{zip_path.name}\" -d /path/to/Mods",
        file=out,
    )
    print(
        f"  2. Check that <game>/Mods/{result.mod_id}/mod.json exists (the ZIP already has the "
        f"{result.mod_id}/ root; not Mods/{result.mod_id}/{result.mod_id}/mod.json).",
        file=out,
    )
    print(
        "  3. Start or restart the game, tick the mod in Mods if it is off, close the menu and test it in game.",
        file=out,
    )
    for line in _release_lines(result):
        print(line, file=out)


def resolve_mod_dir(mod_arg: Path | None, workspace: Path) -> Path:
    workspace = Path(workspace).expanduser()
    try:
        workspace = workspace.resolve()
    except OSError:
        workspace = workspace.absolute()
    if mod_arg is None:
        cwd = Path.cwd().resolve()
        if (cwd / "mod.json").is_file() or (cwd / "mod.json").is_symlink():
            return cwd
        mods_dir = workspace / "mods"
        if mods_dir.is_dir():
            candidates = sorted(path.parent for path in mods_dir.glob("*/mod.json"))
            if not candidates:
                candidates = sorted(path.parent for path in mods_dir.glob("*/*/mod.json"))
            if len(candidates) == 1:
                return candidates[0]
            if len(candidates) > 1:
                names = ", ".join(str(path.relative_to(workspace)) for path in candidates)
                raise ValueError(
                    f"no mod specified and {mods_dir} has several mods: {names}. "
                    f"Pass one, for example: check-mod mods/{candidates[0].name}"
                )
        if (workspace / "mod.json").is_file():
            return workspace
        raise ValueError(
            "no mod specified. Pass a mod folder, for example: check-mod mods/MyMod"
        )

    raw = Path(mod_arg).expanduser()
    options: list[Path] = []
    if raw.is_absolute():
        options.append(raw)
    else:
        options.append(workspace / raw)
        options.append(Path.cwd() / raw)
        if len(raw.parts) == 1:
            options.append(workspace / "mods" / raw)
    for option in options:
        if option.is_file() and option.name == "mod.json":
            return option.parent
        if option.exists():
            return option
    # Keep a missing explicit path as-is so the checker reports the useful error.
    return options[0]


def _print_help(*, stream=None) -> None:
    out = sys.stdout if stream is None else stream
    print(
        "Usage:\n"
        "  check-mod [MOD] [--json] [--pndm PATH] [--no-installer] [--schemas DIR]\n"
        "  build-zip [MOD] [--out DIR] [--preview] [--json] [--pndm PATH] [--no-installer] [--schemas DIR]\n\n"
        "MOD is the mod folder that directly contains mod.json (default: the current mod, or the\n"
        "only mod in <workspace>/mods). From a generated workspace use ./check-mod.sh and\n"
        "./build-zip.sh instead.\n\n"
        "Check mod runs static checks only: it never launches the game or executes mod Lua, so it\n"
        "cannot prove live behaviour. It reuses the shipped mod/drinks/cards schemas, the loader\n"
        "manifest rules and the installer's pndm validate when available. Errors show the mod,\n"
        "file, field or line, observed value and a specific fix. Optional checks that need an\n"
        "installed game or enabled mods are reported separately and do not block packaging.\n\n"
        "Build ZIP previews the archive, blocks packaging on errors, verifies the backend\n"
        "archive member bytes against the staged preview, then adapts the flat pndm pack output\n"
        "into one <ModId>/ root so the ZIP extracts directly into <game>/Mods/ and yields\n"
        "<ModId>/mod.json (no precreated subfolder). It writes <ModId>-<version>.zip plus\n"
        "recomputed SHA256SUMS using pndm pack (or the bundled packer with the same flat\n"
        "conventions) when the installer CLI is available or opted in. Exclusions owned by\n"
        "Build ZIP: local state (config.json/data.json), saves, logs, workspace references,\n"
        "SDK/reference exports and links outside the mod folder; shared pndm pack/schema rules\n"
        "own dotfiles, existing *.zip/SHA256SUMS and .pndmignore. Prior good outputs are kept\n"
        "on any failure. Project/workspace/current-folder installer binaries are never run\n"
        "automatically; use absolute trusted PATH entries outside cwd/workspace/project or explicit --pndm/env only.\n\n"
        "Exit status: 0 = no errors, 1 = check errors / packaging blocked, 2 = usage error.\n"
        f"Installer CLI setup: {INSTALLER_SETUP}",
        file=out,
    )


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="check-mod",
        description="Check a Pandemonium mod statically or build a shareable ZIP without launching the game.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    def common(p: argparse.ArgumentParser) -> None:
        p.add_argument("mod", nargs="?", type=Path, help="mod folder directly containing mod.json (default: current/only mod)")
        p.add_argument("--workspace", "--root", dest="workspace", type=Path, default=Path.cwd(), help="workspace folder (default: current directory)")
        p.add_argument("--json", action="store_true", help="print a machine-readable JSON report")
        p.add_argument("--pndm", type=Path, default=None, help="path to PandemoniumInstaller or pndm (default: absolute trusted PATH/env)")
        p.add_argument("--no-installer", action="store_true", help="do not look for/run the installer CLI; use bundled checks/packer")
        p.add_argument("--schemas", type=Path, default=None, help="api folder holding mod/drinks/cards schemas (default: bundled/workspace api)")

    check_parser = sub.add_parser("check", aliases=["check-mod"], help="run static checks without launching the game")
    common(check_parser)
    check_parser.set_defaults(func=cmd_check)

    pack_parser = sub.add_parser("pack", aliases=["build-zip"], help="check, preview and build <id>-<version>.zip + SHA256SUMS")
    common(pack_parser)
    pack_parser.add_argument("--out", "--zip-out", "-o", dest="out", type=Path, default=Path.cwd(), help="output folder for the ZIP and SHA256SUMS (default: current directory)")
    pack_parser.add_argument("--preview", "--dry-run", dest="preview", action="store_true", help="show the archive preview without writing files")
    pack_parser.set_defaults(func=cmd_pack)
    return parser


def _report_dict(result: CheckResult, **extra: Any) -> dict:
    data = result.to_dict()
    data.update(extra)
    return data


def cmd_check(args: argparse.Namespace) -> int:
    try:
        mod_dir = resolve_mod_dir(args.mod, args.workspace)
    except ValueError as exc:
        if args.json:
            print(json.dumps({"ok": False, "exit_code": EXIT_USAGE, "error": str(exc)}, indent=2, ensure_ascii=False))
        else:
            print(f"check-mod failed: {exc}", file=sys.stderr)
        return EXIT_USAGE
    if args.no_installer and args.pndm is not None:
        message = "--no-installer and --pndm cannot be used together; choose one"
        if args.json:
            print(json.dumps({"ok": False, "exit_code": EXIT_USAGE, "error": message}, indent=2, ensure_ascii=False))
        else:
            print(f"check-mod failed: {message}", file=sys.stderr)
        return EXIT_USAGE
    if args.pndm is not None:
        found, error = find_installer(args.pndm, workspace=args.workspace, mod_dir=mod_dir)
        if found is None:
            message = f"installer CLI not found: {error or args.pndm}. Fix: pass --pndm /path/to/PandemoniumInstaller, or remove --pndm to use the bundled checker."
            if args.json:
                print(json.dumps({"ok": False, "exit_code": EXIT_USAGE, "error": message}, indent=2, ensure_ascii=False))
            else:
                print(f"check-mod failed: {message}", file=sys.stderr)
            return EXIT_USAGE
    result = check_mod(
        mod_dir,
        installer=None if args.no_installer else args.pndm,
        workspace=args.workspace,
        schemas=args.schemas,
        discover_installer=not args.no_installer and args.pndm is None,
    )
    if args.json:
        print(json.dumps(_report_dict(result, exit_code=0 if result.ok else EXIT_ERRORS), indent=2, ensure_ascii=False))
        return EXIT_OK if result.ok else EXIT_ERRORS
    _print_issues(result)
    _print_installer(result)
    print(
        f"Static check: {len(result.errors)} error(s), {len(result.warnings)} warning(s), "
        f"{len(result.optional)} optional check(s) needing the installed game; "
        f"{'OK' if result.ok else 'FAILED'} for {result.mod_id} ({mod_dir})."
    )
    print("Note: static checks do not launch the game or execute mod Lua; they cannot prove live behaviour.")
    if result.ok:
        print("Archive preview: run build-zip to preview and build the shareable ZIP.")
    return EXIT_OK if result.ok else EXIT_ERRORS


def cmd_pack(args: argparse.Namespace) -> int:
    try:
        mod_dir = resolve_mod_dir(args.mod, args.workspace)
    except ValueError as exc:
        if args.json:
            print(json.dumps({"ok": False, "exit_code": EXIT_USAGE, "error": str(exc)}, indent=2, ensure_ascii=False))
        else:
            print(f"build-zip failed: {exc}", file=sys.stderr)
        return EXIT_USAGE
    if args.no_installer and args.pndm is not None:
        message = "--no-installer and --pndm cannot be used together; choose one"
        if args.json:
            print(json.dumps({"ok": False, "exit_code": EXIT_USAGE, "error": message}, indent=2, ensure_ascii=False))
        else:
            print(f"build-zip failed: {message}", file=sys.stderr)
        return EXIT_USAGE
    if args.pndm is not None:
        found, error = find_installer(args.pndm, workspace=args.workspace, mod_dir=mod_dir)
        if found is None:
            message = f"installer CLI not found: {error or args.pndm}. Fix: pass --pndm /path/to/PandemoniumInstaller, or remove --pndm to use the bundled packer."
            if args.json:
                print(json.dumps({"ok": False, "exit_code": EXIT_USAGE, "error": message}, indent=2, ensure_ascii=False))
            else:
                print(f"build-zip failed: {message}", file=sys.stderr)
            return EXIT_USAGE
    result = check_mod(
        mod_dir,
        installer=None if args.no_installer else args.pndm,
        workspace=args.workspace,
        schemas=args.schemas,
        discover_installer=not args.no_installer and args.pndm is None,
    )
    zip_name = _normalize_zip_name(result)
    # Preview first, even when packaging will be blocked.
    if not args.json:
        _print_issues(result)
        _print_installer(result)
        _print_preview(result, zip_name=zip_name)
    if not result.ok:
        message = "packaging blocked: fix the errors above and run Build ZIP again."
        if args.json:
            print(json.dumps(_report_dict(result, built=False, exit_code=EXIT_ERRORS, message=message),
                             indent=2, ensure_ascii=False))
        else:
            print(f"build-zip failed: {message}")
            print("No ZIP or SHA256SUMS was written.")
        return EXIT_ERRORS
    if args.preview:
        if args.json:
            print(json.dumps(_report_dict(result, built=False, preview=True, exit_code=EXIT_OK,
                                          zip_name=zip_name, message="preview only; no files written"),
                             indent=2, ensure_ascii=False))
        else:
            print("Preview only: no ZIP or SHA256SUMS was written.")
        return EXIT_OK
    if args.out is None:
        args.out = Path.cwd()
    built, zip_path, sums_path, message = build_zip(
        result,
        out_dir=args.out,
        installer=None if args.no_installer else args.pndm,
        workspace=args.workspace,
        discover_installer=not args.no_installer and args.pndm is None,
    )
    if not built or zip_path is None or sums_path is None:
        if args.json:
            print(json.dumps(_report_dict(result, built=False, exit_code=EXIT_ERRORS, message=message),
                             indent=2, ensure_ascii=False))
        else:
            print(f"build-zip failed: {message}")
        return EXIT_ERRORS
    if args.json:
        payload = zip_path.read_bytes()
        print(json.dumps(_report_dict(
            result,
            built=True,
            exit_code=EXIT_OK,
            zip=str(zip_path),
            checksums=str(sums_path),
            sha256=hashlib.sha256(payload).hexdigest(),
            zip_name=zip_name,
            message=message,
        ), indent=2, ensure_ascii=False))
    else:
        print("Static check: OK (does not prove live behaviour).")
        _print_build_success(result, zip_path, sums_path)
    return EXIT_OK


def main(argv: list[str] | None = None) -> int:
    if sys.version_info < (3, 10):
        print("Modders Tools requires Python 3.10 or newer.", file=sys.stderr)
        return EXIT_USAGE
    args_list = list(sys.argv[1:] if argv is None else argv)
    if not args_list or args_list[0] in ("-h", "--help") or "-h" in args_list or "--help" in args_list:
        _print_help()
        return EXIT_OK
    parser = build_parser()
    try:
        args = parser.parse_args(args_list)
    except SystemExit as exc:
        code = exc.code
        if code == 0:
            return EXIT_OK
        return EXIT_USAGE
    try:
        return args.func(args)
    except ValueError as exc:
        print(f"failed: {exc}", file=sys.stderr)
        return EXIT_USAGE
    except OSError as exc:
        print(f"failed: {exc}", file=sys.stderr)
        return EXIT_USAGE


if __name__ == "__main__":
    raise SystemExit(main())
