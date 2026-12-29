#!/usr/bin/env python3
"""ZIP packing that follows the installer ``pndm pack`` conventions.

The installer's packer writes ``<id>-<version>.zip`` and ``SHA256SUMS`` with
files stored relative to the mod folder (no extra top-level folder), sorted by
name and stored without compression. Dotfiles/dot-directories, existing ``*.zip``
and ``SHA256SUMS`` files are skipped, and ``.pndmignore`` globs are honoured.
"""
from __future__ import annotations

from functools import lru_cache
import hashlib
import io
import json
from pathlib import Path
import zipfile

class PackError(ValueError):
    pass


ARCHIVE_MAX_ENTRY_BYTES = 240
ARCHIVE_MAX_FILES = 65535
ARCHIVE_MAX_FILE_BYTES = 0xFFFFFFFF
ARCHIVE_MAX_TOTAL_BYTES = 0xFFFFFFFF
RESERVED_WINDOWS_NAMES = {
    "CON", "PRN", "AUX", "NUL",
    *(f"COM{index}" for index in range(1, 10)),
    *(f"LPT{index}" for index in range(1, 10)),
}


def portable_entry_problem(relative: str) -> str | None:
    """Return why a relative archive entry is unsafe/nonportable, or None."""
    try:
        encoded = relative.encode("utf-8")
    except UnicodeEncodeError:
        return "is not valid UTF-8 text"
    if len(encoded) > ARCHIVE_MAX_ENTRY_BYTES:
        return f"is {len(encoded)} UTF-8 bytes long (portable limit {ARCHIVE_MAX_ENTRY_BYTES})"
    if "\\" in relative:
        return "contains a backslash"
    if relative.startswith("/"):
        return "starts with '/'"
    if ":" in relative:
        return "contains ':' (drive letter or alternate stream)"
    if any(ord(char) < 32 or ord(char) == 127 for char in relative):
        return "contains a control character"
    if any(char in '<>|"?*' for char in relative):
        return "contains a character not portable to Windows (<>|\"?*)"
    parts = relative.split("/")
    if any(part in ("", ".", "..") for part in parts):
        return "contains an empty, '.' or '..' path segment"
    for part in parts:
        if part.startswith(" "):
            return "has a path component starting with a space"
        if part.endswith((" ", ".")):
            return "has a path component ending with a space or dot"
        stem = part.split(".", 1)[0].rstrip(" ").upper()
        if stem in RESERVED_WINDOWS_NAMES:
            return f"uses reserved Windows device name '{part}'"
    return None


def portable_file_name_problem(name: str) -> str | None:
    """Return why an output file basename is unsafe/nonportable, or None."""
    if "/" in name:
        return "contains '/' (expected a single file name)"
    return portable_entry_problem(name)


@lru_cache(maxsize=None)
def glob_match(pattern: str, text: str) -> bool:
    """Match the installer's ``glob_match`` (``**``, ``*`` without ``/``, ``?``)."""
    if not pattern:
        return not text
    head = pattern[0]
    if head == "*":
        if len(pattern) > 1 and pattern[1] == "*":
            rest = 2
            while rest < len(pattern) and pattern[rest] == "*":
                rest += 1
            if rest == len(pattern):
                return True
            return any(glob_match(pattern[rest:], text[index:]) for index in range(len(text) + 1))
        for index in range(len(text) + 1):
            if index > 0 and text[index - 1] == "/":
                break
            if glob_match(pattern[1:], text[index:]):
                return True
        return False
    if head == "?":
        return bool(text) and text[0] != "/" and glob_match(pattern[1:], text[1:])
    return bool(text) and text[0] == head and glob_match(pattern[1:], text[1:])


class Ignore:
    def __init__(self, patterns: list[str] | None = None):
        self.patterns = patterns or []

    @classmethod
    def load(cls, root: Path) -> "Ignore":
        path = root / ".pndmignore"
        try:
            text = path.read_text(encoding="utf-8")
        except FileNotFoundError:
            return cls()
        except OSError as exc:
            raise PackError(f"Could not read {path}: {exc}") from exc
        patterns = []
        for line in text.splitlines():
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            patterns.append(line.replace("\\", "/"))
        return cls(patterns)

    def matches(self, relative: str, is_dir: bool) -> bool:
        relative = relative[2:] if relative.startswith("./") else relative
        probes = [relative]
        if is_dir:
            probes.append(relative + "/")
        for raw in self.patterns:
            anchored = raw.startswith("/")
            pattern = raw[1:] if anchored else raw
            dir_only = pattern.endswith("/")
            pattern = pattern.rstrip("/")
            if not pattern:
                continue
            if anchored or "/" in pattern:
                if any(glob_match(pattern, probe) for probe in probes):
                    return True
            else:
                for probe in probes:
                    if any(glob_match(pattern, part) for part in probe.split("/")):
                        return True
            if dir_only and relative == pattern:
                return True
        return False


def _is_pack_output(name: str) -> bool:
    lower = name.lower()
    return lower == "sha256sums" or lower.endswith(".zip")


def _collect(
    root: Path,
    directory: Path,
    skip: set[str],
    ignore: Ignore,
    out: dict[str, Path],
) -> None:
    try:
        entries = sorted(directory.iterdir(), key=lambda item: item.name)
    except OSError as exc:
        raise PackError(f"Could not read {directory}: {exc}") from exc
    for path in entries:
        name = path.name
        if name.startswith("."):
            continue
        if _is_pack_output(name):
            continue
        try:
            relative = path.relative_to(root).as_posix()
        except ValueError as exc:
            raise PackError(f"{path} is outside the mod folder") from exc
        try:
            is_symlink = path.is_symlink()
            is_dir = path.is_dir()
            is_file = path.is_file()
        except OSError as exc:
            raise PackError(f"Could not inspect {path}: {exc}") from exc
        if is_symlink:
            try:
                target = path.resolve(strict=True)
            except OSError as exc:
                raise PackError(f"Could not resolve {path}: {exc}") from exc
            if not _inside(target, root):
                raise PackError(f"Refusing to pack {path}: it points outside {root}")
            if target.is_dir():
                raise PackError(f"Refusing to pack {path}: symlinked folders are not supported")
            if ignore.matches(relative, False):
                continue
        elif is_dir:
            if ignore.matches(relative, True):
                continue
            _collect(root, path, skip, ignore, out)
            continue
        elif not is_file:
            continue
        try:
            canonical = path.resolve(strict=True)
        except OSError as exc:
            raise PackError(f"Could not resolve {path}: {exc}") from exc
        if not _inside(canonical, root):
            raise PackError(f"Refusing to pack {path}: it is outside {root}")
        if relative in skip or ignore.matches(relative, False):
            continue
        out[relative] = canonical


def _inside(target: Path, root: Path) -> bool:
    try:
        target.relative_to(root)
        return True
    except ValueError:
        return False


def _zip_bytes(files: dict[str, Path]) -> bytes:
    if len(files) > 65535:
        raise PackError("too many files for a zip archive")
    buffer = io.BytesIO()
    with zipfile.ZipFile(buffer, "w", compression=zipfile.ZIP_STORED) as archive:
        for name in sorted(files):
            path = files[name]
            try:
                data = path.read_bytes()
            except OSError as exc:
                raise PackError(f"Could not read {path}: {exc}") from exc
            if len(name.encode("utf-8")) > 65535:
                raise PackError("a file name in the mod is too long")
            if len(data) > 0xFFFFFFFF:
                raise PackError(f"{path} is larger than 4 GiB")
            info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_STORED
            info.external_attr = 0
            info.flag_bits = 0x800
            archive.writestr(info, data)
    return buffer.getvalue()


def _manifest_id_version(root: Path) -> tuple[str, str]:
    manifest_path = root / "mod.json"
    try:
        raw = json.loads(manifest_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise PackError(f"Could not read {manifest_path}: {exc}") from exc
    if not isinstance(raw, dict):
        raise PackError("mod.json must contain a JSON object")
    mod_id = raw.get("id")
    version = raw.get("version")
    if not isinstance(mod_id, str) or not mod_id or "/" in mod_id or "\\" in mod_id or mod_id in (".", ".."):
        raise PackError("mod.json has an invalid id")
    if not isinstance(version, str) or not version or "/" in version or "\\" in version or version in (".", ".."):
        raise PackError("mod.json has an invalid version")
    return mod_id, version


def pack_mod(mod_dir: str | Path, out_dir: str | Path | None = None) -> tuple[Path, Path, int]:
    """Build ``<id>-<version>.zip`` and ``SHA256SUMS``; return paths and file count."""
    try:
        root = Path(mod_dir).resolve(strict=True)
    except OSError as exc:
        raise PackError(f"Could not open {mod_dir}: {exc}") from exc
    if not root.is_dir():
        raise PackError(f"{mod_dir} is not a folder")
    mod_id, version = _manifest_id_version(root)
    output = Path(out_dir).resolve() if out_dir is not None else Path.cwd().resolve()
    try:
        output.mkdir(parents=True, exist_ok=True)
    except OSError as exc:
        raise PackError(f"Could not create {output}: {exc}") from exc

    zip_name = f"{mod_id}-{version}.zip"
    zip_path = output / zip_name
    sums_path = output / "SHA256SUMS"
    skip: set[str] = set()
    if _inside(output, root):
        prefix = output.relative_to(root).as_posix()
        if prefix == ".":
            skip.update({"SHA256SUMS", zip_name})
        else:
            skip.update({f"{prefix}/SHA256SUMS", f"{prefix}/{zip_name}"})

    ignore = Ignore.load(root)
    files: dict[str, Path] = {}
    _collect(root, root, skip, ignore, files)
    if not files:
        raise PackError("the mod folder contains no files")
    payload = _zip_bytes(files)
    try:
        zip_path.write_bytes(payload)
        sums = f"{hashlib.sha256(payload).hexdigest()}  {zip_name}\n"
        sums_path.write_text(sums, encoding="utf-8", newline="\n")
    except OSError as exc:
        raise PackError(f"Could not write pack output: {exc}") from exc
    return zip_path, sums_path, len(files)


def with_root(zip_bytes: bytes, root_name: str) -> bytes:
    """Adapt a flat pndm pack archive into one ``<root_name>/`` archive root.

    The installer's ``pndm pack`` and the bundled packer write entries relative
    to the mod folder. H25's shareable Build ZIP must extract
    directly into ``Mods/`` and yield ``<ModId>/mod.json``, so both the pndm pack
    path and the bundled path pass their flat output through this one function.
    Entry order, stored compression, fixed timestamp and UTF-8 names follow the
    same conventions as ``_zip_bytes``.
    """
    if (
        not isinstance(root_name, str)
        or not root_name
        or root_name in (".", "..")
        or "/" in root_name
        or "\\" in root_name
        or ":" in root_name
    ):
        raise PackError("invalid archive root name")
    root_problem = portable_entry_problem(root_name)
    if root_problem is not None:
        raise PackError(f"invalid archive root name {root_name!r}: {root_problem}")
    try:
        with zipfile.ZipFile(io.BytesIO(zip_bytes)) as archive:
            infos = archive.infolist()
            if len(infos) > 65535:
                raise PackError("too many files for a zip archive")
            names = [info.filename for info in infos]
            if len(names) != len(set(names)):
                raise PackError("the flat archive contains duplicate entry names")
            rooted: dict[str, bytes] = {}
            for info in infos:
                name = info.filename
                if info.is_dir() or name.endswith("/"):
                    raise PackError(f"the flat archive contains a folder entry: {name}")
                if (
                    not name
                    or name.startswith(("/", "\\"))
                    or "\\" in name
                    or ":" in name
                    or "\x00" in name
                ):
                    raise PackError(f"the flat archive contains an unsafe entry path: {name!r}")
                parts = name.split("/")
                if any(part in ("", ".", "..") for part in parts):
                    raise PackError(f"the flat archive contains an unsafe entry path: {name!r}")
                try:
                    data = archive.read(info)
                except (OSError, RuntimeError, zipfile.BadZipFile) as exc:
                    raise PackError(f"could not read flat archive entry {name}: {exc}") from exc
                if len(data) > 0xFFFFFFFF:
                    raise PackError(f"{name} is larger than 4 GiB")
                full = f"{root_name}/{name}"
                if len(full.encode("utf-8")) > 65535:
                    raise PackError("a file name in the mod is too long")
                rooted_problem = portable_entry_problem(full)
                if rooted_problem is not None:
                    raise PackError(
                        f"the rooted archive contains an unsafe/nonportable entry path {full!r}: {rooted_problem}"
                    )
                rooted[full] = data
    except zipfile.BadZipFile as exc:
        raise PackError(f"the backend produced an invalid zip archive: {exc}") from exc

    if not rooted:
        raise PackError("the backend produced an empty zip archive")
    buffer = io.BytesIO()
    try:
        with zipfile.ZipFile(buffer, "w", compression=zipfile.ZIP_STORED) as archive:
            for name in sorted(rooted):
                data = rooted[name]
                info = zipfile.ZipInfo(name, date_time=(1980, 1, 1, 0, 0, 0))
                info.compress_type = zipfile.ZIP_STORED
                info.external_attr = 0
                info.flag_bits = 0x800
                archive.writestr(info, data)
    except (OSError, ValueError, zipfile.BadZipFile) as exc:
        raise PackError(f"could not write the rooted zip archive: {exc}") from exc
    payload = buffer.getvalue()
    if len(payload) > 0xFFFFFFFF:
        raise PackError("the rooted archive is larger than 4 GiB")
    return payload
