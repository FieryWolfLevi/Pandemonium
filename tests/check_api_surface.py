#!/usr/bin/env python3
"""Audit the live Mod facade against reachable LuaLS types and written references.

Usage: python3 tests/check_api_surface.py [--root REPO] [--lua LUA] [--json]

Inventories runtime functions, non-callable fields/tables, LuaLS types, events,
returned handles, and documented/example/changelog Mod.* references.
"""
from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
NAME = r"[A-Za-z_][A-Za-z_0-9]*"
PATH_RE = re.compile(r"(?<![\w.])Mod(?:\." + NAME + r")+(?![\w.])")
CLASS_RE = re.compile(r"^---@class\s+([\w.]+)(?:\s*:\s*([\w., ]+))?")
ALIAS_RE = re.compile(r"^---@alias\s+([\w.]+)(?:\s+(.+))?")
ENUM_RE = re.compile(r"^---@enum\s+([\w.]+)")
FIELD_RE = re.compile(r"^---@field\s+(?:public\s+|private\s+|protected\s+)?(" + NAME + r")\??\s+(.+)")
LOCAL_RE = re.compile(r"^local\s+(" + NAME + r")\s*=\s*\{")
METHOD_RE = re.compile(r"^function\s+(" + NAME + r")[.:](" + NAME + r")\s*\(")
EVENT_STR_RE = re.compile(r'"([A-Za-z_][A-Za-z0-9_.:-]*)"')


def parse_stubs(files):
    classes, parents, callable_classes, globals_ = {}, {}, set(), set()
    aliases, enums = {}, set()
    events = set()
    deprecated = set()
    event_fields = []
    current_alias = None
    for path in files:
        current, pending = None, None
        locals_ = {}
        deprecate_next = False
        for line in path.read_text(encoding="utf-8").splitlines():
            match = CLASS_RE.match(line)
            if match:
                current = pending = match.group(1)
                current_alias = None
                deprecate_next = False
                classes.setdefault(current, {})
                if match.group(2):
                    parents.setdefault(current, set()).update(x.strip() for x in match.group(2).split(","))
                continue
            match = ALIAS_RE.match(line)
            if match:
                current = None
                current_alias = match.group(1)
                aliases.setdefault(current_alias, [])
                if match.group(2):
                    aliases[current_alias].append(match.group(2).strip())
                continue
            match = ENUM_RE.match(line)
            if match:
                current = None
                current_alias = None
                enums.add(match.group(1))
                continue
            if current_alias and line.startswith("---|"):
                val = line[4:].strip()
                aliases[current_alias].append(val)
                if "Event" in current_alias and val.startswith('"'):
                    # Event-name aliases are quoted alternatives.  Handler
                    # signatures (fun(...) event) are not event-name lists and
                    # may contain quoted parameter types.
                    match_event = EVENT_STR_RE.match(val)
                    if match_event:
                        events.add(match_event.group(1))
                continue
            if not line.startswith("---"):
                current_alias = None
            match = FIELD_RE.match(line)
            if match and current:
                field_name, field_type = match.groups()
                classes[current].setdefault(field_name, []).append(field_type)
                event_param = re.search(
                    r"fun\(\s*event:\s*((?:\"[A-Za-z_][A-Za-z0-9_.:-]*\"(?:\s*\|\s*)?)+)",
                    field_type,
                )
                if event_param:
                    for event_name in EVENT_STR_RE.findall(event_param.group(1)):
                        if event_name != "*":
                            events.add(event_name)
                event_spec = re.search(r"fun\(\s*event:\s*([^,)]+)", field_type)
                if event_spec:
                    event_fields.append((current, field_name, event_spec.group(1).strip()))
                continue
            if line.startswith("---@deprecated"):
                deprecate_next = True
            if (line.startswith("---@overload") or line.startswith("---@operator call:")) and current:
                callable_classes.add(current)
            match = LOCAL_RE.match(line)
            if match and pending:
                locals_[match.group(1)] = pending
                pending = None
            match = METHOD_RE.match(line)
            if match:
                owner, method = match.groups()
                if owner == "Mod":
                    globals_.add("Mod." + method)
                    if deprecate_next:
                        deprecated.add("Mod." + method)
                elif owner in locals_:
                    classes[locals_[owner]].setdefault(method, []).append("fun()")
                    if deprecate_next:
                        deprecated.add(locals_[owner] + "." + method)
                deprecate_next = False
            if line and not line.startswith("---") and not LOCAL_RE.match(line):
                current = None
    return {
        "classes": classes,
        "parents": parents,
        "callable_classes": callable_classes,
        "globals": globals_,
        "aliases": aliases,
        "enums": enums,
        "events": events,
        "event_fields": event_fields,
        "deprecated": deprecated,
    }


EVENT_CLASS_RECEIVERS = {
    "Pndm.Game": "Mod.game",
    "Pndm.GameFamRules": "Mod.game.famRules",
    "Pndm.Dialogue": "Mod.dialogue",
    "Pndm.Net": "Mod.net",
    "Pndm.World": "Mod.world",
    "Pndm.Effects": "Mod.effects",
    "Pndm.Endings": "Mod.endings",
    "Pndm.GameSouls": "Mod.game.souls",
}


def _alias_events(alias_name, aliases):
    result = set()
    for value in aliases.get(alias_name, ()):
        if not value:
            continue
        match = re.match(r'"([A-Za-z_][A-Za-z0-9_.:-]*)"', value.strip())
        if match:
            result.add(match.group(1))
    return result


def _resolve_event_spec(spec, aliases):
    result = set()
    for quoted in EVENT_STR_RE.findall(spec):
        if quoted != "*":
            result.add(quoted)
    for alias in re.findall(r"Pndm\.[A-Za-z_][A-Za-z0-9_]*Event[A-Za-z0-9_]*", spec):
        result.update(_alias_events(alias, aliases))
    return result


def event_receiver_obligations(stubs):
    """Derive (declaring receiver api, event) obligations from LuaLS declarations.

    The 42 distinct event names are a legacy inventory summary; a receiver only
    owns the events declared for its class or forwarded from Mod.game by its
    public facade.  Wildcards are not event obligations.
    """
    aliases = stubs.get("aliases", {})
    declared = {}
    for cls, _field, spec in stubs.get("event_fields", ()):
        receiver = EVENT_CLASS_RECEIVERS.get(cls)
        if not receiver:
            continue
        declared.setdefault(receiver, set()).update(_resolve_event_spec(spec, aliases))
    obligations = {}
    for receiver, names in declared.items():
        obligations[receiver] = set(names)
    # Mod.game.famRules.on forwards non-rule event names to Mod.game.on, so its
    # facade accepts every Mod.game event in addition to its own declarations.
    if "Mod.game.famRules" in obligations:
        obligations["Mod.game.famRules"].update(declared.get("Mod.game", set()))
    # The lifecycle module is internal rather than a public Mod facade; its
    # Pndm.LifecycleEvent alias is the declaration used for event ownership.
    lifecycle = _alias_events("Pndm.LifecycleEvent", aliases)
    if lifecycle:
        obligations["api.lifecycle"] = lifecycle
    # Effects accepts "*" as a wildcard subscription; it is not an event name.
    if "Mod.effects" in obligations:
        obligations["Mod.effects"].discard("*")
    return {receiver: sorted(names) for receiver, names in sorted(obligations.items()) if names}


def stub_has(path, stubs):
    classes = stubs["classes"]
    parents = stubs["parents"]
    callable_classes = stubs["callable_classes"]
    globals_ = stubs["globals"]
    if path in globals_:
        return True
    parts = path.split(".")[1:]
    candidates = {"Pndm.Mod"}
    for index, name in enumerate(parts):
        expanded, pending = set(), list(candidates)
        while pending:
            item = pending.pop()
            if item not in expanded:
                expanded.add(item)
                pending.extend(parents.get(item, ()))
        types = [t for owner in expanded for t in classes.get(owner, {}).get(name, [])]
        if not types:
            return False
        final = index == len(parts) - 1
        if final and any(re.match(r"fun\s*\(", t) for t in types):
            return True
        candidates = set()
        for kind in types:
            token = kind.split(None, 1)[0]
            candidates.update(re.findall(r"Pndm\.[A-Za-z_][\w.]*", token))
        if final:
            return bool(candidates & callable_classes)
    return False


def explicit_paths(text):
    return set(PATH_RE.findall(text))


def collect_handles(stubs):
    handles = {}
    for cls_name, fields in sorted(stubs["classes"].items()):
        if "Handle" in cls_name:
            handles[cls_name] = sorted(fields.keys())
    return handles


def audit(root, lua):
    probe = root / "tests/check_api_surface.lua"
    result = subprocess.run([lua, str(probe), str(root)], capture_output=True, text=True, check=False)
    if result.returncode:
        raise RuntimeError("runtime probe failed:\n" + result.stderr.strip())
    runtime_callable = set()
    runtime_tables = set()
    runtime_values = set()
    for line in result.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) != 2 or not PATH_RE.fullmatch(parts[0]):
            raise RuntimeError("unexpected runtime probe output: " + line)
        path, kind = parts
        if kind == "callable":
            runtime_callable.add(path)
        elif kind == "table":
            runtime_tables.add(path)
        else:
            runtime_values.add(path)
    if not runtime_callable:
        raise RuntimeError("runtime probe found no callable APIs")

    stubs = parse_stubs(sorted((root / "api/types").glob("*.lua")))
    docs = [root / "docs/MODDING.md", *sorted((root / "docs/api").glob("*.md"))]
    if not docs[0].is_file() or len(docs) == 1:
        raise RuntimeError("reference documentation is missing")
    references = explicit_paths("\n".join(p.read_text(encoding="utf-8") for p in docs))

    example_files = sorted((root / "examples").glob("*/main.lua"))
    example_refs = explicit_paths("\n".join(p.read_text(encoding="utf-8") for p in example_files))
    changelog = root / "CHANGELOG.md"
    changelog_refs = explicit_paths(changelog.read_text(encoding="utf-8")) if changelog.is_file() else set()

    missing = {"LuaLS": [], "reference": []}
    for path in sorted(runtime_callable):
        if not stub_has(path, stubs):
            missing["LuaLS"].append(path)
        if path not in references:
            missing["reference"].append(path)

    snapshot = {
        "callables": sorted(runtime_callable),
        "tables": sorted(runtime_tables),
        "values": sorted(runtime_values),
        "aliases": {name: sorted(map(str, values)) for name, values in sorted(stubs["aliases"].items())},
        "enums": sorted(stubs["enums"]),
        "events": sorted(stubs["events"]),
        "handles": collect_handles(stubs),
        "classes": {name: sorted(fields.keys()) for name, fields in sorted(stubs["classes"].items())},
        "deprecated": sorted(stubs["deprecated"]),
    }
    inventory = {
        "runtime_callable": sorted(runtime_callable),
        "runtime_tables": sorted(runtime_tables),
        "runtime_values": sorted(runtime_values),
        "types": {
            "classes": sorted(stubs["classes"].keys()),
            "aliases": sorted(stubs["aliases"].keys()),
            "enums": sorted(stubs["enums"]),
        },
        "events": sorted(stubs["events"]),
        "event_obligations": event_receiver_obligations(stubs),
        "handles": collect_handles(stubs),
        "deprecated": sorted(stubs["deprecated"]),
        "snapshot": snapshot,
        "references": {
            "docs_count": len(references),
            "examples_count": len(example_refs),
            "changelog_count": len(changelog_refs),
        },
        "missing": missing,
    }
    return inventory


SEMVER_RE = re.compile(r"^(\d+)\.(\d+)\.(\d+)$")
SNAPSHOT_LISTS = ("callables", "tables", "values", "enums", "events", "deprecated")
SNAPSHOT_MAPS = ("aliases", "handles", "classes")


def parse_semver(text):
    match = SEMVER_RE.fullmatch(str(text or ""))
    if not match:
        raise ValueError(f"invalid API version '{text}'")
    return tuple(int(part) for part in match.groups())


def snapshot_entries(snapshot):
    """Flatten a snapshot into comparable kind:name entries (aliases/handles/classes expand)."""
    entries = set()
    for key in SNAPSHOT_LISTS:
        for value in snapshot.get(key, []):
            entries.add(f"{key}:{value}")
    for alias, values in snapshot.get("aliases", {}).items():
        entries.add(f"aliases:{alias}")
        for value in values:
            entries.add(f"aliases:{alias}={value}")
    for group in ("handles", "classes"):
        for name, members in snapshot.get(group, {}).items():
            entries.add(f"{group}:{name}")
            for member in members:
                entries.add(f"{group}:{name}.{member}")
    return entries


def diff_snapshots(baseline, current):
    before = snapshot_entries(baseline)
    after = snapshot_entries(current)
    additions = sorted(after - before)
    breaking = sorted(before - after)
    return {"additions": additions, "breaking": breaking}


def release_verdict(baseline, candidate_api, snapshot, loader_version=None):
    """Compare candidate snapshot/API version to the last released baseline.

    Rules are independent of loader patch numbers: additions need a minor (or major) API bump,
    breaking changes need a major API bump, and no surface changes keep the API version unchanged.
    """
    base_api = str(baseline.get("apiVersion", ""))
    base_version = parse_semver(base_api)
    candidate = parse_semver(candidate_api)
    base_loader = str(baseline.get("loaderVersion", "unknown"))
    loader = f"loader {loader_version}" if loader_version else "candidate loader"
    diff = diff_snapshots(baseline.get("snapshot", {}), snapshot)
    additions, breaking = diff["additions"], diff["breaking"]
    example = lambda items: ", ".join(items[:3]) + ("..." if len(items) > 3 else "")
    if breaking:
        if candidate[0] <= base_version[0]:
            return False, (
                f"breaking API changes require a new major API version: candidate {candidate_api}, "
                f"last released {base_api} ({base_loader}); breaking: {example(breaking)}; "
                f"additions: {len(additions)}"
            )
        return True, (
            f"API compatibility OK: {len(breaking)} breaking change(s) and {len(additions)} addition(s); "
            f"candidate API {candidate_api} is a valid major bump from {base_api} ({base_loader}; {loader})"
        )
    if additions:
        if candidate < base_version:
            return False, (
                f"candidate API {candidate_api} is older than last released {base_api} ({base_loader})"
            )
        if candidate[0] == base_version[0] and candidate[1] <= base_version[1]:
            return False, (
                f"API additions require a new minor API version: candidate {candidate_api}, "
                f"last released {base_api} ({base_loader}); additions: {example(additions)}"
            )
        return True, (
            f"API compatibility OK: {len(additions)} addition(s) and 0 breaking changes; "
            f"candidate API {candidate_api} is a valid minor bump from {base_api} ({base_loader}; {loader})"
        )
    if candidate != base_version:
        return False, (
            f"API version changed without API surface changes: candidate {candidate_api}, "
            f"last released {base_api} ({base_loader})"
        )
    return True, (
        f"API compatibility OK: no API surface changes; candidate API {candidate_api} matches "
        f"last released {base_api} ({base_loader}; {loader})"
    )


def release_fixture_checks():
    """Exact unchanged/additive/breaking fixtures for the release version rules."""
    base_snapshot = {
        "callables": ["Mod.old"],
        "tables": ["Mod.oldTable"],
        "values": ["Mod.oldValue"],
        "aliases": {"Pndm.OldAlias": ['"a"']},
        "enums": ["Pndm.OldEnum"],
        "events": ["oldEvent"],
        "handles": {"Pndm.OldHandle": ["isActive", "restore"]},
        "classes": {"Pndm.Mod": ["old"]},
        "deprecated": ["Mod.oldName"],
    }
    baseline = {"loaderVersion": "1.3.2", "apiVersion": "1.4.0", "snapshot": base_snapshot}
    checks = 0

    def expect(condition, message):
        nonlocal checks
        checks += 1
        if not condition:
            raise AssertionError(message)

    def variant(**changes):
        copy = {key: (value.copy() if isinstance(value, (list, dict)) else value)
                for key, value in base_snapshot.items()}
        copy.update(changes)
        return copy

    ok, message = release_verdict(baseline, "1.4.0", base_snapshot, "1.3.2")
    expect(ok and "no API surface changes" in message and "1.4.0" in message and "1.3.2" in message,
           "unchanged fixture must pass with exact versions: " + message)
    ok, message = release_verdict(baseline, "1.4.1", base_snapshot, "1.3.3")
    expect(not ok and "changed without API surface changes" in message and "1.4.1" in message
           and "1.4.0" in message, "patch-only bump must fail: " + message)

    additive = variant(callables=["Mod.old", "Mod.newCall"], handles={"Pndm.OldHandle": ["isActive", "restore", "stop"]},
                       aliases={"Pndm.OldAlias": ['"a"', '"b"']}, deprecated=["Mod.oldName", "Mod.newName"])
    ok, message = release_verdict(baseline, "1.5.0", additive, "1.3.3")
    expect(ok and "4 addition(s)" in message and "1.5.0" in message and "valid minor bump" in message
           and "loader 1.3.3" in message,
           "additive fixture must pass with minor bump independent of loader patch: " + message)
    ok, message = release_verdict(baseline, "1.4.1", additive, "1.3.3")
    expect(not ok and "additions require a new minor API version" in message and "1.4.1" in message
           and "1.4.0" in message, "additions with patch bump must fail: " + message)

    breaking = variant(callables=[], aliases={"Pndm.OldAlias": []}, handles={"Pndm.OldHandle": ["isActive"]},
                       deprecated=[], classes={"Pndm.Mod": []})
    ok, message = release_verdict(baseline, "2.0.0", breaking, "1.3.3")
    expect(ok and "breaking change(s)" in message and "2.0.0" in message and "valid major bump" in message
           and "loader 1.3.3" in message,
           "breaking fixture must pass with major bump: " + message)
    ok, message = release_verdict(baseline, "1.5.0", breaking, "1.3.3")
    expect(not ok and "breaking API changes require a new major API version" in message
           and "1.5.0" in message and "1.4.0" in message, "breaking with minor bump must fail: " + message)
    return checks


def check_inventory(root, inventory):
    """Validate api/inventory.json, generated docs/catalog, feature metadata and release baseline."""
    tools = root / "tools"
    if str(tools) not in sys.path:
        sys.path.insert(0, str(tools))
    import render_api_inventory as render  # noqa: E402
    render.check(root)
    data = render.load_inventory(root)
    problems = render.validate_inventory(data)
    runtime_surface = set(inventory["runtime_callable"]) | set(inventory["runtime_tables"]) | set(inventory["runtime_values"])
    entries = data.get("apis", [])
    for entry in entries:
        api = entry["api"]
        if not any(path == api or path.startswith(api + ".") for path in runtime_surface):
            problems.append(f"apis entry {api} does not match any runtime callable/table/value")
    for path in sorted(runtime_surface):
        if not any(path == entry["api"] or path.startswith(entry["api"] + ".") for entry in entries):
            problems.append(f"runtime API {path} is missing from api/inventory.json apis")
    version_path = root / "loader/PandemoniumLoader/Scripts/core/version.lua"
    match = re.fullmatch(r'\s*return\s+"([^"]+)"\s*', version_path.read_text(encoding="utf-8"))
    if not match:
        problems.append("core/version.lua is not a Lua version string")
        candidate_api = ""
    else:
        candidate_api = match.group(1)
    baseline_path = root / "api/released.json"
    baseline = None
    if baseline_path.is_file():
        try:
            baseline = json.loads(baseline_path.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            problems.append(f"api/released.json: {exc}")
    else:
        problems.append("api/released.json is missing")
    if baseline is not None:
        base_snapshot = baseline.get("snapshot", {})
        if not isinstance(base_snapshot, dict):
            problems.append("api/released.json snapshot must be an object")
            base_snapshot = {}
        base_surface = (set(base_snapshot.get("callables", [])) | set(base_snapshot.get("tables", []))
                        | set(base_snapshot.get("values", [])))
        for path in sorted(runtime_surface - base_surface):
            if path not in data["features"]:
                problems.append(f"new runtime API {path} has no api/inventory.json feature metadata")
        loader_path = root / "VERSION"
        loader_version = loader_path.read_text(encoding="utf-8").strip() if loader_path.is_file() else None
        try:
            ok, message = release_verdict(baseline, candidate_api, inventory["snapshot"], loader_version)
        except ValueError as exc:
            problems.append(str(exc))
            ok, message = False, ""
        if not ok:
            problems.append(message)
        else:
            print(message)
    stubs = parse_stubs(sorted((root / "api/types").glob("*.lua")))
    ui_fields = stubs["classes"].get("Pndm.UI", {})
    confirm = ui_fields.get("confirmSpend", [])
    spend = ui_fields.get("spendPrompt", [])
    returns = "): boolean, Pndm.UIMessage|string|nil"
    if (not confirm or not spend or not all(returns in item for item in confirm + spend)):
        problems.append(
            "LuaLS annotations for Mod.ui.confirmSpend/spendPrompt must agree and include "
            "boolean, Pndm.UIMessage|string|nil"
        )
    fixtures = release_fixture_checks()
    tagged_path = root / "api/tagged-facades.json"
    alias_count = len(data.get("aliases", {}))
    if not tagged_path.is_file():
        problems.append("api/tagged-facades.json is missing")
    else:
        try:
            tagged = json.loads(tagged_path.read_text(encoding="utf-8"))
            releases = tagged.get("releases", {})
            if not isinstance(releases, dict) or not releases:
                raise ValueError("tagged-facades.json has no releases")
            order = sorted(releases, key=parse_semver)
            proven = [v for v in order if releases[v].get("status") == "proven"]
            unknown = [v for v in order if v not in proven]
            if not proven:
                problems.append("api/tagged-facades.json has no proven release observations")
            latest = "1.3.3"
            if latest not in releases or releases[latest].get("status") != "proven":
                problems.append("api/tagged-facades.json is missing proven v1.3.3 release observations")
            else:
                rel133 = releases[latest]
                if baseline is not None:
                    if (baseline.get("loaderVersion") != rel133.get("loaderVersion")
                            or baseline.get("apiVersion") != rel133.get("apiVersion")):
                        problems.append("api/released.json versions disagree with proven 1.3.3 release observations")
                    if baseline.get("snapshot") != rel133.get("snapshot"):
                        problems.append("api/released.json snapshot disagrees with proven 1.3.3 release observations")
                if idx := rel133.get("manifestAcceptance", {}).get("laterAddition"):
                    if idx.get("message") != "needs mod API ^1.5, loader has 1.4.0":
                        problems.append("v1.3.3 later-addition message changed")
                if not rel133.get("modFixtures", {}).get("NewMod"):
                    problems.append("v1.3.3 mod fixture observations are missing")

            current_snapshot = inventory["snapshot"]
            surface = (set(inventory["runtime_callable"]) | set(inventory["runtime_tables"])
                       | set(inventory["runtime_values"]))

            def in_snapshot(snapshot, path):
                return (path in snapshot.get("callables", []) or path in snapshot.get("tables", [])
                        or path in snapshot.get("values", []))

            def earliest(matches, label):
                for version in proven:
                    snapshot = releases[version].get("snapshot", {})
                    if matches(snapshot):
                        return version, releases[version].get("apiVersion", "")
                if unknown:
                    problems.append(f"cannot prove minimum for {label}: unknown release observations {unknown}")
                return None, None

            feature_meta = data["features"]
            for path in sorted(surface):
                if path not in feature_meta:
                    problems.append(f"runtime API {path} is missing from inventory features")
            for path, meta in sorted(feature_meta.items()):
                if path not in surface:
                    problems.append(f"feature {path} is not in the current runtime surface")
                found, found_api = earliest(lambda snap, p=path: in_snapshot(snap, p), f"feature {path}")
                expected_loader = found or "1.4.0"
                expected_api = found_api or candidate_api
                if meta.get("minimumLoader") != expected_loader:
                    problems.append(f"feature {path} minimumLoader must be {expected_loader} (got {meta.get('minimumLoader')})")
                if meta.get("minimumApi") != expected_api:
                    problems.append(f"feature {path} minimumApi must be {expected_api} (got {meta.get('minimumApi')})")

            for entry in entries:
                api = entry.get("api", "")
                matched = [path for path in surface if path == api or path.startswith(api + ".")]
                if not matched:
                    problems.append(f"apis entry {api} does not match any runtime callable/table/value")
                    continue
                found, found_api = earliest(
                    lambda snap, paths=matched: any(in_snapshot(snap, p) for p in paths), f"API row {api}")
                expected_loader = found or "1.4.0"
                expected_api = found_api or candidate_api
                if entry.get("minimumLoader") != expected_loader:
                    problems.append(f"API row {api} minimumLoader must be {expected_loader} (got {entry.get('minimumLoader')})")
                if entry.get("minimumApi") != expected_api:
                    problems.append(f"API row {api} minimumApi must be {expected_api} (got {entry.get('minimumApi')})")

            alias_meta = data.get("aliases", {})
            current_aliases = current_snapshot.get("aliases", {})
            for name in sorted(current_aliases):
                if name not in alias_meta:
                    problems.append(f"current alias {name} is missing from inventory aliases")
                    continue
                meta = alias_meta[name]
                found, found_api = earliest(
                    lambda snap, n=name: n in snap.get("aliases", {}), f"alias {name}")
                expected_loader = found or "1.4.0"
                expected_api = found_api or candidate_api
                if meta.get("minimumLoader") != expected_loader:
                    problems.append(f"alias {name} minimumLoader must be {expected_loader} (got {meta.get('minimumLoader')})")
                if meta.get("minimumApi") != expected_api:
                    problems.append(f"alias {name} minimumApi must be {expected_api} (got {meta.get('minimumApi')})")
                if sorted(meta.get("values", [])) != sorted(map(str, current_aliases[name])):
                    problems.append(f"alias {name} values disagree with current LuaLS annotations")
            for name in sorted(alias_meta):
                if name not in current_aliases:
                    problems.append(f"inventory alias {name} is not a current LuaLS alias")
            for name, entry in sorted(data.get("starters", {}).items()):
                needed = []
                for feature in entry.get("features", []):
                    minimum = feature_meta.get(feature, {}).get("minimumLoader", "")
                    if not minimum:
                        problems.append(f"starter {name}: feature {feature} has no minimum loader")
                    else:
                        needed.append(minimum)
                unreleased = [minimum for minimum in needed if minimum.startswith("unreleased")]
                if unreleased:
                    expected_loader = unreleased[0]
                else:
                    expected_loader = max(["1.1.0", *map(str, needed)], key=parse_semver)
                if entry.get("minimumLoader") != expected_loader:
                    problems.append(
                        f"starter {name} minimumLoader must be {expected_loader} (got {entry.get('minimumLoader')})"
                    )

            # Actual tagged manifest acceptance and old/new mod fixture outcomes.
            legacy = {"1.1.0", "1.2.0"}
            for version in proven:
                entry = releases[version]
                loader_version = entry.get("loaderVersion", "")
                api_version = entry.get("apiVersion", "")
                if not loader_version or not api_version:
                    problems.append(f"release {version}: missing loader/API version")
                    continue
                manifest = entry.get("manifestAcceptance", {})
                expected_cases = {
                    "oldCall": (True, ""),
                    "laterAddition": (False, "needs mod API ^1.5, loader has 1.4.0"),
                    "newFieldOnly": ((True, "") if version in legacy
                                     else (False, "needs mod API ^1.5, loader has 1.4.0")),
                    "bothFields": (True, ""),
                    "conflictingFields": ((True, "") if version in legacy
                                          else (False, "'api' and 'apiVersion' cannot disagree")),
                }
                for case, (accepted, message) in expected_cases.items():
                    observed = manifest.get(case, {})
                    if observed.get("accepted") is not accepted or observed.get("message", "") != message:
                        problems.append(
                            f"release {version} manifest case {case} must be accepted={accepted} "
                            f"message={message!r} (got {observed.get('accepted')} / {observed.get('message')!r})")
                mods = entry.get("modFixtures", {})
                old_mod = mods.get("OldMod", {})
                if old_mod.get("state") != "loaded" or "OldMod used Mod.data" not in " ".join(old_mod.get("logs", [])):
                    problems.append(f"release {version} OldMod fixture must load and use Mod.data")
                new_mod = mods.get("NewMod", {})
                if version in legacy:
                    if new_mod.get("state") != "error" or "Mod.addSoul is absent" not in new_mod.get("error", ""):
                        problems.append(f"release {version} NewMod fixture must fail with absent Mod.addSoul")
                elif new_mod.get("state") != "loaded" or "NewMod used Mod.addSoul" not in " ".join(new_mod.get("logs", [])):
                    problems.append(f"release {version} NewMod fixture must load and use Mod.addSoul")
                drink = mods.get("DrinkStarter", {})
                if drink.get("state") != "loaded":
                    problems.append(f"release {version} DrinkStarter fixture must load cleanly")
                logs = " ".join(drink.get("logs", []))
                if version in legacy:
                    expected_message = (
                        "Mod.addDrink needs PandemoniumLoader 1.3.0 or newer (Mod API ^1.4); "
                        f"this loader is {loader_version}. Update PandemoniumLoader: "
                        "https://github.com/FieryWolfLevi/Pandemonium/releases")
                    if expected_message not in logs:
                        problems.append(f"release {version} DrinkStarter fixture is missing upgrade message")
                elif "Mod.addDrink needs PandemoniumLoader" in logs or "Mod.battle.modifyGlass needs" in logs:
                    problems.append(f"release {version} DrinkStarter fixture must not log an upgrade guard error")

            # Current manifest acceptance for the old call, later addition, field-only and conflicting manifests.
            script = r'''
local root = arg[1]
package.path = root .. "/loader/PandemoniumLoader/Scripts/?.lua;" .. package.path
local manifest = require("core.manifest")
local semver = require("core.semver")
local apiv = require("core.version")
local function accepted(json)
    local mf, err = manifest.parse(json)
    if not mf then return false, err end
    local ok = semver.satisfies(apiv, mf.api or "^1.0")
    if not ok then return false, "needs mod API " .. (mf.api or "^1.0") .. ", loader has " .. apiv end
    return true, ""
end
local old, oldErr = accepted('{"format":1,"id":"OldCall","name":"Old Call","version":"1.0.0","api":"^1.4"}')
local later, laterErr = accepted('{"format":1,"id":"NewCall","name":"New Call","version":"1.0.0","api":"^1.5"}')
local fieldOnly, fieldErr = accepted('{"format":1,"id":"FieldOnly","name":"Field Only","version":"1.0.0","apiVersion":"^1.5"}')
local conflict, conflictErr = accepted('{"format":1,"id":"Conflict","name":"Conflict","version":"1.0.0","api":"^1.4","apiVersion":"^1.5"}')
print(apiv, old, later, fieldOnly, conflict, (conflictErr:gsub("[\r\n\t]", " ")))
if not (old and later and fieldOnly and not conflict and conflictErr:find("disagree", 1, true)) then os.exit(1) end
'''
            result = subprocess.run(["lua", "-", str(root)], input=script, text=True,
                                    capture_output=True, timeout=30)
            if result.returncode:
                problems.append("current manifest acceptance failed for old/new/field-only/conflicting fixtures: "
                                + (result.stderr or result.stdout).strip())
            else:
                parts = result.stdout.strip().split()
                if (len(parts) < 5 or parts[0] != candidate_api
                        or parts[1:5] != ["true", "true", "true", "false"]):
                    problems.append("current manifest acceptance output disagrees: " + result.stdout.strip())
        except (OSError, ValueError, json.JSONDecodeError, subprocess.SubprocessError) as exc:
            problems.append(f"tagged facade comparison failed: {exc}")
    if problems:
        raise RuntimeError("; ".join(problems))
    print(f"API inventory/release check passed ({len(entries)} API rows, {alias_count} aliases, "
          f"{len(data['features'])} features, {len(data['starters'])} starters, "
          f"{fixtures} release fixtures, tagged provenance verified).")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=ROOT)
    parser.add_argument("--lua", default="lua")
    parser.add_argument("--json", action="store_true", help="Print full inventory as JSON")
    parser.add_argument("--update-baseline", action="store_true",
                        help="Write api/released.json from the current surface and API version (release step)")
    args = parser.parse_args()
    try:
        inventory = audit(args.root.resolve(), args.lua)
    except (OSError, RuntimeError) as err:
        print(f"API surface audit failed: {err}", file=sys.stderr)
        return 2
    if args.json:
        print(json.dumps(inventory, indent=2))
    else:
        try:
            if args.update_baseline:
                version_path = args.root.resolve() / "loader/PandemoniumLoader/Scripts/core/version.lua"
                match = re.fullmatch(r'\s*return\s+"([^"]+)"\s*', version_path.read_text(encoding="utf-8"))
                if not match:
                    raise RuntimeError("core/version.lua is not a Lua version string")
                loader_path = args.root.resolve() / "VERSION"
                baseline = {
                    "loaderVersion": loader_path.read_text(encoding="utf-8").strip() if loader_path.is_file() else "",
                    "apiVersion": match.group(1),
                    "snapshot": inventory["snapshot"],
                }
                (args.root.resolve() / "api/released.json").write_text(
                    json.dumps(baseline, indent=2, sort_keys=True) + "\n", encoding="utf-8"
                )
                print("Wrote api/released.json")
            check_inventory(args.root.resolve(), inventory)
        except (OSError, RuntimeError, ValueError) as err:
            print(f"API inventory/release check failed: {err}", file=sys.stderr)
            return 1
        print(f"Runtime callable paths: {len(inventory['runtime_callable'])}")
        print(f"Runtime non-callable tables: {len(inventory['runtime_tables'])}")
        print(f"Runtime scalar/other fields: {len(inventory['runtime_values'])}")
        print(
            "LuaLS types: "
            f"{len(inventory['types']['classes'])} classes, "
            f"{len(inventory['types']['aliases'])} aliases, "
            f"{len(inventory['types']['enums'])} enums"
        )
        print(f"Events: {len(inventory['events'])}")
        obligations = inventory.get("event_obligations", {})
        print(f"Event receiver obligations: {sum(len(events) for events in obligations.values())}")
        print(f"Returned handles: {len(inventory['handles'])}")
        print(
            "References: "
            f"{inventory['references']['docs_count']} in docs, "
            f"{inventory['references']['examples_count']} in examples, "
            f"{inventory['references']['changelog_count']} in CHANGELOG.md"
        )
        for label, paths in inventory["missing"].items():
            print(f"\nMissing {label} evidence: {len(paths)}")
            for path in paths:
                print(f"  {path}")
    coverage_missing = False
    if not args.json:
        try:
            import check_api_coverage
            coverage = check_api_coverage.audit_coverage(args.root.resolve(), args.lua, inventory)
            summary = coverage["summary"]
            print(
                f"API coverage: {summary['complete']}/{summary['items']} fully covered "
                f"(LuaLS {summary['items'] - summary['missing']['luals']}, "
                f"reference {summary['items'] - summary['missing']['reference']}, "
                f"snippet {summary['items'] - summary['missing']['snippet']}, "
                f"unit-test {summary['items'] - summary['missing']['unit_test']})"
            )
            coverage_missing = (any(summary["missing"].values())
                                or bool(summary["event_obligations"]["missing"]))
        except (OSError, RuntimeError, ImportError) as err:
            print(f"API coverage audit failed: {err}", file=sys.stderr)
            coverage_missing = True
    return 1 if any(inventory["missing"].values()) or coverage_missing else 0


if __name__ == "__main__":
    sys.exit(main())
