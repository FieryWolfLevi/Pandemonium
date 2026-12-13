#!/usr/bin/env python3
"""Forwarding shim for modders-tools/localization/locale_pack.py."""
from __future__ import annotations

import importlib.util
import pathlib
import sys

_TARGET = pathlib.util if False else pathlib.Path(__file__).resolve().parent.parent / "modders-tools" / "localization" / "locale_pack.py"
if str(_TARGET.parent) not in sys.path:
    sys.path.insert(0, str(_TARGET.parent))
_SPEC = importlib.util.spec_from_file_location(__name__, _TARGET)
assert _SPEC and _SPEC.loader
_MOD = importlib.util.module_from_spec(_SPEC)
sys.modules[__name__] = _MOD
_SPEC.loader.exec_module(_MOD)
