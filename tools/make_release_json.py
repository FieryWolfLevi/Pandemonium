#!/usr/bin/env python3
"""Generate release.json and SHA256SUMS for a Pandemonium release.

The manifest is consumed by PandemoniumLoader's self-update service
and by the installer.  It is written to
dist/release.json and signed by tools/minisign_sign.sh in CI.

Usage:
    tools/make_release_json.py --tag v1.2.3 --notes-file notes.md
    tools/make_release_json.py --tag v1.2.4-beta.1 --dist dist
    tools/make_release_json.py --self-test
    tools/make_release_json.py --fixture-dir installer/tests/fixtures/release-dist

Assets expected in --dist (built by the release workflow):
    version.dll, PandemoniumLoader.dll, loader-scripts.zip

Every ``files[]`` entry names a directory in ``dest`` (trailing slash). The
installed target is ``dest + name``; ``"unzip": true`` means the asset is a zip
that is extracted into ``dest``. This is the same contract enforced by the
installer, the self-update service and the shim.

SHA256SUMS covers every regular file in --dist except SHA256SUMS itself and
minisign signatures (*.minisig).  That includes release.json and any installer
or legacy zip that happens to be present.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import tempfile
import zipfile
from pathlib import Path
from typing import Any

DEFAULT_REPO = "FieryWolfLevi/Pandemonium"
GAME_APPID = 4150720

WIN64_DEST = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/"
LOADER_SCRIPTS_DEST = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PandemoniumLoader/"

# (asset name in dist/, install destination, is a zip that must be unpacked)
PAYLOAD: tuple[tuple[str, str, bool], ...] = (
    ("version.dll", WIN64_DEST, False),
    ("PandemoniumLoader.dll", WIN64_DEST, False),
    ("loader-scripts.zip", LOADER_SCRIPTS_DEST, True),
)

# Deterministic fixture contents: the committed installer test parses the same
# release.json and checks these exact paths and bytes.
FIXTURE_SCRIPTS: tuple[tuple[str, bytes], ...] = (
    ("Scripts/main.lua", b'return { version = "1.1.0" }\n'),
    ("Scripts/core/version.lua", b'return "1.1.0"\n'),
)

TAG_RE = re.compile(r"^v(?P<version>\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$")
API_VERSION_CANDIDATES = ("version", "version.txt")
API_VERSION_LUA = Path("loader/PandemoniumLoader/Scripts/core/version.lua")


def parse_tag(tag: str) -> dict[str, Any]:
    """Split a release tag into version, channel and prerelease flag."""
    match = TAG_RE.match(tag)
    if not match:
        raise ValueError(
            f"invalid tag '{tag}': expected vX.Y.Z or vX.Y.Z-beta.N"
        )
    version = match.group("version")
    prerelease = "-" in version
    return {
        "version": version,
        "channel": "beta" if prerelease else "stable",
        "prerelease": prerelease,
    }


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def read_version(root: Path) -> str | None:
    path = root / "VERSION"
    return path.read_text(encoding="utf-8").strip() if path.is_file() else None


def read_api_version(root: Path, fallback: str) -> str:
    """Prefer the version exposed to mods at runtime."""
    path = root / API_VERSION_LUA
    if path.is_file():
        match = re.fullmatch(r'\s*return\s+"([^"]+)"\s*', path.read_text(encoding="utf-8"))
        if not match:
            raise ValueError(f"Invalid API version in {path}")
        return match.group(1).strip()
    for name in API_VERSION_CANDIDATES:
        path = root / "api" / name
        if path.is_file():
            value = path.read_text(encoding="utf-8").strip()
            if value:
                return value
    return fallback


def check_version(root: Path, version: str, allow_mismatch: bool) -> None:
    """VERSION is the single source; reject a tag that does not match it."""
    stored = read_version(root)
    if stored is None:
        return
    base = version.split("-", 1)[0]
    if stored not in (version, base) and not allow_mismatch:
        raise ValueError(
            f"tag version '{version}' does not match VERSION '{stored}'; "
            "run tools/bump_version.sh or pass --allow-version-mismatch"
        )


def make_manifest(
    parsed: dict[str, Any],
    dist: Path,
    repo: str,
    notes: str,
    api_version: str,
    min_build: str | None = None,
    version_override: str | None = None,
) -> dict[str, Any]:
    """Build the release manifest dictionary."""
    version = version_override or parsed["version"]
    tag = f"v{version}"
    files: list[dict[str, Any]] = []

    for name, dest, unzip in PAYLOAD:
        path = dist / name
        if not path.is_file():
            raise ValueError(f"missing release asset: {path}")
        entry: dict[str, Any] = {
            "name": name,
            "url": f"https://github.com/{repo}/releases/download/{tag}/{name}",
            "sha256": sha256_file(path),
            "size": path.stat().st_size,
            "dest": dest,
        }
        if unzip:
            entry["unzip"] = True
        files.append(entry)

    game: dict[str, Any] = {"appid": GAME_APPID}
    if min_build is not None and min_build.strip():
        value = min_build.strip()
        game["min_build"] = int(value) if value.isdigit() else value

    return {
        "version": version,
        "channel": parsed["channel"],
        "api": api_version.strip(),
        "game": game,
        "files": files,
        "notes": notes,
    }


def write_sums(dist: Path, out: Path) -> list[tuple[str, str]]:
    """Write SHA256SUMS over every regular file in dist (excluding sigs)."""
    entries: list[tuple[str, str]] = []
    # GitHub publishes dist/installer/* alongside the top-level downloads.
    # Use their download names so sha256sum works in a single directory.
    assets = [*dist.iterdir(), *(dist / "installer").glob("*")]
    seen = set()
    for path in sorted(assets, key=lambda p: p.name):
        if not path.is_file():
            continue
        if path.name in {"SHA256SUMS"} or path.name.startswith("."):
            continue
        if path.name.endswith(".minisig") or path.name.endswith(".sig"):
            continue
        if path.name in seen:
            raise ValueError(f"duplicate release asset name: {path.name}")
        seen.add(path.name)
        entries.append((sha256_file(path), path.name))

    out.write_text(
        "".join(f"{digest}  {name}\n" for digest, name in entries),
        encoding="utf-8",
    )
    return entries


def target_path(entry: dict[str, Any]) -> str:
    """The final installed path for one ``files[]`` entry."""
    dest = str(entry["dest"])
    return dest if entry.get("unzip") else dest + str(entry["name"])


def is_allowed_destination(entry: dict[str, Any]) -> bool:
    """Mirror the Rust/native allowlist for one release asset."""
    dest = str(entry["dest"]).replace("\\", "/").rstrip("/").lower()
    name = str(entry["name"]).lower()
    if entry.get("unzip"):
        return dest == LOADER_SCRIPTS_DEST.rstrip("/").lower()
    return dest == WIN64_DEST.rstrip("/").lower() and name in {
        "version.dll",
        "pandemoniumloader.dll",
    }


def write_loader_scripts_zip(path: Path, entries: tuple[tuple[str, bytes], ...] = FIXTURE_SCRIPTS) -> None:
    """Write a deterministic DEFLATE zip for tests and fixtures."""
    with zipfile.ZipFile(path, "w") as archive:
        for name, data in entries:
            info = zipfile.ZipInfo(name, date_time=(2020, 1, 1, 0, 0, 0))
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            archive.writestr(info, data)


def _write_fixture(dist: Path) -> None:
    dist.mkdir(parents=True, exist_ok=True)
    (dist / "version.dll").write_bytes(b"MZ fake version proxy\n")
    (dist / "PandemoniumLoader.dll").write_bytes(b"MZ fake loader runtime\n")
    write_loader_scripts_zip(dist / "loader-scripts.zip")


def write_fixture(directory: Path) -> Path:
    """Emit a tiny fake dist plus a release.json generated by this script.

    The installer's cross-check test reads this directory directly, so the
    fixture proves that the producer and consumer agree on the directory-dest
    / unzip contract.
    """
    _write_fixture(directory)
    manifest = make_manifest(
        parse_tag("v1.2.3"),
        directory,
        DEFAULT_REPO,
        "Fixture for the installer cross-check test",
        "1.1.0",
    )
    (directory / "release.json").write_text(
        json.dumps(manifest, indent=2) + "\n", encoding="utf-8"
    )
    return directory


def run_self_test() -> int:
    checks = 0

    def check(condition: bool, message: str) -> None:
        nonlocal checks
        checks += 1
        if not condition:
            raise AssertionError(message)

    stable = parse_tag("v1.2.3")
    check(stable["version"] == "1.2.3", "stable version")
    check(stable["channel"] == "stable", "stable channel")
    check(stable["prerelease"] is False, "stable prerelease flag")

    beta = parse_tag("v1.2.4-beta.2")
    check(beta["version"] == "1.2.4-beta.2", "beta version")
    check(beta["channel"] == "beta", "beta channel")
    check(beta["prerelease"] is True, "beta prerelease flag")

    try:
        parse_tag("1.2.3")
    except ValueError:
        check(True, "invalid tag rejected")
    else:
        check(False, "invalid tag should be rejected")

    with tempfile.TemporaryDirectory(prefix="pndm-release-") as tmp:
        root = Path(tmp)
        dist = root / "dist"
        _write_fixture(dist)
        (root / "VERSION").write_text("1.2.3\n", encoding="utf-8")
        (root / API_VERSION_LUA).parent.mkdir(parents=True)
        (root / API_VERSION_LUA).write_text('return "1.4.0"\n', encoding="utf-8")
        (root / "api").mkdir()
        (root / "api" / "version").write_text("2.0.0\n", encoding="utf-8")

        api = read_api_version(root, read_version(root) or "0.0.0")
        check(api == "1.4.0", "runtime API version")
        (root / API_VERSION_LUA).unlink()
        api = read_api_version(root, "0.0.0")
        check(api == "2.0.0", "api version from api/version")
        check(read_version(root) == "1.2.3", "release version from VERSION")

        manifest = make_manifest(
            stable, dist, DEFAULT_REPO, "Line one\nLine two", api, None
        )
        check(manifest["version"] == "1.2.3", "manifest version")
        check(manifest["channel"] == "stable", "manifest channel")
        check(manifest["api"] == "2.0.0", "manifest api")
        check(manifest["game"] == {"appid": GAME_APPID}, "game appid")
        check(manifest["notes"] == "Line one\nLine two", "manifest notes")
        check(len(manifest["files"]) == 3, "payload file count")

        by_name = {entry["name"]: entry for entry in manifest["files"]}
        dll = by_name["version.dll"]
        check(dll["url"] == (
            "https://github.com/FieryWolfLevi/Pandemonium/releases/download/"
            "v1.2.3/version.dll"
        ), "download url")
        check(dll["dest"] == WIN64_DEST, "dll destination")
        check(dll["sha256"] == sha256_file(dist / "version.dll"), "dll sha256")
        check(dll["size"] == (dist / "version.dll").stat().st_size, "dll size")
        check("unzip" not in dll, "dll is not unzipped")

        scripts = by_name["loader-scripts.zip"]
        check(scripts["dest"] == LOADER_SCRIPTS_DEST, "scripts destination")
        check(scripts.get("unzip") is True, "scripts unzip flag")

        # The directory-dest contract shared by the installer, updater and shim.
        check(
            all(entry["dest"].endswith("/") for entry in manifest["files"]),
            "every dest is a directory",
        )
        targets = [target_path(entry) for entry in manifest["files"]]
        check(target_path(dll) == WIN64_DEST + "version.dll", "dll final target")
        check(
            target_path(scripts) == LOADER_SCRIPTS_DEST,
            "zip final target is its extraction directory",
        )
        check(len(set(targets)) == len(targets), "final targets are unique")
        check(
            all(is_allowed_destination(entry) for entry in manifest["files"]),
            "every destination is in the native allowlist",
        )
        with zipfile.ZipFile(dist / "loader-scripts.zip") as archive:
            check(
                archive.namelist() == [name for name, _ in FIXTURE_SCRIPTS],
                "fixture zip entries",
            )
            check(
                archive.read("Scripts/main.lua")
                == FIXTURE_SCRIPTS[0][1],
                "fixture zip contents",
            )

        beta_manifest = make_manifest(
            beta, dist, DEFAULT_REPO, "", api, "1234567"
        )
        check(beta_manifest["version"] == "1.2.4-beta.2", "beta manifest version")
        check(beta_manifest["channel"] == "beta", "beta manifest channel")
        check(beta_manifest["game"]["min_build"] == 1234567, "min_build as int")

        (root / "api" / "version").unlink()
        fallback = read_api_version(root, read_version(root) or "0.0.0")
        check(fallback == "1.2.3", "api fallback to VERSION")

        check_version(root, "1.2.3", allow_mismatch=False)
        check(True, "matching VERSION accepted")
        try:
            check_version(root, "1.2.4", allow_mismatch=False)
        except ValueError:
            check(True, "mismatched VERSION rejected")
        else:
            check(False, "mismatched VERSION should be rejected")
        check_version(root, "1.2.4", allow_mismatch=True)
        check(True, "mismatched VERSION allowed with flag")

        (dist / "release.json").write_text("{}\n", encoding="utf-8")
        (dist / "SHA256SUMS").write_text("stale\n", encoding="utf-8")
        (dist / "release.json.minisig").write_text("sig\n", encoding="utf-8")
        installer = dist / "installer" / "PandemoniumInstaller-windows-x86_64.exe"
        installer.parent.mkdir()
        installer.write_bytes(b"fixture")
        sums = write_sums(dist, dist / "SHA256SUMS")
        check((sha256_file(installer), installer.name) in sums, "installer uses its GitHub download name")
        names = {name for _, name in sums}
        check("release.json" in names, "SHA256SUMS includes release.json")
        check("version.dll" in names, "SHA256SUMS includes dll")
        check("SHA256SUMS" not in names, "SHA256SUMS excludes itself")
        check("release.json.minisig" not in names, "SHA256SUMS excludes signatures")
        text = (dist / "SHA256SUMS").read_text(encoding="utf-8")
        check(
            f"{sha256_file(dist / 'release.json')}  release.json\n" in text,
            "SHA256SUMS checksum format",
        )

        fixture = root / "fixture"
        write_fixture(fixture)
        fixture_manifest = json.loads(
            (fixture / "release.json").read_text(encoding="utf-8")
        )
        fixture_targets = [target_path(entry) for entry in fixture_manifest["files"]]
        check(len(fixture_manifest["files"]) == 3, "fixture payload count")
        check(len(set(fixture_targets)) == 3, "fixture targets are unique")
        check(
            all(is_allowed_destination(entry) for entry in fixture_manifest["files"]),
            "fixture destinations are allowed",
        )
        check(
            (fixture / "loader-scripts.zip").is_file(),
            "fixture includes a real zip",
        )

    print(f"make_release_json self-test: OK ({checks} checks)")
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Generate release.json and SHA256SUMS."
    )
    parser.add_argument("--self-test", action="store_true", help="run built-in tests")
    parser.add_argument(
        "--fixture-dir",
        default=None,
        help="write a tiny fake dist + release.json for the installer cross-check test",
    )
    parser.add_argument("--tag", help="release tag, e.g. v1.2.3 or v1.2.4-beta.1")
    parser.add_argument("--root", default=None, help="repo root (default: this script's parent)")
    parser.add_argument("--dist", default=None, help="asset directory (default: dist)")
    parser.add_argument("--repo", default=DEFAULT_REPO, help="owner/name for download urls")
    parser.add_argument("--notes", default="", help="release notes text")
    parser.add_argument("--notes-file", default=None, help="read release notes from a file")
    parser.add_argument("--api-version", default=None, help="override the API version")
    parser.add_argument("--min-build", default=None, help="minimum supported game build id")
    parser.add_argument("--version", default=None, help="override the tag version")
    parser.add_argument("--out", default=None, help="manifest path (default: <dist>/release.json)")
    parser.add_argument("--sums", default=None, help="checksum path (default: <dist>/SHA256SUMS)")
    parser.add_argument("--allow-version-mismatch", action="store_true")
    args = parser.parse_args(argv)

    if args.self_test:
        return run_self_test()

    if args.fixture_dir:
        directory = Path(args.fixture_dir)
        write_fixture(directory)
        print(f"wrote fixture {directory}")
        return 0

    if not args.tag:
        parser.error("--tag is required (or use --self-test)")
    if not re.match(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$", args.repo):
        parser.error("--repo must look like owner/name")

    root = Path(args.root) if args.root else Path(__file__).resolve().parent.parent
    dist = Path(args.dist) if args.dist else root / "dist"
    out = Path(args.out) if args.out else dist / "release.json"
    sums = Path(args.sums) if args.sums else dist / "SHA256SUMS"

    try:
        parsed = parse_tag(args.tag)
        if args.version:
            parsed = parse_tag(f"v{args.version.lstrip('v')}")
        check_version(root, parsed["version"], args.allow_version_mismatch)

        notes = args.notes
        if args.notes_file:
            notes = Path(args.notes_file).read_text(encoding="utf-8").strip()
        elif notes:
            notes = notes.strip()

        base_version = parsed["version"].split("-", 1)[0]
        api_version = args.api_version or read_api_version(
            root, read_version(root) or base_version
        )
        manifest = make_manifest(
            parsed,
            dist,
            args.repo,
            notes,
            api_version,
            args.min_build,
        )
    except (ValueError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 1

    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    entries = write_sums(dist, sums)

    print(f"wrote {out} (version {manifest['version']}, {manifest['channel']})")
    print(f"wrote {sums} ({len(entries)} entries)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
