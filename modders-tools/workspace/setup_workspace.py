#!/usr/bin/env python3
"""Set up a one-click Pandemonium modding workspace.

The command creates a standalone folder with VS Code/LuaLS settings, the
bundled API annotations, generated local-reflection stubs, the modder
`AGENTS.md`, `create-mod` wrappers, and optional reference exports from a local
game install.

Interactive by default; every prompt has a flag so CI and the unit tests never
need a terminal.
"""
from __future__ import annotations

import argparse
import ctypes
import importlib.util
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
TOOLS_ROOT = REPO_ROOT / "modders-tools"
CLI = TOOLS_ROOT / "cli.py"
DEFAULT_WORKSPACE = Path.home() / "PandemoniumModding"
GLOBAL_LIBRARY = [
    "Mod",
    "FindFirstOf",
    "FindAllOf",
    "StaticFindObject",
    "StaticConstructObject",
    "FName",
    "ExecuteInGameThread",
]

if str(TOOLS_ROOT / "workspace") not in sys.path:
    sys.path.insert(0, str(TOOLS_ROOT / "workspace"))

import create_mod  # noqa: E402
from game import find_game_dirs, validate_root  # noqa: E402


def _ask(prompt: str, default: str) -> str:
    try:
        answer = input(f"{prompt} [{default}]: ").strip()
    except EOFError:
        answer = ""
    return answer or default


def _confirm(prompt: str, default: bool = True) -> bool:
    marker = "Y/n" if default else "y/N"
    try:
        answer = input(f"{prompt} [{marker}]: ").strip().casefold()
    except EOFError:
        answer = ""
    if not answer:
        return default
    return answer in ("y", "yes")


def _write_json(path: Path, value: object, *, force: bool, quiet: bool = False) -> None:
    if path.exists() and not force:
        if not quiet:
            print(f"  kept existing {path}")
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value, indent=2) + "\n", encoding="utf-8", newline="\n")


def _write_text(path: Path, text: str, *, force: bool, mode: int | None = None) -> None:
    if path.exists() and not force:
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8", newline="\n")
    if mode is not None:
        path.chmod(mode)


def _copy_file(src: Path, dst: Path, *, force: bool) -> None:
    if dst.exists() and not force:
        return
    dst.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, dst)


def _run(command: list[str], *, timeout: float, quiet: bool = False) -> bool:
    if not quiet:
        print("  $ " + " ".join(str(part) for part in command))
    try:
        completed = subprocess.run(command, timeout=timeout, text=True)
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f"  warning: {exc}", file=sys.stderr)
        return False
    if completed.returncode:
        print(f"  warning: command exited with {completed.returncode}", file=sys.stderr)
        return False
    return True


ASSET_PACKAGES = (("numpy", "numpy"), ("Pillow", "PIL"))


def missing_python_packages() -> list[str]:
    """Return pip package names needed for asset conversion that are not importable."""
    missing: list[str] = []
    for pip_name, module in ASSET_PACKAGES:
        try:
            available = importlib.util.find_spec(module) is not None
        except (ImportError, ValueError):
            available = False
        if not available:
            missing.append(pip_name)
    return missing


def _install_packages(packages: list[str], timeout: float) -> bool:
    command = [sys.executable, "-m", "pip", "install", "--disable-pip-version-check", *packages]
    print("  $ " + " ".join(command))
    try:
        completed = subprocess.run(command, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as exc:
        print(f"  warning: could not install Python packages: {exc}", file=sys.stderr)
        return False
    if completed.returncode:
        print(f"  warning: pip exited with {completed.returncode}", file=sys.stderr)
        return False
    return True


def ensure_python_packages(*, yes: bool, timeout: float) -> bool:
    """Offer to install numpy/Pillow for asset conversion. Never raises.

    Returns True when nothing is missing (or it was installed successfully).
    """
    missing = missing_python_packages()
    if not missing:
        return True
    names = " ".join(missing)
    print(f"Optional Python packages for texture/asset conversion are missing: {names}.")
    if yes:
        install = True
    else:
        install = _confirm(f"Install them now with pip ({names})?", True)
    if not install:
        print(
            f"  note: continuing without {names}. Texture (PNG) conversion will be skipped and "
            f"those assets stay as raw .uasset/.uexp files. Install later with: "
            f"{sys.executable} -m pip install {names}"
        )
        return False
    if _install_packages(missing, timeout):
        remaining = missing_python_packages()
        if not remaining:
            print(f"  installed {names}")
            return True
        print(f"  note: still missing after install: {' '.join(remaining)}", file=sys.stderr)
    print(
        f"  note: continuing without {names}. Texture (PNG) conversion will be skipped and "
        f"those assets stay as raw .uasset/.uexp files. Install later with: "
        f"{sys.executable} -m pip install {names}"
    )
    return False


def _resolve_workspace(args: argparse.Namespace) -> Path | None:
    requested = args.workspace or args.positional
    if requested is None:
        if args.yes:
            requested = DEFAULT_WORKSPACE
        else:
            requested = Path(_ask("Workspace folder", str(DEFAULT_WORKSPACE)))
    workspace = Path(requested).expanduser()
    try:
        workspace = workspace.resolve()
    except OSError as exc:
        print(f"setup failed: {exc}", file=sys.stderr)
        return None
    if workspace == REPO_ROOT or workspace.is_relative_to(REPO_ROOT):
        print(
            "setup failed: the workspace must be outside the repository checkout or extracted tools. "
            f"Choose a separate folder, for example {DEFAULT_WORKSPACE}.",
            file=sys.stderr,
        )
        return None
    return workspace


def _prepare_workspace(workspace: Path, *, force: bool, yes: bool) -> bool:
    if workspace.exists() and any(workspace.iterdir()):
        marker = workspace / ".pandemonium-workspace.json"
        if not marker.exists() and not force and not yes:
            if not _confirm(f"{workspace} is not empty. Write setup files anyway?", False):
                print(
                    f"setup failed: {workspace} is not empty; pass --force to write into it.",
                    file=sys.stderr,
                )
                return False
    workspace.mkdir(parents=True, exist_ok=True)
    return True


def _choose_game(args: argparse.Namespace) -> Path | None:
    if args.skip_game:
        return None
    if args.game:
        valid = validate_root(args.game)
        if valid is None:
            print(
                f"setup failed: {args.game} does not contain "
                "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe",
                file=sys.stderr,
            )
            return None
        return valid

    games = find_game_dirs()
    if games:
        detected = games[0]
        if args.yes:
            return detected
        print(f"Detected game install: {detected}")
        if _confirm("Use this game folder?", True):
            return detected
        if len(games) > 1:
            print("Other detected installs:")
            for index, game in enumerate(games[1:], start=2):
                print(f"  {index}. {game}")
            choice = _ask("Choose a number, or leave empty to enter a path", "")
            if choice.isdigit() and 1 <= int(choice) <= len(games):
                return games[int(choice) - 1]

    if args.yes:
        return None
    answer = _ask("Game folder (leave empty to skip)", "")
    if not answer:
        return None
    valid = validate_root(answer)
    if valid is None:
        print("  warning: that folder does not look like a game install; skipping game data.")
        return None
    return valid


def _copy_api(workspace: Path) -> None:
    api = workspace / "api"
    (api / "types").mkdir(parents=True, exist_ok=True)
    source_types = REPO_ROOT / "api" / "types"
    if source_types.is_dir():
        for item in source_types.iterdir():
            if item.is_file():
                shutil.copy2(item, api / "types" / item.name)
    for schema in sorted((REPO_ROOT / "api").glob("*.schema.json")):
        shutil.copy2(schema, api / schema.name)


def _sdk(workspace: Path, args: argparse.Namespace) -> bool:
    sdk_dir = workspace / ".sdk"
    sdk_dir.mkdir(parents=True, exist_ok=True)
    if args.snapshot:
        snapshot = Path(args.snapshot).expanduser()
        if not snapshot.exists():
            print(f"setup failed: snapshot {snapshot} does not exist", file=sys.stderr)
            return False
        command = [
            sys.executable,
            str(CLI),
            "sdk",
            "--input",
            str(snapshot),
            "--out",
            str(sdk_dir),
        ]
        if args.sdk_filter:
            command.extend(["--filter", args.sdk_filter])
        print("Generating local reflection SDK stubs...")
        return _run(command, timeout=args.timeout)
    readme = sdk_dir / "README.md"
    readme.write_text(
        "# Local reflection SDK\n\n"
        "This folder is on the LuaLS `workspace.library` list. It stays empty until you export your own\n"
        "reflection snapshot and generate annotations:\n\n"
        "```sh\n"
        f'python3 "{CLI}" snapshot --input /path/to/DumpReflection --out ../local-reflection --version local\n'
        f'python3 "{CLI}" sdk --input ../local-reflection/snapshot.json --out "{sdk_dir}" --filter /Script/Bacchus\n'
        "```\n\n"
        "Generated stubs describe your local build and are private; do not publish them.\n",
        encoding="utf-8",
        newline="\n",
    )
    return True


def _write_editor_config(workspace: Path, *, force: bool) -> None:
    _write_json(
        workspace / ".luarc.json",
        {
            "runtime.version": "Lua 5.4",
            "workspace.library": ["api/types", ".sdk"],
            "diagnostics.globals": GLOBAL_LIBRARY,
        },
        force=force,
    )
    _write_json(
        workspace / ".vscode" / "extensions.json",
        {"recommendations": ["sumneko.lua"]},
        force=force,
    )
    _write_json(
        workspace / ".vscode" / "settings.json",
        {
            "Lua.runtime.version": "Lua 5.4",
            "Lua.workspace.library": ["api/types", ".sdk"],
            "Lua.diagnostics.globals": GLOBAL_LIBRARY,
            "files.associations": {"*.lua": "lua"},
        },
        force=force,
    )
    _write_json(
        workspace / ".pandemonium-workspace.json",
        {
            "format": 1,
            "moddersTools": str(TOOLS_ROOT),
            "repository": str(REPO_ROOT),
        },
        force=True,
    )


def _workspace_readme(workspace: Path) -> str:
    return """# Pandemonium modding workspace

Created by `modders-tools/setup-workspace.sh` / `setup-workspace.bat`.

## Start here

- `AGENTS.md` - a guide for modders and coding assistants.
- `create-mod.sh` (Linux/macOS) or `create-mod.bat` (Windows) - make a new mod in `mods/`.
- `check-mod.sh` / `build-zip.sh` (or `.bat`) - static Check mod and Build ZIP (no game launch needed).
- `.luarc.json`, `.vscode/settings.json` - LuaLS autocomplete for `Mod` and the API.
- `api/types/` - the bundled PandemoniumAPI annotations.
- `.sdk/` - optional local reflection stubs, generated if you supplied a snapshot.
- `reference/` - optional private reference exports (locales, assets, voices).

## Create a mod

```sh
./create-mod.sh
# Windows: create-mod.bat
```

Or non-interactively:

```sh
./create-mod.sh --yes --name "My Mod" --id MyMod --author "You" --template basic
```

## Make a drink without writing Lua

Choose **drink** as the starter template (in the wizard or with `--template drink`). The generator asks for:

- **Drink name** - shown in the bar and on the bottle (1-64 characters).
- **Alcohol value** - how much the glass raises intoxication (-99 to 99; 0 is non-alcoholic, negative lowers it; default 5).
- **Original artwork** - optional PNG copied to `art/` for the bottle icon (leave it out for the default icon).
- **Consume effect** - optional next lesson that shows a toast on the supported `drink` game event; the loader cleans it up automatically when the mod is disabled.

```sh
./create-mod.sh --yes --template drink --mod-name "My Drink" --drink-name "My Drink" --drink-alcohol 5
# optional: --drink-id 2001 --drink-art my_bottle.png --drink-effect
```

The generator offers an unused drink ID by scanning local `mods/*/drinks.json` files (custom IDs are
1000-99999; override with `--drink-id`). IDs are not globally unique: two enabled mods that use the same
ID conflict and the first loaded wins. It writes `mod.json`, `drinks.json`, `main.lua` and a `README.md`
with the exact destination, minimum **Mod API ^1.4** (PandemoniumLoader 1.3.0+), enable steps, the shortest
route to the drink (placed on all three board glasses, so no lucky random draw), edit/reload guidance and the
optional recipe: https://fierywolflevi.github.io/Pandemonium/modding.html#drink-consume-lesson

Already created a template during setup? Open `mods/<id>/main.lua` to edit it.
Open this workspace in VS Code and install the recommended Lua extension to get autocomplete.

## Check mod and build a shareable ZIP

Run these from the workspace after creating or editing a mod:

```sh
./check-mod.sh mods/<id>          # static checks only; never launches the game or runs mod Lua
./build-zip.sh mods/<id>           # preview the archive, block errors, then write the ZIP
./build-zip.sh mods/<id> --preview # preview without writing anything
# Windows: check-mod.bat mods/<id> and build-zip.bat mods/<id>
```

`check-mod.sh` checks the folder ID, `mod.json` and `drinks.json`/`cards.json` against the bundled
schemas and loader rules, required files (including complete matching regular-file
`paks/X.pak`+`X.utoc`+`X.ucas` triples), case-sensitive art paths, duplicate content IDs, malformed
JSON with line/column and known compatibility requirements (for example a mod API range that does not
include API 1.5.0). It rejects non-strict JSON (`NaN`/`Infinity`/overflowing numbers), mirrors the real
loader's setting defaults (implicit 256-byte / explicit `maxLength` UTF-8 limits, choice/key defaults,
number limits) and normalizes integral numeric IDs written as decimals/exponents (booleans are not IDs).
Each error names the mod, file, field or line, observed value and a specific fix. Exit status is `0` for
no errors, `1` for errors and `2` for usage problems. Static checks **cannot prove live behaviour**;
launch the game to test the mod.

Optional checks that need an installed game or enabled mods are shown separately and never block
packaging. Project, workspace and current-folder installer binaries are never run automatically: use a
trusted `pndm` / `PandemoniumInstaller` in an absolute trusted `PATH` directory outside current-folder,
workspace and project folders (relative/empty `PATH` entries and aliases into those folders are ignored), a
trusted `PANDEMONIUM_PNDM`/`PNDM_BIN` environment variable, or opt in with
`--pndm /path/to/PandemoniumInstaller` (explicit opt-ins are preserved even inside the workspace). When available, `pndm validate`
and `pndm pack` are used; when unavailable the bundled checker/packer follows the same schemas and
flat `pndm pack` ZIP/SHA256SUMS conventions.

`build-zip.sh` shows the archive preview and **blocks packaging on errors** (no ZIP or `SHA256SUMS` is
written). The ZIP is `<id>-<version>.zip` with `SHA256SUMS`; both the installer and bundled backends
produce flat entries, which Build ZIP adapts at the share boundary into one `<ModId>/` archive root and
recomputes `SHA256SUMS`. Extract the ZIP **directly into `<game>/Mods/`** (do not create a subfolder
first): it yields exactly `<game>/Mods/<Id>/mod.json`. Build ZIP verifies actual member bytes against
the staged preview and temporary artifacts before publication; failures preserve prior good outputs.
Unsafe/nonportable entry paths and file-count/4 GiB limits are rejected before either backend.

Filtering ownership: Build ZIP excludes local state (`config.json`, `data.json`), saves, logs, workspace
references, SDK/reference exports and linked files outside the mod folder, and checks archive coverage
after exclusions. Shared `pndm pack`/schema rules exclude dotfiles/dot-directories, existing
`*.zip`/`SHA256SUMS` and honour `.pndmignore`. Author defaults in `mod.json` are kept. The output shows
the finished ZIP path, direct-extraction installation steps and a short release description.

## Test your mod

1. Copy the folder `mods/<id>/` into the game's `Mods/` folder. Check for `<game>/Mods/<id>/mod.json`.
2. Restart the game, check your mod is enabled in **Mods**, close the menu and press **F6** for a greeting.
   For a drink, start a battle; the generated `main.lua` puts it on all three board glasses.
3. Edit `main.lua` (or `drinks.json`), copy the changed file to the installed folder and restart
   (or press **Ctrl+R** when debug hot reload is enabled). Changes aren't synced automatically; start a
   new battle to see a changed board or value.
4. To share, run `./check-mod.sh mods/<id>` then `./build-zip.sh mods/<id>` and extract the resulting
   `<id>-<version>.zip` directly into `<game>/Mods/` (no precreated subfolder); it yields
   `<game>/Mods/<id>/mod.json`. Never include player data, local configuration, logs, workspace
   references or reference/SDK exports.

## Documentation

- Modding guide: https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/MODDING.md
- API guides: https://github.com/FieryWolfLevi/Pandemonium/blob/main/docs/api/README.md
- API reference: https://fierywolflevi.github.io/Pandemonium/reference/index.html
- Example mods: https://github.com/FieryWolfLevi/Pandemonium/tree/main/examples

## Reference exports

`reference/locales/` holds grouped game text, `reference/assets/` holds extracted asset exports, and
`reference/voices/` holds a voice catalog. These contain game data: keep them private and out of any
released mod. Re-run the exporters from `modders-tools` if the game updates.

Some pak entries are Oodle-compressed and need a user-supplied Oodle library. Put
`oo2core_*_win64.dll` (Windows) or `liboo2core*.so*` (Linux) in `modders-tools/oodle/`, pass
`--oodle <path>`, or set `PANDEMONIUM_OODLE`/`OODLE_LIB`. Uncompressed entries extract without it.

`retoc` is required to extract the game's main content (Text/localization and most assets) from the
`.utoc/.ucas` IoStore containers. Put `retoc.exe` (Windows) or `retoc` (Linux) in
`modders-tools/retoc/`, pass `--retoc <path>`, or set `PANDEMONIUM_RETOC`.

Bink audio (`.binka`) decoding to `.wav` (needed to catalog `reference/voices/` for custom dubs)
uses `vgmstream-cli`. Put `vgmstream-cli.exe` (and its `.dll` files on Windows) or `vgmstream-cli`
(Linux/macOS) in `modders-tools/vgmstream/`, pass `--vgmstream <path>`, or set
`PANDEMONIUM_VGMSTREAM`/`VGMSTREAM`. Without it, audio stays `.binka` and voice cataloging is skipped.

Texture conversion also needs the Python `numpy` and Pillow (`PIL`) packages. Setup offers to install
them; if they are unavailable, textures are kept as raw `.uasset`/`.uexp` files and the rest of the
export still runs. Install them later with
`python -m pip install numpy Pillow`.
"""


def _copied_wrappers(workspace: Path, *, force: bool) -> None:
    # The generator, checker and packer use only the standard library. Let the
    # workspace travel independently of the original download, including on another machine.
    for name in ("create_mod.py", "check_mod.py", "modpack.py"):
        _copy_file(TOOLS_ROOT / "workspace" / name, workspace / ".pandemonium" / name, force=force)
    for name in ("create-mod.sh", "create-mod.bat", "check-mod.sh", "check-mod.bat", "build-zip.sh", "build-zip.bat"):
        source = TOOLS_ROOT / name
        if source.is_file():
            destination = workspace / name
            _copy_file(source, destination, force=force)
            if name.endswith(".sh") and destination.exists():
                destination.chmod(0o755)
    _write_text(
        workspace / "README.md",
        _workspace_readme(workspace),
        force=force,
    )


OODLE_PATTERNS = (
    "oo2core_*_win64.dll",
    "oo2core*.dll",
    "liboo2core*.so*",
    "oo2core*",
)

RETOC_DIR = TOOLS_ROOT / "retoc"
RETOC_NAMES = ("retoc.exe", "retoc")
VGMSTREAM_DIR = TOOLS_ROOT / "vgmstream"
VGMSTREAM_NAMES = (
    ("vgmstream-cli.exe", "vgmstream-cli") if os.name == "nt" else ("vgmstream-cli", "vgmstream-cli.exe")
)


def _oodle_candidates(game: Path, hint: Path | None = None) -> list[Path]:
    """Likely Oodle libraries from the environment, game install and checkout."""
    candidates: list[Path] = []
    if hint is not None:
        hint = Path(os.path.expandvars(os.path.expanduser(str(hint))))
        if hint.is_dir():
            for pattern in OODLE_PATTERNS:
                candidates.extend(hint.glob(pattern))
        else:
            candidates.append(hint)
    for variable in ("PANDEMONIUM_OODLE", "OODLE_LIB"):
        value = os.environ.get(variable)
        if not value:
            continue
        path = Path(os.path.expandvars(os.path.expanduser(value)))
        if path.is_dir():
            for pattern in OODLE_PATTERNS:
                candidates.extend(path.glob(pattern))
        else:
            candidates.append(path)

    project = game / "PUKEY_GODDESS_SHOT_TRICK"
    roots = [
        game,
        project,
        project / "Binaries" / "Win64",
        project / "Content" / "Paks",
        game / "Binaries" / "Win64",
        game / "Paks",
        TOOLS_ROOT / "oodle",
        REPO_ROOT / "third_party" / "retoc" / "bin",
        REPO_ROOT.parent / "third_party" / "retoc" / "bin",
        Path.cwd(),
        Path("/usr/lib"),
        Path("/usr/local/lib"),
        Path("/usr/lib/x86_64-linux-gnu"),
    ]
    for root in roots:
        if not root.is_dir():
            continue
        for pattern in OODLE_PATTERNS:
            candidates.extend(root.glob(pattern))

    unique: list[Path] = []
    seen: set[str] = set()
    for candidate in candidates:
        try:
            if not candidate.is_file():
                continue
            key = os.path.normcase(os.path.realpath(candidate))
        except OSError:
            continue
        if key not in seen:
            seen.add(key)
            unique.append(candidate)
    return unique


def find_oodle_library(game: Path, hint: Path | None = None) -> Path | None:
    """Return a usable Oodle shared library, or ``None`` when none is installed."""
    candidates = _oodle_candidates(Path(game), hint)
    return candidates[0] if candidates else None


def _retoc_candidates(hint: Path | None = None) -> list[Path]:
    candidates: list[Path] = []
    if hint is not None:
        hint = Path(os.path.expandvars(os.path.expanduser(str(hint))))
        if hint.is_dir():
            candidates.extend(hint / name for name in RETOC_NAMES)
        else:
            candidates.append(hint)
    env = os.environ.get("PANDEMONIUM_RETOC")
    if env:
        path = Path(os.path.expandvars(os.path.expanduser(env)))
        if path.is_dir():
            candidates.extend(path / name for name in RETOC_NAMES)
        else:
            candidates.append(path)
    for root in (
        RETOC_DIR,
        REPO_ROOT / "third_party" / "retoc" / "bin",
        REPO_ROOT.parent / "third_party" / "retoc" / "bin",
    ):
        candidates.extend(root / name for name in RETOC_NAMES)
    unique: list[Path] = []
    seen: set[str] = set()
    for candidate in candidates:
        try:
            if not candidate.is_file():
                continue
            key = os.path.normcase(os.path.realpath(candidate))
        except OSError:
            continue
        if key not in seen:
            seen.add(key)
            unique.append(candidate)
    return unique


def find_retoc(hint: Path | None = None) -> Path | None:
    """Return the retoc executable, or ``None`` when it is not installed."""
    candidates = _retoc_candidates(hint)
    return candidates[0] if candidates else None


def _vgmstream_candidates(hint: Path | None = None) -> list[Path]:
    candidates: list[Path] = []
    if hint is not None:
        hint = Path(os.path.expandvars(os.path.expanduser(str(hint))))
        if hint.is_dir():
            candidates.extend(hint / name for name in VGMSTREAM_NAMES)
        else:
            candidates.append(hint)
    for variable in ("PANDEMONIUM_VGMSTREAM", "VGMSTREAM"):
        value = os.environ.get(variable)
        if not value:
            continue
        path = Path(os.path.expandvars(os.path.expanduser(value)))
        if path.is_dir():
            candidates.extend(path / name for name in VGMSTREAM_NAMES)
        else:
            candidates.append(path)
    for root in (
        VGMSTREAM_DIR,
        REPO_ROOT / "third_party" / "vgmstream",
        REPO_ROOT.parent / "third_party" / "vgmstream",
    ):
        candidates.extend(root / name for name in VGMSTREAM_NAMES)
    for name in VGMSTREAM_NAMES:
        found = shutil.which(name)
        if found:
            candidates.append(Path(found))
    unique: list[Path] = []
    seen: set[str] = set()
    for candidate in candidates:
        try:
            if not candidate.is_file():
                continue
            key = os.path.normcase(os.path.realpath(candidate))
        except OSError:
            continue
        if key not in seen:
            seen.add(key)
            unique.append(candidate)
    return unique


def find_vgmstream(hint: Path | None = None) -> Path | None:
    """Return the vgmstream-cli executable, or ``None`` when it is not installed."""
    candidates = _vgmstream_candidates(hint)
    return candidates[0] if candidates else None


def _test_retoc(path: Path) -> tuple[bool, str]:
    if path.suffix.lower() == ".dll":
        return False, "expected the retoc CLI executable, not a .dll"
    try:
        if path.stat().st_size == 0:
            return False, "file is empty"
    except OSError as exc:
        return False, str(exc)
    if os.name != "nt" and not os.access(path, os.X_OK):
        return False, f"not executable (run: chmod +x {path})"
    env = dict(os.environ)
    env["LD_LIBRARY_PATH"] = os.pathsep.join(
        part for part in (str(path.parent), env.get("LD_LIBRARY_PATH")) if part
    )
    try:
        completed = subprocess.run(
            [str(path), "--version"],
            capture_output=True,
            text=True,
            timeout=5.0,
            env=env,
        )
    except OSError as exc:
        return False, f"could not start: {exc}"
    except subprocess.TimeoutExpired:
        return False, "timed out"
    if completed.returncode != 0:
        detail = (completed.stderr or completed.stdout or "").strip().splitlines()
        return False, detail[0] if detail else f"exited with {completed.returncode}"
    lines = [line.strip() for line in (completed.stdout or "").splitlines() if line.strip()]
    return True, lines[0] if lines else "ok"


def _test_oodle(path: Path) -> tuple[bool, str]:
    try:
        if path.stat().st_size == 0:
            return False, "file is empty"
    except OSError as exc:
        return False, str(exc)
    try:
        lib = ctypes.CDLL(os.path.abspath(str(path)))
    except OSError as exc:
        return False, f"could not load library ({exc}); ensure it matches 64-bit Python"
    if getattr(lib, "OodleLZ_Decompress", None) is None:
        return False, "missing OodleLZ_Decompress export"
    return True, "OodleLZ_Decompress loaded"


def _test_vgmstream(path: Path) -> tuple[bool, str]:
    try:
        if path.stat().st_size == 0:
            return False, "file is empty"
    except OSError as exc:
        return False, str(exc)
    if os.name != "nt" and not os.access(path, os.X_OK):
        return False, f"not executable (run: chmod +x {path})"
    try:
        completed = subprocess.run(
            [str(path), "-h"],
            capture_output=True,
            text=True,
            timeout=5.0,
        )
    except OSError as exc:
        return False, f"could not start: {exc}"
    except subprocess.TimeoutExpired:
        return False, "timed out"
    combined = (completed.stdout or "") + "\n" + (completed.stderr or "")
    lines = [line.strip() for line in combined.splitlines() if line.strip()]
    if completed.returncode in (0, 1) and "vgmstream" in combined.lower():
        banner = next((line for line in lines if "vgmstream" in line.lower()), "ok")
        return True, banner
    if completed.returncode in (-1073741515, 3221225781) or any(
        token in combined.lower() for token in ("dll", "shared libraries")
    ):
        return (
            False,
            f"exited with {completed.returncode}; companion .dll/.so files may be missing "
            f"(extract the full vgmstream archive into {VGMSTREAM_DIR})",
        )
    return False, lines[0] if lines else f"exited with {completed.returncode}"


def check_external_tools(
    game: Path | None = None,
    *,
    oodle_hint: Path | None = None,
    retoc_hint: Path | None = None,
    vgmstream_hint: Path | None = None,
) -> bool:
    """Check and quickly test retoc, Oodle, and vgmstream-cli; warn if any are missing or broken."""
    print("Checking external tools for reference exports...")
    checks = [
        (
            "retoc",
            find_retoc(retoc_hint),
            _test_retoc,
            "IoStore (.utoc/.ucas) content will NOT be extracted — you will miss game Text/localization, "
            "most textures/audio/data, and locale/voice exports (only loose .pak files extract).",
            f"Put retoc.exe (Windows) or retoc (Linux) in {RETOC_DIR} "
            "(https://github.com/trumank/retoc/releases), pass --retoc <path>, or set PANDEMONIUM_RETOC.",
        ),
        (
            "Oodle",
            find_oodle_library(game, oodle_hint) if game is not None else find_oodle_library(Path("."), oodle_hint),
            _test_oodle,
            "~1,600 Oodle-compressed .pak entries will be skipped (uncompressed .pak entries and retoc "
            "IoStore assets still export).",
            f"Put oo2core_9_win64.dll (Windows) or liboo2corelinux64.so.9 (Linux) in {TOOLS_ROOT / 'oodle'}, "
            "pass --oodle <path>, or set PANDEMONIUM_OODLE/OODLE_LIB.",
        ),
        (
            "vgmstream",
            find_vgmstream(vgmstream_hint),
            _test_vgmstream,
            "Bink Audio (.binka) stays .binka instead of decoding to .wav, so reference/voices/ cannot "
            "be cataloged for custom dubs (textures and locales still export).",
            f"Extract vgmstream-win64.zip (vgmstream-cli.exe + companion .dll files) or put vgmstream-cli "
            f"in {VGMSTREAM_DIR} (https://github.com/vgmstream/vgmstream/releases), pass --vgmstream <path>, "
            "or put it on PATH.",
        ),
    ]
    all_ok = True
    for label, path, tester, impact, fix in checks:
        if path is None:
            all_ok = False
            print(f"  {label + ':':<12} WARNING: not found.")
            print(f"              Without it: {impact}")
            print(f"              Setup:      {fix}")
            continue
        ok, detail = tester(path)
        if ok:
            print(f"  {label + ':':<12} OK ({path} - {detail})")
        else:
            all_ok = False
            print(f"  {label + ':':<12} WARNING: found at {path}, but quick test failed ({detail}).")
            print(f"              Without it: {impact}")
            print(f"              Setup:      {fix}")
    return all_ok


def _export_reference(
    workspace: Path,
    game: Path,
    *,
    copy_voice_reference: bool,
    timeout: float,
    oodle_hint: Path | None = None,
    retoc_hint: Path | None = None,
    vgmstream_hint: Path | None = None,
) -> None:
    reference = workspace / "reference"
    reference.mkdir(parents=True, exist_ok=True)
    assets = reference / "assets"
    retoc = find_retoc(retoc_hint)
    oodle = find_oodle_library(game, oodle_hint)
    vgmstream = find_vgmstream(vgmstream_hint)

    print("Exporting reference assets (this can take a while)...")
    asset_command = [
        sys.executable,
        str(CLI),
        "assets",
        "pak-extract",
        str(game),
        "-o",
        str(assets),
    ]
    if retoc is not None:
        print(f"  using retoc {retoc}")
        asset_command.extend(["--iostore", "--retoc", str(retoc)])
    else:
        print(
            "  note: retoc not found. The game's main content (Text/localization and most assets) "
            "lives in .utoc/.ucas IoStore containers and will NOT be extracted; only loose .pak "
            f"entries are. Place retoc.exe (Windows) or retoc (Linux) in {RETOC_DIR}, pass "
            "--retoc <path>, or set PANDEMONIUM_RETOC."
        )
    if oodle is not None:
        print(f"  using Oodle library {oodle}")
        asset_command.extend(["--oodle", str(oodle)])
    else:
        print(
            "  note: Oodle library not found; extraction will continue, but Oodle-compressed "
            "entries will be skipped. Place oo2core_9_win64.dll (or liboo2corelinux64.so.9) in "
            f"{TOOLS_ROOT / 'oodle'} or pass --oodle <path>."
        )
        asset_command.append("--quiet-missing-oodle")
    if vgmstream is not None:
        print(f"  using vgmstream-cli {vgmstream}")
        asset_command.extend(["--vgmstream", str(vgmstream)])
    else:
        print(
            "  note: vgmstream-cli not found; Bink audio will stay as .binka instead of decoding "
            "to .wav (required to catalog reference voices for custom dubs). Place "
            f"vgmstream-cli.exe (Windows) or vgmstream-cli (Linux/macOS) in {VGMSTREAM_DIR}, "
            "pass --vgmstream <path>, or set PANDEMONIUM_VGMSTREAM/VGMSTREAM."
        )
        asset_command.append("--quiet-missing-vgmstream")
    _run(asset_command, timeout=timeout)

    text_dir = assets / "PUKEY_GODDESS_SHOT_TRICK" / "Content" / "Bacchus" / "Text"
    if not text_dir.is_dir():
        print(
            "  note: no Text directory in the extracted assets; skipping locale and voice exports. "
            "This normally means retoc did not extract the IoStore content."
        )
        return

    staging = workspace / ".pandemonium-setup" / "locales"
    if staging.exists():
        shutil.rmtree(staging)
    staging.parent.mkdir(parents=True, exist_ok=True)
    print("Exporting reference locales...")
    locale_ok = _run(
        [
            sys.executable,
            str(CLI),
            "locale",
            "export-locales",
            str(assets),
            "-o",
            str(staging),
        ],
        timeout=timeout,
    )
    if locale_ok:
        try:
            locales = reference / "locales"
            if (staging / "locales").is_dir():
                locales.mkdir(parents=True, exist_ok=True)
                for item in (staging / "locales").iterdir():
                    shutil.copy2(item, locales / item.name)
            references = staging / "references.json"
            if references.is_file():
                shutil.copy2(references, reference / "references.json")
        except OSError as exc:
            print(f"  warning: could not install reference locales: {exc}", file=sys.stderr)
    shutil.rmtree(staging.parent, ignore_errors=True)

    references = reference / "references.json"
    if not references.is_file():
        print(
            "  note: reference/references.json is unavailable (the locale export did not produce it); "
            "skipping voice catalog export."
        )
        return

    voice_dir = assets / "PUKEY_GODDESS_SHOT_TRICK" / "Content" / "Bacchus" / "Audio" / "Voice"
    if voice_dir.is_dir() and not any(
        item.is_file() and item.suffix.lower() == ".wav" for item in voice_dir.rglob("*")
    ):
        print(
            "  note: extracted voice files are not decoded to .wav (missing vgmstream-cli); "
            "skipping voice catalog export."
        )
        return

    voice_output = reference / "voices"
    if not (voice_output / "catalog.json").is_file():
        # A previous interrupted run may have left an empty/partial output folder.
        if voice_output.is_dir():
            shutil.rmtree(voice_output, ignore_errors=True)
        print("Cataloging reference voices...")
        command = [
            sys.executable,
            str(CLI),
            "locale",
            "export-voices",
            "catalog",
            str(assets),
            str(reference),
            "--out",
            str(voice_output),
        ]
        if copy_voice_reference:
            command.append("--copy-reference")
        _run(command, timeout=timeout)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("positional", nargs="?", type=Path, help="workspace folder (optional)")
    parser.add_argument("-w", "--workspace", type=Path, help="workspace folder")
    parser.add_argument(
        "-g",
        "--game",
        "--game-dir",
        "--game-path",
        "--game-root",
        dest="game",
        type=Path,
        help="game install folder",
    )
    parser.add_argument("--skip-game", "--no-game", dest="skip_game", action="store_true", help="do not detect a game")
    parser.add_argument("--skip-reference", "--no-reference", dest="skip_reference", action="store_true", help="skip reference exports")
    parser.add_argument("--reference", "--with-reference", dest="reference", action="store_true", help="export reference data when a game folder is available")
    parser.add_argument("--copy-voice-reference", "--copy-reference", dest="copy_voice_reference", action="store_true", help="also copy private listening WAVs")
    parser.add_argument("--oodle", type=Path, help="path to an Oodle library; default: auto-detect modders-tools/oodle/")
    parser.add_argument("--retoc", type=Path, help="path to the retoc executable; default: auto-detect modders-tools/retoc/")
    parser.add_argument("--vgmstream", type=Path, help="path to vgmstream-cli; default: auto-detect modders-tools/vgmstream/")
    parser.add_argument("--check-tools", action="store_true", help="check and quickly test retoc, Oodle, and vgmstream-cli, then exit")
    parser.add_argument("--snapshot", type=Path, help="reflection snapshot to generate local SDK stubs (.sdk/)")
    parser.add_argument("--sdk-filter", help="package filter for generated SDK stubs, e.g. /Script/Bacchus")
    parser.add_argument("--create-mod", dest="create_mod", action="store_true", help="create a template mod at the end")
    parser.add_argument("--no-create-mod", dest="create_mod", action="store_false", help="do not prompt to create a mod")
    parser.add_argument("--mod-name", help="template mod name used with --create-mod")
    parser.add_argument("--mod-id", help="template mod id used with --create-mod")
    parser.add_argument("--author", help="mod author used with --create-mod")
    parser.add_argument(
        "--template",
        default="basic",
        help="template mod starter: basic (Lua hotkey), language (lang/en.json) or drink (custom drink without writing Lua)",
    )
    parser.add_argument("--drink-name", help="drink display name for --template drink (default: --mod-name)")
    parser.add_argument(
        "--drink-alcohol",
        help="drink alcohol value for --template drink: integer -99..99 (0 non-alcoholic, default 5)",
    )
    parser.add_argument(
        "--drink-id",
        help="custom drink id 1000..99999 for --template drink (default: unused local id; explicit ids override collisions)",
    )
    parser.add_argument(
        "--drink-art",
        type=Path,
        help="optional original PNG artwork for the drink's bottle icon (copied into the mod's art/ folder)",
    )
    parser.add_argument(
        "--drink-effect",
        action="store_true",
        help="include the optional visible on-consume toast lesson for --template drink",
    )
    parser.add_argument("--timeout", type=float, default=1800.0, help="timeout in seconds for each exporter (default: 1800)")
    parser.add_argument("--force", "--overwrite", dest="force", action="store_true", help="overwrite existing generated files")
    parser.add_argument(
        "--yes",
        "-y",
        "--non-interactive",
        "--no-input",
        dest="yes",
        action="store_true",
        help="accept defaults; never prompt (also installs missing Python packages)",
    )
    parser.set_defaults(create_mod=None)
    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)

    if args.check_tools:
        game = None
        if not args.skip_game:
            if args.game:
                game = validate_root(args.game)
                if game is None:
                    print(
                        f"setup failed: {args.game} does not contain "
                        "PUKEY_GODDESS_SHOT_TRICK/Binaries/Win64/PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe",
                        file=sys.stderr,
                    )
                    return 1
            else:
                games = find_game_dirs()
                if games:
                    game = games[0]
        ok = check_external_tools(
            game,
            oodle_hint=args.oodle,
            retoc_hint=args.retoc,
            vgmstream_hint=args.vgmstream,
        )
        return 0 if ok else 1

    workspace = _resolve_workspace(args)
    if workspace is None:
        return 1
    if not _prepare_workspace(workspace, force=args.force, yes=args.yes):
        return 1

    print(f"Setting up modding workspace at {workspace}")
    game = _choose_game(args)
    if args.game and not args.skip_game and game is None:
        return 1
    if game:
        print(f"Using game folder {game}")
    else:
        print("No game folder selected; reference exports will be skipped.")

    _copy_api(workspace)
    if not _sdk(workspace, args):
        return 1
    _write_editor_config(workspace, force=args.force)
    (workspace / "mods").mkdir(exist_ok=True)

    agents = TOOLS_ROOT / "AGENTS.md"
    if agents.is_file():
        _copy_file(agents, workspace / "AGENTS.md", force=args.force)
    else:
        print(f"setup failed: {agents} is missing", file=sys.stderr)
        return 1

    _copied_wrappers(workspace, force=args.force)

    want_reference = args.reference
    if args.skip_reference:
        want_reference = False
    elif game and not args.yes and not args.reference:
        want_reference = _confirm(
            "Export private reference locales/assets/voices from the game now?", False
        )
    if want_reference:
        if not game:
            print("setup failed: --reference needs a game folder (pass --game or run detection)", file=sys.stderr)
            return 1
        check_external_tools(game, oodle_hint=args.oodle, retoc_hint=args.retoc, vgmstream_hint=args.vgmstream)
        ensure_python_packages(yes=args.yes, timeout=min(args.timeout, 600.0))
        try:
            _export_reference(
                workspace,
                game,
                copy_voice_reference=args.copy_voice_reference,
                timeout=args.timeout,
                oodle_hint=args.oodle,
                retoc_hint=args.retoc,
                vgmstream_hint=args.vgmstream,
            )
        except Exception as exc:  # keep the workspace usable on partial exports
            print(f"warning: reference export did not finish: {exc}", file=sys.stderr)
            print("         The workspace is still usable; rerun setup later to retry exports.")

    create_now = args.create_mod
    if create_now is None:
        if args.yes:
            create_now = False
        else:
            create_now = _confirm("Create a template mod now?", True)
    if create_now:
        if args.yes:
            name = args.mod_name or "My Mod"
            mod_dir = create_mod.create_mod(
                workspace,
                name=name,
                mod_id=args.mod_id or create_mod.slugify(name),
                author=args.author or create_mod._default_author(),
                template=args.template,
                force=args.force,
                drink_name=args.drink_name,
                drink_alcohol=args.drink_alcohol,
                drink_id=args.drink_id,
                drink_art=args.drink_art,
                drink_effect=args.drink_effect,
            )
            create_mod.print_created(
                mod_dir,
                template=create_mod.normalize_template(args.template),
                effect=bool(args.drink_effect),
            )
        else:
            mod_dir = create_mod.run_interactive(workspace, force=args.force)

    print("\nWorkspace ready.")
    print(f"  AGENTS.md:      {workspace / 'AGENTS.md'}")
    print(f"  LuaLS config:   {workspace / '.luarc.json'}")
    print(f"  VS Code:        {workspace / '.vscode'}")
    print(f"  API types:      {workspace / 'api' / 'types'}")
    print(f"  Local SDK:      {workspace / '.sdk'}")
    print(f"  Create a mod:   {workspace / 'create-mod.sh'} (or create-mod.bat on Windows)")
    if game:
        print(f"  Game folder:    {game}")
    if create_now:
        target = game / "Mods" if game else "<game>/Mods/"
        print(f"  Test it: copy {mod_dir} into {target}, restart the game and press F6.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
