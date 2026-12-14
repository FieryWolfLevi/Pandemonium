#!/usr/bin/env python3
"""Locate a local PUKEY GODDESS SHOT TRICK install.

The setup command uses this to offer the Steam library automatically. Detection
is best effort and never required: callers can pass a folder, or skip the game
entirely. The logic mirrors `installer/src/discovery.rs` without depending on
the Rust installer.
"""
from __future__ import annotations

import os
import platform
import re
from pathlib import Path

APP_ID = "4150720"
PROJECT_DIR = "PUKEY_GODDESS_SHOT_TRICK"
GAME_EXE = "PUKEY_GODDESS_SHOT_TRICK-Win64-Shipping.exe"
GAME_NAMES = (PROJECT_DIR, "PUKEY GODDESS SHOT TRICK")

_LIBRARY_PATH = re.compile(r'"path"\s+"([^"]+)"', re.IGNORECASE)
_INSTALL_DIR = re.compile(r'"installdir"\s+"([^"]+)"', re.IGNORECASE)


def exe_path(root: Path) -> Path:
    return root / PROJECT_DIR / "Binaries" / "Win64" / GAME_EXE


def validate_root(path: Path | str) -> Path | None:
    """Return the install root containing the game project, or ``None``.

    Accepts either the Steam install directory (the folder containing
    ``PUKEY_GODDESS_SHOT_TRICK/``) or the inner project folder.
    """
    root = Path(path).expanduser()
    if not exe_path(root).is_file():
        inner = root / "Binaries" / "Win64" / GAME_EXE
        if inner.is_file() and root.name.casefold() == PROJECT_DIR.casefold():
            root = root.parent
        else:
            return None
    return root.resolve()


def _home() -> Path:
    return Path.home()


def _windows_steam_roots() -> list[Path]:
    roots: list[Path] = []
    try:
        import winreg  # type: ignore[import-not-found]
    except ImportError:
        winreg = None
    if winreg is not None:
        for hive, key_name in (
            (winreg.HKEY_CURRENT_USER, r"Software\Valve\Steam"),
            (winreg.HKEY_LOCAL_MACHINE, r"SOFTWARE\WOW6432Node\Valve\Steam"),
        ):
            try:
                with winreg.OpenKey(hive, key_name) as key:
                    value, _ = winreg.QueryValueEx(key, "SteamPath")
                    if value:
                        roots.append(Path(value))
            except OSError:
                pass
    for env in ("ProgramFiles(x86)", "ProgramFiles"):
        value = os.environ.get(env)
        if value:
            roots.append(Path(value) / "Steam")
    roots.append(Path("C:/Program Files (x86)/Steam"))
    return roots


def steam_roots() -> list[Path]:
    """Likely Steam roots in priority order, without duplicates."""
    env = os.environ.get("STEAM_PATH") or os.environ.get("STEAM_ROOT")
    candidates: list[Path] = [Path(env)] if env else []

    if platform.system() == "Windows":
        candidates.extend(_windows_steam_roots())
    elif platform.system() == "Darwin":
        candidates.append(_home() / "Library" / "Application Support" / "Steam")
    else:
        home = _home()
        candidates.extend(
            [
                home / ".steam" / "steam",
                home / ".steam" / "root",
                home / ".local" / "share" / "Steam",
                home / ".var" / "app" / "com.valvesoftware.Steam" / ".local" / "share" / "Steam",
                home / ".var" / "app" / "com.valvesoftware.Steam" / ".steam" / "steam",
                home / "snap" / "steam" / "common" / ".local" / "share" / "Steam",
                home / "snap" / "steam" / "common" / ".steam" / "steam",
                Path("/usr/local/share/Steam"),
                Path("/usr/share/steam"),
            ]
        )

    roots: list[Path] = []
    seen: set[Path] = set()
    for candidate in candidates:
        try:
            if not candidate.expanduser().is_dir():
                continue
            key = candidate.expanduser().resolve()
        except OSError:
            continue
        if key not in seen:
            seen.add(key)
            roots.append(key)
    return roots


def _libraries(steam_root: Path) -> list[Path]:
    libraries = [steam_root]
    library_file = steam_root / "steamapps" / "libraryfolders.vdf"
    try:
        text = library_file.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return libraries
    for match in _LIBRARY_PATH.finditer(text):
        path = Path(match.group(1).replace("\\\\", "\\"))
        if path.is_dir() and path not in libraries:
            libraries.append(path)
    return libraries


def find_game_dirs() -> list[Path]:
    """Return every valid game install found through Steam or the environment."""
    found: list[Path] = []
    seen: set[Path] = set()

    def add(path: Path | str | None) -> None:
        if not path:
            return
        valid = validate_root(path)
        if valid and valid not in seen:
            seen.add(valid)
            found.append(valid)

    add(os.environ.get("PANDEMONIUM_GAME_DIR") or os.environ.get("PNDM_GAME_ROOT"))

    for root in steam_roots():
        for library in _libraries(root):
            apps = library / "steamapps"
            manifest = apps / f"appmanifest_{APP_ID}.acf"
            install_dirs: list[str] = []
            try:
                text = manifest.read_text(encoding="utf-8", errors="replace")
            except OSError:
                text = ""
            if text:
                install_dirs.extend(match.group(1) for match in _INSTALL_DIR.finditer(text))
            if not install_dirs:
                install_dirs.extend(GAME_NAMES)
            for install_dir in install_dirs:
                add(apps / "common" / install_dir)
    return found


def find_game_dir() -> Path | None:
    """Return the first detected install, if any."""
    games = find_game_dirs()
    return games[0] if games else None
