#!/usr/bin/env python3
# SPDX-License-Identifier: LGPL-3.0-or-later
"""Generate tools/release/THIRD-PARTY-LICENSES.md from the Cargo lock files.

Lists every third-party crate that is compiled into a shipped binary (normal dependencies only; build scripts, proc
macros' own build-time deps and dev-dependencies are not shipped) and includes the licence and notice files each crate
publishes. Needs the crates' sources in the local Cargo registry (any `cargo build`/`cargo test` fetches them).

    python3 tools/third_party.py           # rewrite the file
    python3 tools/third_party.py --check   # exit 1 if the file is out of date
"""
import json
import os
import re
import subprocess
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "tools", "release", "THIRD-PARTY-LICENSES.md")

# (workspace dir, shipped root packages, targets they are built for, what ships)
SHIPPED = [
    ("native", ["pndm-proxy", "pndm-loader"], ["x86_64-pc-windows-gnu"], "version.dll, PandemoniumLoader.dll"),
    ("installer", ["pandemonium-installer"], ["x86_64-pc-windows-gnu", "x86_64-unknown-linux-gnu"],
     "PandemoniumInstaller (Windows, Linux)"),
]

# build-time crates whose C sources are compiled into the binary (not reached through normal dependencies)
VENDORED_BUILD = {"lua-src"}

LICENSE_FILE = re.compile(r"^(licen[cs]e|copying|notice|copyright|authors)([-._].*)?$", re.I)
# bundled assets (fonts) keep their licences in a subfolder
SUBDIR_NOTICES = re.compile(r"(licen[cs]e|ofl|ufl).*\.txt$|^[^.]+\.txt$", re.I)
NOTICE_SUBDIRS = ("fonts", "licenses", "LICENSES")
# standard texts used for crates that publish no licence file, taken from crates that ship exactly that licence
STANDARD_SOURCES = {
    "MIT": None,  # template below, with the crate's authors as copyright holders
    "Apache-2.0": ("LICENSE-APACHE", "Apache License"),
    "MPL-2.0": ("tools/release/licenses/MPL-2.0.txt", "Mozilla Public License Version 2.0"),  # vendored
}
MIT_TEMPLATE = """Copyright (c) {holders}

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated
documentation files (the "Software"), to deal in the Software without restriction, including without limitation the
rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit
persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the
Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE
WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE."""


def metadata(workspace, target):
    cmd = ["cargo", "metadata", "--format-version", "1", "--locked", "--filter-platform", target]
    cwd = os.path.join(ROOT, workspace)
    try:  # use the local registry when it has everything; otherwise let cargo download the crates
        out = subprocess.check_output(cmd + ["--offline"], cwd=cwd, stderr=subprocess.DEVNULL)
    except subprocess.CalledProcessError:
        out = subprocess.check_output(cmd, cwd=cwd)
    return json.loads(out)


def shipped_packages():
    """package id -> package dict, plus which binaries use it."""
    found, used_by = {}, {}
    for workspace, roots, targets, label in SHIPPED:
        for target in targets:
            meta = metadata(workspace, target)
            pkgs = {p["id"]: p for p in meta["packages"]}
            nodes = {n["id"]: n for n in meta["resolve"]["nodes"]}
            stack = [p["id"] for p in meta["packages"] if p["name"] in roots and p["source"] is None]
            seen = set()
            while stack:
                pid = stack.pop()
                if pid in seen:
                    continue
                seen.add(pid)
                if pkgs[pid]["name"] in VENDORED_BUILD:
                    continue  # its own dependencies are build tools (cc), not shipped
                for dep in nodes[pid]["deps"]:
                    # kind None = normal dependency; "build" and "dev" are not linked into the binary
                    if any(k["kind"] is None for k in dep["dep_kinds"]) or \
                            pkgs[dep["pkg"]]["name"] in VENDORED_BUILD:
                        stack.append(dep["pkg"])
            for pid in seen:
                p = pkgs[pid]
                if p["source"] is None:
                    continue  # our own crates
                key = (p["name"], p["version"])
                found[key] = p
                used_by.setdefault(key, set()).add(label)
    return found, used_by


def licence_texts(pkg):
    folder = os.path.dirname(pkg["manifest_path"])
    names = []
    if pkg.get("license_file"):
        names.append(pkg["license_file"])
    for entry in sorted(os.listdir(folder)):
        if LICENSE_FILE.match(entry) and os.path.isfile(os.path.join(folder, entry)) and entry not in names:
            names.append(entry)
    for sub in NOTICE_SUBDIRS:
        d = os.path.join(folder, sub)
        if os.path.isdir(d):
            names += [f"{sub}/{e}" for e in sorted(os.listdir(d)) if SUBDIR_NOTICES.search(e)]
    texts = []
    for name in names:
        path = os.path.join(folder, name)
        if os.path.isfile(path):
            with open(path, encoding="utf-8", errors="replace") as f:
                texts.append((name, f.read().strip().replace("\r\n", "\n")))
    return texts


def standard_text(found, fname, marker, spdx):
    vendored = os.path.join(ROOT, fname)
    if os.path.isfile(vendored):
        return open(vendored, encoding="utf-8").read().strip()
    for p in found.values():
        if (p.get("license") or "").replace(" ", "") in (spdx, f"MIT OR {spdx}", f"{spdx} OR MIT", f"MIT/{spdx}"):
            path = os.path.join(os.path.dirname(p["manifest_path"]), fname)
            if os.path.isfile(path):
                text = open(path, encoding="utf-8", errors="replace").read().strip()
                if marker in text:
                    return text.replace("\r\n", "\n")
    raise SystemExit(f"no crate ships a standard {spdx} text")


def render():
    found, used_by = shipped_packages()
    keys = sorted(found, key=lambda k: (k[0].lower(), k[1]))
    lines = [
        "# Third-party licences",
        "",
        "<!-- Generated by tools/third_party.py from the Cargo lock files. Do not edit by hand. -->",
        "",
        "The Pandemonium binaries contain the following third-party Rust crates. Each is used under the licence shown;",
        "the licence and notice files the crate publishes are reproduced below. Where a crate offers a choice of licences",
        "(\"A OR B\"), Pandemonium uses it under any one of them, and the texts of all offered licences are included.",
        "",
        "Source code for every crate is available from crates.io and the repository linked in the table; Pandemonium",
        "uses them unmodified.",
        "",
        "| Crate | Version | Licence | Source | Shipped in |",
        "|---|---|---|---|---|",
    ]
    missing = []
    for k in keys:
        p = found[k]
        lic = (p.get("license") or "see licence file").replace("/", " OR ")
        src = p.get("repository") or f"https://crates.io/crates/{p['name']}/{p['version']}"
        lines.append(f"| {p['name']} | {p['version']} | {lic} | {src} | {', '.join(sorted(used_by[k]))} |")
    lines += ["", "## Licence and notice texts", "",
              "Each distinct text appears once, followed by the crates that publish it.", ""]
    # identical texts (ignoring whitespace) are printed once
    texts_by_key, users = {}, {}
    order = []
    for k in keys:
        texts = licence_texts(found[k])
        if not texts:
            missing.append(k)
            continue
        for fname, text in texts:
            norm = " ".join(text.split())
            if norm not in texts_by_key:
                texts_by_key[norm] = text
                order.append(norm)
            users.setdefault(norm, []).append(f"{k[0]} {k[1]} (`{fname}`)")
    for i, norm in enumerate(order, 1):
        lines += [f"### Text {i}", "", "Used by: " + ", ".join(users[norm]) + ".", "",
                  "```text", texts_by_key[norm].replace("```", "\'\'\'"), "```", ""]
    if missing:
        lines += ["## Crates without a licence file", "",
                  "These crates publish no licence file. Their licence is the SPDX expression in the table; the copyright",
                  "holders below are the authors the crate declares, and the standard licence texts follow.", ""]
        needed = set()
        for n, v in missing:
            p = found[(n, v)]
            lic = (p.get("license") or "unknown").replace("/", " OR ")
            ids = [t for t in re.findall(r"[A-Za-z0-9.-]+", lic) if t not in ("OR", "AND", "WITH")]
            if " AND " in lic or "(" in lic:
                needed.update(ids)
            else:  # a choice: one licence is enough, prefer the common ones
                needed.add(min(ids, key=lambda t: ["MIT", "Apache-2.0"].index(t) if t in ("MIT", "Apache-2.0") else 9))
            holders = ", ".join(a.split(" <")[0] for a in p.get("authors") or []) or "the crate authors"
            lines.append(f"- {n} {v}: {lic}. Copyright (c) {holders}.")
        lines.append("")
        for spdx in sorted(needed):
            if spdx == "MIT":
                text = MIT_TEMPLATE.format(holders="the authors listed above")
            elif spdx in STANDARD_SOURCES:
                text = standard_text(found, *STANDARD_SOURCES[spdx], spdx)
            else:
                path = os.path.join(ROOT, "tools", "release", "licenses", spdx + ".txt")
                if not os.path.isfile(path):
                    raise SystemExit(f"no standard text for {spdx}: add tools/release/licenses/{spdx}.txt")
                text = open(path, encoding="utf-8").read().strip()
            lines += [f"### {spdx}", "", "```text", text, "```", ""]
    # Upstream licence files can contain trailing blanks that fail git diff --check.
    return re.sub(r"[ \t]+$", "", "\n".join(lines), flags=re.MULTILINE), len(keys), missing


def main():
    text, count, missing = render()
    if "--check" in sys.argv:
        current = open(OUT, encoding="utf-8").read() if os.path.exists(OUT) else ""
        if current != text:
            print("tools/release/THIRD-PARTY-LICENSES.md is out of date; run python3 tools/third_party.py", file=sys.stderr)
            return 1
        print(f"third-party licences up to date ({count} crates)")
        return 0
    with open(OUT, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    print(f"wrote {os.path.relpath(OUT, ROOT)}: {count} crates, {len(missing)} without a licence file")
    for n, v in missing:
        print(f"  no licence file: {n} {v}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
