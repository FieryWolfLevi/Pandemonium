#!/usr/bin/env python3
"""Verify the exact files and URLs that a Pandemonium release publishes.

The website downloads the installers from:

    https://github.com/<repo>/releases/latest/download/PandemoniumInstaller-linux-x86_64
    https://github.com/<repo>/releases/latest/download/PandemoniumInstaller-windows-x86_64.exe

The installer and loader fetch:

    https://github.com/<repo>/releases/latest/download/release.json

and the URLs inside ``release.json`` point at the tag-specific assets.  This
script is the release-time guard for that contract: it checks the built
binaries, the loader payload, the generated manifest, its hashes and the
SHA256SUMS file before the workflow uploads anything.

Usage:
    tools/check_release_assets.py --dist dist --tag v1.2.0 \
        --repo FieryWolfLevi/Pandemonium
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

WIN64_DEST = "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/"
LOADER_DEST = WIN64_DEST + "PandemoniumLoader/"
PAYLOAD: dict[str, tuple[str, bool]] = {
    "version.dll": (WIN64_DEST, False),
    "PandemoniumLoader.dll": (WIN64_DEST, False),
    "loader-scripts.zip": (LOADER_DEST, True),
}
INSTALLER_ASSETS = (
    "PandemoniumInstaller-linux-x86_64",
    "PandemoniumInstaller-windows-x86_64.exe",
)
TOP_LEVEL_ASSETS = (
    "release.json",
    "release.json.minisig",
    "SHA256SUMS",
    "SHA256SUMS.minisig",
    "version.dll",
    "PandemoniumLoader.dll",
    "loader-scripts.zip",
    "THIRD-PARTY-LICENSES.md",
)
SIGNATURES = {"release.json.minisig", "SHA256SUMS.minisig"}
TAG_RE = re.compile(r"^v(?P<version>\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?)$")


class CheckError(Exception):
    """A release asset does not match the contract."""


def fail(message: str) -> None:
    raise CheckError(message)


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def check_file(path: Path) -> Path:
    if not path.is_file():
        fail(f"missing {path}")
    if path.stat().st_size == 0:
        fail(f"empty {path}")
    return path


def check_zip(path: Path, expected_entry: str | None = None) -> None:
    try:
        with zipfile.ZipFile(path) as archive:
            bad = archive.testzip()
            if bad is not None:
                fail(f"{path} has a corrupt entry: {bad}")
            if expected_entry is not None and expected_entry not in archive.namelist():
                fail(f"{path} is missing {expected_entry}")
    except zipfile.BadZipFile:
        fail(f"{path} is not a valid zip")


def check_manifest(dist: Path, tag: str, repo: str) -> str:
    match = TAG_RE.fullmatch(tag)
    if match is None:
        fail(f"invalid release tag {tag!r}; expected vX.Y.Z or vX.Y.Z-prerelease")
    version = match.group("version")
    channel = "beta" if "-" in version else "stable"

    manifest_path = check_file(dist / "release.json")
    try:
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    except json.JSONDecodeError as error:
        fail(f"release.json is not valid JSON: {error}")
    if not isinstance(manifest, dict):
        fail("release.json must be a JSON object")

    if manifest.get("version") != version:
        fail(
            f"release.json version {manifest.get('version')!r} does not match {version!r}"
        )
    if manifest.get("channel") != channel:
        fail(
            f"release.json channel {manifest.get('channel')!r} does not match {channel!r}"
        )
    api = manifest.get("api")
    if not isinstance(api, str) or not api.strip():
        fail("release.json has no non-empty api version")
    game = manifest.get("game")
    if not isinstance(game, dict) or "appid" not in game:
        fail("release.json has no game.appid")
    if not isinstance(manifest.get("notes"), str):
        fail("release.json notes must be a string")

    files = manifest.get("files")
    if not isinstance(files, list):
        fail("release.json files must be a list")

    seen: dict[str, dict[str, object]] = {}
    for entry in files:
        if not isinstance(entry, dict):
            fail("release.json files entries must be objects")
        name = entry.get("name")
        if not isinstance(name, str) or name not in PAYLOAD:
            fail(f"unexpected release payload name {name!r}")
        if name in seen:
            fail(f"duplicate release payload {name!r}")
        seen[name] = entry

        dest, unzip = PAYLOAD[name]
        if entry.get("dest") != dest:
            fail(f"{name}: dest {entry.get('dest')!r} does not match {dest!r}")
        if bool(entry.get("unzip", False)) is not unzip:
            fail(f"{name}: unzip flag does not match")

        expected_url = (
            f"https://github.com/{repo}/releases/download/{tag}/{name}"
        )
        if entry.get("url") != expected_url:
            fail(f"{name}: URL {entry.get('url')!r} does not match {expected_url!r}")

        path = check_file(dist / name)
        if entry.get("size") != path.stat().st_size:
            fail(f"{name}: manifest size does not match the built file")
        if entry.get("sha256") != sha256_file(path):
            fail(f"{name}: manifest SHA-256 does not match the built file")

    if set(seen) != set(PAYLOAD):
        fail(
            "release.json payload is incomplete: "
            f"expected {sorted(PAYLOAD)}, got {sorted(seen)}"
        )
    return version


def check_uploaded_assets(dist: Path, version: str) -> None:
    # tools/build_release.sh names the bundles from VERSION, which is the base
    # version even for a prerelease tag (v1.2.0-beta.1 -> 1.2.0).
    base_version = version.split("-", 1)[0]
    loader_zip = dist / f"PandemoniumLoader-{base_version}.zip"
    sdk_zip = dist / f"PandemoniumAPI-SDK-{base_version}.zip"
    for name in TOP_LEVEL_ASSETS:
        check_file(dist / name)
    check_file(loader_zip)
    check_file(sdk_zip)
    check_zip(loader_zip)
    check_zip(sdk_zip)
    check_zip(dist / "loader-scripts.zip", "Scripts/main.lua")

    for name in ("version.dll", "PandemoniumLoader.dll"):
        with (dist / name).open("rb") as handle:
            if handle.read(2) != b"MZ":
                fail(f"{name} is not a Windows PE file")

    installer_dir = dist / "installer"
    for name in INSTALLER_ASSETS:
        check_file(installer_dir / name)
    with (installer_dir / "PandemoniumInstaller-linux-x86_64").open("rb") as handle:
        if handle.read(4) != b"\x7fELF":
            fail("PandemoniumInstaller-linux-x86_64 is not a Linux ELF file")
    with (installer_dir / "PandemoniumInstaller-windows-x86_64.exe").open("rb") as handle:
        if handle.read(2) != b"MZ":
            fail("PandemoniumInstaller-windows-x86_64.exe is not a Windows PE file")

    for name in SIGNATURES:
        check_file(dist / name)


def check_sums(dist: Path, version: str) -> None:
    sums_path = check_file(dist / "SHA256SUMS")
    sums: dict[str, str] = {}
    for number, line in enumerate(sums_path.read_text(encoding="utf-8").splitlines(), 1):
        if not line.strip():
            continue
        try:
            digest, name = line.split("  ", 1)
        except ValueError:
            fail(f"SHA256SUMS line {number} is malformed: {line!r}")
        sums[name] = digest

    base_version = version.split("-", 1)[0]
    covered = set(TOP_LEVEL_ASSETS) | {
        f"PandemoniumLoader-{base_version}.zip",
        f"PandemoniumAPI-SDK-{base_version}.zip",
    }
    for name in sorted(covered | set(INSTALLER_ASSETS)):
        if name in SIGNATURES or name == "SHA256SUMS":
            continue
        if name not in sums:
            fail(f"SHA256SUMS does not cover {name}")
        directory = dist / "installer" if name in INSTALLER_ASSETS else dist
        if sums[name] != sha256_file(directory / name):
            fail(f"SHA256SUMS hash for {name} does not match")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dist", default="dist", help="release asset directory")
    parser.add_argument("--tag", required=True, help="release tag, e.g. v1.2.0")
    parser.add_argument(
        "--repo",
        default="FieryWolfLevi/Pandemonium",
        help="GitHub owner/repo used in release.json URLs",
    )
    args = parser.parse_args(argv)

    dist = Path(args.dist)
    try:
        version = check_manifest(dist, args.tag, args.repo)
        check_uploaded_assets(dist, version)
        check_sums(dist, version)
    except CheckError as error:
        print(f"release asset check failed: {error}", file=sys.stderr)
        return 1

    base = f"https://github.com/{args.repo}/releases"
    download = (
        f"{base}/download/{args.tag}"
        if "-" in args.tag
        else f"{base}/latest/download"
    )
    print(f"release assets OK: {args.tag}")
    print(f"  manifest: {download}/release.json")
    for name in INSTALLER_ASSETS:
        print(f"  installer: {download}/{name}")
    if "-" in args.tag:
        print("  prerelease: not served by /releases/latest")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
