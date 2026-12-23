#!/usr/bin/env python3
"""Extract all reference images for drawing PirateSpeak overlays in one command.

Produces:
  - Deduplicated key frames from reference .mp4 clips under krita_frames/<clip>/
  - Static & flipbook PNG references under krita_frames/PNG_Overlays/ (with png_manifest.json)

Usage:
  python3 tools/extract_overlays.py
  python3 tools/extract_overlays.py --input <path-to-Movie/Fam> --png-input <path-to-Fam/Texture>
"""

from __future__ import annotations

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import overlay_frames


if __name__ == "__main__":
    raise SystemExit(overlay_frames.main(["extract", *sys.argv[1:]]))
