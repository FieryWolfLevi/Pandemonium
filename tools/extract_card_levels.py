#!/usr/bin/env python3
"""Extract pixels shared by a strict majority of cards at each level.

Creates LEVEL1.png through LEVEL4.png in the search root. Run from the Card
directory, or pass assets_export (or another search root):
    python3 tools/extract_card_levels.py [root]
"""

import argparse
from collections.abc import Iterator
from contextlib import ExitStack
import re
import sys
from pathlib import Path

from PIL import Image


LEVEL_PATTERN = re.compile(r".+_LEVEL(?P<level>[1-4])\.png$", re.IGNORECASE)
LEVELS = ("1", "2", "3", "4")
PIXEL_TOLERANCE = 4


def iter_pixel_bytes(data: bytes) -> Iterator[bytes]:
    return (data[offset:offset + 4] for offset in range(0, len(data), 4))


def shared_pixels(images: list[Image.Image]) -> Image.Image:
    """Keep majority-matching pixels, allowing minor channel-level variation."""
    rgba_images = [image.convert("RGBA") for image in images]
    reference = rgba_images[0]
    if any(image.size != reference.size for image in rgba_images[1:]):
        raise ValueError("all images must have identical dimensions")

    required_matches = len(rgba_images) // 2 + 1
    pixel_bytes = [image.tobytes() for image in rgba_images]
    pixels = zip(*(iter_pixel_bytes(data) for data in pixel_bytes))
    result_pixels = []
    for pixel_values in pixels:
        values = [tuple(pixel) for pixel in pixel_values]
        center = tuple(
            sorted(pixel[channel] for pixel in values)[len(values) // 2]
            for channel in range(4)
        )
        matching = [
            pixel
            for pixel in values
            if all(
                abs(pixel[channel] - center[channel]) <= PIXEL_TOLERANCE
                for channel in range(4)
            )
        ]
        if len(matching) >= required_matches:
            result_pixels.append(
                tuple(
                    sorted(pixel[channel] for pixel in matching)[len(matching) // 2]
                    for channel in range(4)
                )
            )
        else:
            result_pixels.append((0, 0, 0, 0))

    result = Image.new("RGBA", reference.size)
    result.putdata(result_pixels)
    return result


def process(root: Path) -> int:
    groups: dict[str, list[Path]] = {level: [] for level in LEVELS}
    for path in root.rglob("*"):
        if path.suffix.casefold() != ".png":
            continue
        match = LEVEL_PATTERN.fullmatch(path.name)
        if match:
            groups[match.group("level")].append(path)

    if not any(groups.values()):
        print(f"No matching LEVEL1–LEVEL4 PNGs found under {root}", file=sys.stderr)
        return 1

    errors = 0
    for level, files in groups.items():
        if not files:
            print(f"No cards found for LEVEL{level}; skipping", file=sys.stderr)
            continue

        try:
            with ExitStack() as stack:
                opened_images = [stack.enter_context(Image.open(path)) for path in files]
                result = shared_pixels(opened_images)
            output = root / f"LEVEL{level}.png"
            result.save(output)
            print(output)
        except (OSError, ValueError) as error:
            print(f"Failed LEVEL{level}: {error}", file=sys.stderr)
            errors += 1

    return 1 if errors else 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "root",
        nargs="?",
        type=Path,
        default=Path.cwd(),
        help="directory to scan recursively (default: current directory)",
    )
    args = parser.parse_args()
    root = args.root.resolve()
    if not root.is_dir():
        parser.error(f"not a directory: {root}")
    return process(root)


if __name__ == "__main__":
    raise SystemExit(main())
