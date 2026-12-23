#!/usr/bin/env python3
"""Build all drawn PirateSpeak overlays into overlays/ in one command.

Produces:
  - Zero-latency #00FF00 green-screen .mp4 clips under overlays/Content/Bacchus/Movie/Fam/
  - Edited transparent RGBA PNGs under overlays/Content/Bacchus/Art/Character/Fam/Texture/
    (untouched original reference PNGs are automatically skipped via SHA-256)

Usage:
  python3 tools/build_overlays.py
  python3 tools/build_overlays.py --bg 0,255,0 --crf 18
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import overlay_frames


if __name__ == "__main__":
    raise SystemExit(overlay_frames.main(["build", *sys.argv[1:]]))
