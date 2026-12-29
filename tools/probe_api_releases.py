#!/usr/bin/env python3
"""Probe released PandemoniumLoader facades and manifest acceptance offline.

The committed observations in api/tagged-facades.json are what packaged checks use,
so tests stay functional without git metadata.  This tool refreshes them from the
local tagged/commit trees with bounded offline Lua probes and records provenance
(tag or release commit, resolved commit SHA, probe outcome, proven/unknown).

Releases: v1.1.0 through v1.3.3. The v1.3.2 probe uses the pinned release commit.

Usage:
    python3 tools/probe_api_releases.py --root . --update
    python3 tools/probe_api_releases.py --root . --check
"""
from __future__ import annotations

import argparse
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
from pathlib import Path

OUTPUT = Path("api/tagged-facades.json")
RELEASE_COMMIT_132 = "15488e20a38765534f055f48b9d2c01a209f869a4b057e5f9b16e6a90554d4b6"
RELEASES = (
    ("1.1.0", "v1.1.0", "tag"),
    ("1.2.0", "v1.2.0", "tag"),
    ("1.3.0", "v1.3.0", "tag"),
    ("1.3.1", "v1.3.1", "tag"),
    ("1.3.2", RELEASE_COMMIT_132, "release commit"),
    ("1.3.3", "v1.3.3", "tag"),
)
BOUND_SECONDS = 30
BOUND_ADDRESS_SPACE = 2 * 1024 * 1024 * 1024
MANIFEST_CASES = {
    "oldCall": {"format": 1, "id": "OldCall", "name": "Old Call", "version": "1.0.0", "api": "^1.4"},
    "laterAddition": {"format": 1, "id": "NewCall", "name": "New Call", "version": "1.0.0", "api": "^1.5"},
    "newFieldOnly": {"format": 1, "id": "FieldOnly", "name": "Field Only", "version": "1.0.0", "apiVersion": "^1.5"},
    "bothFields": {"format": 1, "id": "Both", "name": "Both", "version": "1.0.0", "api": "^1.4", "apiVersion": "^1.4"},
    "conflictingFields": {"format": 1, "id": "Conflict", "name": "Conflict", "version": "1.0.0", "api": "^1.4", "apiVersion": "^1.5"},
}
MANIFEST_SCRIPT = r'''
local tree, casesPath = arg[1], arg[2]
package.path = tree .. "/loader/PandemoniumLoader/Scripts/?.lua;" .. package.path
local manifest = require("core.manifest")
local semver = require("core.semver")
local apiv = require("core.version")
local json = require("core.json")
local cases = json.decode(assert(io.open(casesPath, "rb")):read("a"))
for name, text in pairs(cases) do
    local mf, err = manifest.parse(text)
    if not mf then
        print("CASE\t" .. name .. "\tfalse\t-\t-\t" .. tostring(err):gsub("[\r\n\t]", " "))
    else
        local range = mf.api or "^1.0"
        local ok = semver.satisfies(apiv, range)
        local reason = ""
        if not ok then reason = string.format("needs mod API %s, loader has %s", range, apiv) end
        print("CASE\t" .. name .. "\t" .. tostring(ok) .. "\t" .. tostring(mf.api or "-") .. "\t" .. tostring(mf.apiVersion or "-") .. "\t" .. reason)
    end
end
'''
REGISTRY_SCRIPT = r'''
local tree, base, loaderVersion = arg[1], arg[2], arg[3]
package.path = tree .. "/loader/PandemoniumLoader/Scripts/?.lua;" .. package.path
local loaderRoot = base .. "/Loader/"
local paths = {
    game_root = base, project = base, loader = loaderRoot,
    scripts = tree .. "/loader/PandemoniumLoader/Scripts/",
    mods = base .. "/Mods/", pak = base .. "/Paks/",
    config = loaderRoot .. "config/", cache = loaderRoot .. "cache/",
    state = loaderRoot .. "config/state.json", offsets = loaderRoot .. "cache/offsets.json",
    fsindex = loaderRoot .. "cache/fsindex.txt", log = loaderRoot .. "PandemoniumLoader.log",
    savebackup = loaderRoot .. "savebackup/", update = loaderRoot .. "update/",
    update_settings = loaderRoot .. "update/update.json",
    update_cache = loaderRoot .. "update/update-cache.json",
    update_status = loaderRoot .. "update/update-status.json",
    update_log = loaderRoot .. "update/update.log",
    update_denylist = loaderRoot .. "update/denylist", install = loaderRoot .. "install.json",
    perf = loaderRoot .. "perf", perf_csv = loaderRoot .. "perf.csv",
    debug = loaderRoot .. "debug", crash = loaderRoot .. "crash/", dump = loaderRoot .. "dump/",
    no_lua = loaderRoot .. "no-lua", no_m3 = loaderRoot .. "no-m3", selftest = loaderRoot .. "selftest",
}
PNDM = { version = loaderVersion, paths = paths }
local log = require("core.log")
local lines = {}
log.sink = function(line) lines[#lines + 1] = line end
local Registry = require("core.registry")
local R = Registry.new({ modsRoot = base .. "/Mods/", pakDir = base .. "/Paks/", paths = paths, steamManifest = false })
R.boot()
for _, id in ipairs({ "OldMod", "NewMod", "DrinkStarter" }) do
    local info = R.get(id)
    print("MOD\t" .. id .. "\t" .. tostring(info and info.state) .. "\t" .. tostring(info and info.error or ""):gsub("[\r\n\t]", " "))
end
for _, line in ipairs(lines) do
    if line:find("OldMod", 1, true) or line:find("NewMod", 1, true) or line:find("DrinkStarter", 1, true) then
        print("MODLOG\t" .. tostring(line):gsub("[\r\n\t]", " "))
    end
end
'''


def run_bounded(command: list[str], *, input_text: str | None = None, timeout: int = BOUND_SECONDS,
                cwd: Path | None = None) -> subprocess.CompletedProcess[str]:
    wrapped = ["prlimit", f"--as={BOUND_ADDRESS_SPACE}", "--", "timeout", str(timeout), *command]
    return subprocess.run(wrapped, input=input_text, text=True, capture_output=True, timeout=timeout + 15, cwd=cwd)


def git(root: Path, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "-C", str(root), *args], text=True, capture_output=True, timeout=60)


def current_snapshot(tree: Path, lua: str) -> dict:
    import re as _re
    import check_api_surface as surface
    probe = tree / "tests/check_api_surface.lua"
    result = run_bounded([lua, str(probe), str(tree)])
    if result.returncode:
        raise RuntimeError("facade probe failed: " + (result.stderr.strip() or result.stdout.strip())[-2000:])
    callables, tables, values = set(), set(), set()
    for line in result.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) != 2 or not surface.PATH_RE.fullmatch(parts[0]):
            raise RuntimeError("unexpected facade probe output: " + line[:200])
        path, kind = parts
        if kind == "callable":
            callables.add(path)
        elif kind == "table":
            tables.add(path)
        else:
            values.add(path)
    stubs = surface.parse_stubs(sorted((tree / "api/types").glob("*.lua")))
    return {
        "callables": sorted(callables),
        "tables": sorted(tables),
        "values": sorted(values),
        "aliases": {name: sorted(map(str, vals)) for name, vals in sorted(stubs["aliases"].items())},
        "enums": sorted(stubs["enums"]),
        "events": sorted(stubs["events"]),
        "handles": surface.collect_handles(stubs),
        "classes": {name: sorted(fields.keys()) for name, fields in sorted(stubs["classes"].items())},
        "deprecated": sorted(stubs["deprecated"]),
    }


def read_version_file(path: Path) -> str:
    return path.read_text(encoding="utf-8").strip() if path.is_file() else ""


def manifest_probe(tree: Path, temp: Path, lua: str) -> dict:
    cases_path = temp / "manifest-cases.json"
    cases_path.write_text(json.dumps({name: json.dumps(value) for name, value in MANIFEST_CASES.items()}),
                          encoding="utf-8")
    result = run_bounded([lua, "-", str(tree), str(cases_path)], input_text=MANIFEST_SCRIPT)
    if result.returncode:
        raise RuntimeError("manifest probe failed: " + (result.stderr.strip() or result.stdout.strip())[-2000:])
    outcomes = {}
    for line in result.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) >= 6 and parts[0] == "CASE":
            name = parts[1]
            outcomes[name] = {"accepted": parts[2] == "true", "api": parts[3],
                              "apiVersion": None if parts[4] == "-" else parts[4],
                              "message": parts[5]}
    return outcomes


def mod_probe(root: Path, tree: Path, temp: Path, lua: str, loader_version: str) -> dict:
    sys.path.insert(0, str(root / "modders-tools/workspace"))
    import create_mod  # noqa: E402
    base = temp / "fixture"
    mods = base / "Mods"
    loader = base / "Loader"
    for folder in ("config", "cache", "savebackup", "update", "crash", "dump", "perf"):
        (loader / folder).mkdir(parents=True, exist_ok=True)
    fixtures = (
        ("OldMod", {"format": 1, "id": "OldMod", "name": "Old Mod", "version": "1.0.0", "api": "^1.4"},
         'Mod.data.set("hello", "world")\nassert(Mod.data.get("hello") == "world")\nMod.log("OldMod used Mod.data")\n'),
        ("NewMod", {"format": 1, "id": "NewMod", "name": "New Mod", "version": "1.0.0", "api": "^1.4"},
         'if type(Mod.addSoul) ~= "function" then error("Mod.addSoul is absent") end\nMod.log("NewMod used Mod.addSoul")\n'),
        ("DrinkStarter", {"format": 1, "id": "DrinkStarter", "name": "Drink Starter", "version": "1.0.0", "api": "^1.4"},
         create_mod.drink_main("Drink Starter", drink_id=2001, effect=False)),
    )
    for mod_id, manifest, main in fixtures:
        folder = mods / mod_id
        folder.mkdir(parents=True, exist_ok=True)
        (folder / "mod.json").write_text(json.dumps(manifest) + "\n", encoding="utf-8")
        (folder / "main.lua").write_text(main, encoding="utf-8")
        if mod_id == "DrinkStarter":
            (folder / "drinks.json").write_text(
                json.dumps({"drinks": [{"id": 2001, "name": "Drink Starter", "alcohol": 5}]}) + "\n",
                encoding="utf-8")
    result = run_bounded([lua, "-", str(tree), str(base), loader_version], input_text=REGISTRY_SCRIPT)
    if result.returncode:
        raise RuntimeError("mod fixture probe failed: " + (result.stderr.strip() or result.stdout.strip())[-2000:])
    marker = str(base)

    def normalize(text: str) -> str:
        text = text.replace(marker, "<fixture>")
        text = re.sub(r"(?:\.\.\.|/)[^\s:]*?fixture", "<fixture>", text)
        return re.sub(r"startup: Lua environment and entry \d+(?:\.\d+)? ms",
                      "startup: Lua environment and entry <ms> ms", text)

    outcomes = {}
    logs = []
    for line in result.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) >= 4 and parts[0] == "MOD":
            outcomes[parts[1]] = {"state": parts[2], "error": normalize(parts[3])}
        elif len(parts) >= 2 and parts[0] == "MODLOG":
            match = re.match(r"^\[([^\]]+)\]\s*(.*)$", parts[1])
            if match:
                logs.append((match.group(1), normalize(parts[1])))
    for name, entry in outcomes.items():
        entry["logs"] = [line for mod_id, line in logs if mod_id == name]
    return outcomes


def probe_release(root: Path, lua: str, version: str, ref: str, kind: str) -> dict:
    resolved = git(root, "rev-parse", f"{ref}^{{commit}}")
    if resolved.returncode:
        return {
            "ref": ref, "kind": kind, "status": "unknown",
            "reason": "git ref/commit not available locally: " + (resolved.stderr.strip() or resolved.stdout.strip()),
            "loaderVersion": None, "apiVersion": None,
        }
    commit = resolved.stdout.strip()
    with tempfile.TemporaryDirectory(prefix="pndm-release-probe-") as tmp:
        temp = Path(tmp)
        tree = temp / "tree"
        tree.mkdir()
        archived = subprocess.run(
            ["git", "-C", str(root), "archive", "--format=tar", commit, "--",
             "loader/PandemoniumLoader/Scripts", "api/types", "VERSION"],
            capture_output=True, timeout=60,
        )
        if archived.returncode:
            reason = archived.stderr.decode("utf-8", "replace").strip() or "git archive failed"
            return {
                "ref": ref, "kind": kind, "commit": commit, "status": "unknown",
                "reason": reason, "loaderVersion": None, "apiVersion": None,
            }
        try:
            with tarfile.open(fileobj=io.BytesIO(archived.stdout), mode="r:") as archive:
                archive.extractall(tree, filter="data")
            (tree / "tests").mkdir(exist_ok=True)
            shutil.copy2(root / "tests/check_api_surface.lua", tree / "tests/check_api_surface.lua")
            snapshot = current_snapshot(tree, lua)
            loader_version = read_version_file(tree / "VERSION")
            version_path = tree / "loader/PandemoniumLoader/Scripts/core/version.lua"
            match = re.fullmatch(r'\s*return\s+"([^"]+)"\s*', version_path.read_text(encoding="utf-8"))
            if not match:
                raise RuntimeError("core/version.lua is not a Lua version string")
            api_version = match.group(1)
            manifest = manifest_probe(tree, temp, lua)
            mods = mod_probe(root, tree, temp, lua, loader_version)
        except (OSError, tarfile.TarError, RuntimeError, subprocess.SubprocessError) as exc:
            return {
                "ref": ref, "kind": kind, "commit": commit, "status": "unknown",
                "reason": str(exc), "loaderVersion": None, "apiVersion": None,
            }
    return {
        "ref": ref, "kind": kind, "commit": commit, "status": "proven",
        "loaderVersion": loader_version, "apiVersion": api_version,
        "snapshot": snapshot, "manifestAcceptance": manifest, "modFixtures": mods,
        "bounds": {"timeout_seconds": BOUND_SECONDS, "address_space_bytes": BOUND_ADDRESS_SPACE},
    }


def build_observations(root: Path, lua: str) -> dict:
    releases = {}
    for version, ref, kind in RELEASES:
        releases[version] = probe_release(root, lua, version, ref, kind)
    return {
        "format": 1,
        "note": ("Offline bounded probes of the public Lua facade (callables, tables, values, aliases, handles) "
                 "and actual manifest/mod-fixture runs per released tree. v1.3.2 uses a pinned release commit. "
                 "status=unknown means the tree could not be probed and is not treated as proven absence."),
        "probe": "tools/probe_api_releases.py",
        "releases": releases,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path(__file__).resolve().parents[1])
    parser.add_argument("--lua", default="lua")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--update", action="store_true", help="Refresh api/tagged-facades.json from local trees")
    group.add_argument("--check", action="store_true", help="Re-probe local trees and compare to committed observations")
    args = parser.parse_args()
    root = args.root.resolve()
    sys.path.insert(0, str(root / "tests"))
    output = root / OUTPUT
    existing = None
    if output.is_file():
        try:
            existing = json.loads(output.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            print(f"cannot read {OUTPUT}: {exc}", file=sys.stderr)
            return 2
    if args.update:
        data = build_observations(root, args.lua)
        output.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        unknown = [version for version, entry in data["releases"].items() if entry.get("status") != "proven"]
        print(f"Wrote {OUTPUT} ({len(data['releases'])} releases; unknown: {', '.join(unknown) or 'none'})")
        return 0
    if not existing:
        print(f"{OUTPUT} is missing", file=sys.stderr)
        return 1
    if not (root / ".git").exists() and not git(root, "rev-parse", "--git-dir").returncode == 0:
        print("Tagged facade probe skipped: no local git metadata; committed observations remain usable.")
        return 0
    data = build_observations(root, args.lua)
    mismatches = []
    for version, entry in existing.get("releases", {}).items():
        fresh = data["releases"].get(version)
        if fresh is None:
            mismatches.append(version + ": missing fresh observation")
        elif fresh.get("status") != "proven":
            mismatches.append(version + ": probe unknown: " + str(fresh.get("reason")))
        elif entry != fresh:
            mismatches.append(version + ": observations changed")
    if mismatches:
        print("Tagged facade probe mismatch:\n  " + "\n  ".join(mismatches), file=sys.stderr)
        return 1
    print(f"Tagged facade probe matches {OUTPUT} for {len(existing.get('releases', {}))} releases.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
