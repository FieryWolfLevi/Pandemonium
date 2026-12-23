#!/usr/bin/env python3
"""Split Femme .mp4 clips into unique Krita reference frames and reassemble overlay .mp4s.

Default paths (relative to this script's parent mod folder):
  --input   ../krita_reference/Content/Bacchus/Movie/Fam
  --frames  ../krita_frames
  --output  ../overlays/Content/Bacchus/Movie/Fam

Workflow:
  1. Extract unique/changed frames into one folder per clip:
       python3 tools/overlay_frames.py extract
  2. In Krita, open krita_frames/<clip>/ref_0001.png (etc.), draw your additions on a
     transparent layer above it, hide the reference layer, and export as:
       krita_frames/<clip>/overlay_0001.png   (RGBA PNG, transparent background)
     You only need to draw the unique frames — held and repeated loop frames are
     mapped back automatically from manifest.json.
  3. Reassemble #00FF00 green-screen overlay .mp4s matching exact resolution, fps & frame count:
       python3 tools/overlay_frames.py build
  4. Check progress or render a visual composite preview:
       python3 tools/overlay_frames.py stats
       python3 tools/overlay_frames.py preview --clip STANDBY_A_TYPEA_01
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any

import numpy as np
from PIL import Image

SCRIPT_DIR = Path(__file__).resolve().parent
MOD_DIR = SCRIPT_DIR.parent
DEFAULT_INPUT = MOD_DIR / "krita_reference" / "Content" / "Bacchus" / "Movie" / "Fam"
DEFAULT_PNG_INPUT = MOD_DIR / "krita_reference" / "Content" / "Bacchus" / "Art" / "Character" / "Fam" / "Texture"
DEFAULT_FRAMES = MOD_DIR / "krita_frames"
DEFAULT_OUTPUT = MOD_DIR / "overlays" / "Content" / "Bacchus" / "Movie" / "Fam"

ANALYSIS_W = 320
ANALYSIS_H = 180
RAM_CACHE_LIMIT = 32


def parse_bg(text: str) -> tuple[int, int, int]:
    parts = [p.strip() for p in text.split(",")]
    if len(parts) != 3:
        raise argparse.ArgumentTypeError(f"Expected R,G,B (got {text!r})")
    vals = []
    for p in parts:
        v = int(p)
        if not (0 <= v <= 255):
            raise argparse.ArgumentTypeError(f"RGB component out of range 0..255: {v}")
        vals.append(v)
    return (vals[0], vals[1], vals[2])


def parse_fps(rate_str: str) -> tuple[int, int]:
    if "/" in rate_str:
        num_s, den_s = rate_str.split("/", 1)
        num, den = int(num_s), int(den_s)
        if den <= 0 or num <= 0:
            raise ValueError(f"Invalid frame rate: {rate_str}")
        return num, den
    val = float(rate_str)
    if val <= 0:
        raise ValueError(f"Invalid frame rate: {rate_str}")
    return round(val * 1000), 1000


def probe_video(path: Path) -> dict[str, Any]:
    out = subprocess.check_output(
        [
            "ffprobe",
            "-v",
            "error",
            "-select_streams",
            "v:0",
            "-show_entries",
            "stream=width,height,r_frame_rate,nb_frames",
            "-of",
            "json",
            str(path),
        ],
        text=True,
    )
    data = json.loads(out)
    streams = data.get("streams") or []
    if not streams:
        raise RuntimeError(f"No video stream found in {path}")
    s = streams[0]
    fps_num, fps_den = parse_fps(str(s["r_frame_rate"]))
    return {
        "width": int(s["width"]),
        "height": int(s["height"]),
        "fps_num": fps_num,
        "fps_den": fps_den,
        "nb_frames": int(s["nb_frames"]) if s.get("nb_frames") not in (None, "N/A", "") else None,
    }


def decode_analysis_frames(path: Path) -> np.ndarray:
    raw = subprocess.check_output(
        [
            "ffmpeg",
            "-v",
            "error",
            "-i",
            str(path),
            "-vf",
            f"scale={ANALYSIS_W}:{ANALYSIS_H}",
            "-f",
            "rawvideo",
            "-pix_fmt",
            "rgb24",
            "-",
        ]
    )
    frame_bytes = ANALYSIS_W * ANALYSIS_H * 3
    if len(raw) == 0 or len(raw) % frame_bytes != 0:
        raise RuntimeError(f"Unexpected decoded frame buffer size ({len(raw)}) for {path}")
    n = len(raw) // frame_bytes
    return np.frombuffer(raw, dtype=np.uint8).reshape((n, ANALYSIS_H, ANALYSIS_W, 3)).astype(np.int16)


def deduplicate_frames(
    frames: np.ndarray,
    mode: str,
    pixel_diff: int,
    frac_diff: float,
) -> tuple[list[int], list[int]]:
    """Return (unique_source_frames_0based, frame_map_1based)."""
    n = int(frames.shape[0])
    if n == 0:
        return [], []

    unique_indices: list[int] = [0]
    bank: list[np.ndarray] = [frames[0]]
    frame_map: list[int] = [1]

    for i in range(1, n):
        cur = frames[i]
        matched_id: int | None = None
        if mode == "consecutive":
            diff_frac = float((np.abs(cur - bank[-1]).max(axis=2) > pixel_diff).mean())
            if diff_frac <= frac_diff:
                matched_id = len(bank)
        else:
            for uid_0, ref in enumerate(bank):
                diff_frac = float((np.abs(cur - ref).max(axis=2) > pixel_diff).mean())
                if diff_frac <= frac_diff:
                    matched_id = uid_0 + 1
                    break

        if matched_id is not None:
            frame_map.append(matched_id)
        else:
            bank.append(cur)
            unique_indices.append(i)
            frame_map.append(len(bank))

    return unique_indices, frame_map


def extract_selected_frames(video_path: Path, out_dir: Path, unique_indices: list[int]) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    for old in out_dir.glob("ref_*.png"):
        old.unlink()

    expr = "+".join(f"eq(n\\,{idx})" for idx in unique_indices)
    out_pattern = str(out_dir / "ref_%04d.png")
    subprocess.check_call(
        [
            "ffmpeg",
            "-y",
            "-v",
            "error",
            "-i",
            str(video_path),
            "-vf",
            f"select='{expr}'",
            "-fps_mode",
            "passthrough",
            out_pattern,
        ]
    )
    extracted = sorted(out_dir.glob("ref_*.png"))
    if len(extracted) != len(unique_indices):
        raise RuntimeError(
            f"Expected {len(unique_indices)} extracted frames for {video_path.name}, got {len(extracted)}"
        )


def matches_clip(rel: str, clip_filter: str | None) -> bool:
    if not clip_filter:
        return True
    return clip_filter.lower() in rel.lower()


def cmd_extract(args: argparse.Namespace) -> int:
    in_root = Path(args.input).resolve()
    frames_root = Path(args.frames).resolve()
    if not in_root.is_dir():
        print(f"ERROR: input directory not found: {in_root}", file=sys.stderr)
        return 1

    mp4s = sorted(in_root.rglob("*.mp4"))
    selected = [p for p in mp4s if matches_clip(p.relative_to(in_root).as_posix(), args.clip)]
    if not selected:
        print(f"No .mp4 files matched in {in_root}", file=sys.stderr)
        return 1

    total_raw = 0
    total_unique = 0
    extracted_clips = 0
    skipped_clips = 0

    print(f"Extracting {len(selected)} clip(s) (mode={args.mode}, pixel_diff={args.pixel_diff}, frac_diff={args.frac_diff})...")
    for mp4 in selected:
        rel = mp4.relative_to(in_root).as_posix()
        clip_dir = frames_root / Path(rel).with_suffix("")
        manifest_path = clip_dir / "manifest.json"

        if manifest_path.exists() and not args.overwrite:
            meta = json.loads(manifest_path.read_text(encoding="utf-8"))
            total_raw += int(meta["total_frames"])
            total_unique += int(meta["unique_count"])
            skipped_clips += 1
            print(f"  skip {rel} (already extracted: {meta['total_frames']} -> {meta['unique_count']})")
            continue

        if manifest_path.exists() and args.overwrite and not args.force:
            alpha_refs = [p for p in sorted(clip_dir.glob("ref_*.png")) if png_has_alpha(p)]
            if alpha_refs:
                print(
                    f"ERROR: refusing to overwrite {clip_dir} — found {len(alpha_refs)} transparent "
                    f"ref_*.png overlay frame(s) (e.g. {alpha_refs[0].name}). Pass --force to override.",
                    file=sys.stderr,
                )
                return 1

        info = probe_video(mp4)
        arr = decode_analysis_frames(mp4)
        total_frames = int(arr.shape[0])
        if total_frames == 0:
            raise RuntimeError(f"Decoded 0 frames from {mp4}")

        unique_indices, frame_map = deduplicate_frames(arr, args.mode, args.pixel_diff, args.frac_diff)
        extract_selected_frames(mp4, clip_dir, unique_indices)

        manifest = {
            "source_rel": rel,
            "width": info["width"],
            "height": info["height"],
            "fps_num": info["fps_num"],
            "fps_den": info["fps_den"],
            "total_frames": total_frames,
            "unique_count": len(unique_indices),
            "dedup_mode": args.mode,
            "pixel_diff": args.pixel_diff,
            "frac_diff": args.frac_diff,
            "unique_source_frames": unique_indices,
            "frame_map": frame_map,
        }
        manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

        total_raw += total_frames
        total_unique += len(unique_indices)
        extracted_clips += 1
        pct = 100.0 * (1.0 - len(unique_indices) / total_frames)
        print(f"  ok   {rel}  {info['width']}x{info['height']}@{info['fps_num']}/{info['fps_den']}  {total_frames:3d} -> {len(unique_indices):2d} unique (-{pct:.0f}%)")

    pct_all = 100.0 * (1.0 - total_unique / total_raw) if total_raw else 0.0
    print(
        f"\nDone: {extracted_clips} extracted, {skipped_clips} skipped | "
        f"{total_raw} total frames -> {total_unique} unique frames (-{pct_all:.1f}%)"
    )
    png_input = Path(args.png_input).resolve()
    if not args.clip and png_input.is_dir():
        rc = extract_png_overlays(png_input, frames_root, args.overwrite, args.force, args.include_trick)
        if rc != 0:
            return rc
    print(f"Frames folder: {frames_root}")
    return 0


def extract_png_overlays(
    png_input: Path,
    frames_root: Path,
    overwrite: bool,
    force: bool,
    include_trick: bool,
) -> int:
    dst_base = frames_root / "PNG_Overlays"
    manifest_path = dst_base / "png_manifest.json"
    dst_base.mkdir(parents=True, exist_ok=True)

    existing_orig: dict[str, str] = {}
    if manifest_path.is_file():
        old = json.loads(manifest_path.read_text(encoding="utf-8"))
        for item in old.get("files", []):
            existing_orig[str(item["rel"])] = str(item["orig_sha256"])

    entries: list[dict[str, Any]] = []
    copied = 0
    skipped = 0
    for subdir in sorted(png_input.iterdir()):
        if not subdir.is_dir():
            continue
        if subdir.name == "T_FAM_TRICK" and not include_trick:
            continue
        for src in sorted(subdir.rglob("*.png")):
            rel = src.relative_to(png_input).as_posix()
            orig_sha = sha256_file(src)
            dst = dst_base / rel
            if dst.exists():
                cur_sha = sha256_file(dst)
                ref_sha = existing_orig.get(rel, orig_sha)
                is_edited = cur_sha != ref_sha
                if overwrite:
                    if is_edited and not force:
                        print(
                            f"ERROR: refusing to overwrite edited PNG overlay {dst}. Pass --force to override.",
                            file=sys.stderr,
                        )
                        return 1
                    shutil.copy2(src, dst)
                    copied += 1
                else:
                    skipped += 1
            else:
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, dst)
                copied += 1
            with Image.open(src) as im:
                w, h = im.size
            entries.append({
                "rel": rel,
                "orig_sha256": orig_sha,
                "width": w,
                "height": h,
            })

    manifest = {
        "target_prefix": "Content/Bacchus/Art/Character/Fam/Texture",
        "count": len(entries),
        "files": entries,
    }
    manifest_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"PNG overlays: {copied} copied, {skipped} skipped ({len(entries)} tracked in PNG_Overlays/png_manifest.json)")
    return 0


def png_has_alpha(path: Path) -> bool:
    with Image.open(path) as im:
        return im.mode in ("RGBA", "LA", "PA") or (im.mode == "P" and "transparency" in im.info)


def resolve_clip_source(clip_dir: Path, source: str) -> str | None:
    if source == "overlay":
        return "overlay" if any(clip_dir.glob("overlay_*.png")) else None
    if source == "ref":
        return "ref" if any(clip_dir.glob("ref_*.png")) else None
    # source == "auto"
    if any(clip_dir.glob("overlay_*.png")):
        return "overlay"
    refs = sorted(clip_dir.glob("ref_*.png"))
    if refs and png_has_alpha(refs[0]):
        return "ref"
    return None


def load_overlay_rgb_bytes(
    overlay_path: Path | None,
    width: int,
    height: int,
    bg: tuple[int, int, int],
) -> bytes:
    if overlay_path is None or not overlay_path.exists():
        return bytes(bg) * (width * height)

    with Image.open(overlay_path) as im:
        has_alpha = im.mode in ("RGBA", "LA", "PA") or (im.mode == "P" and "transparency" in im.info)
        if im.size != (width, height):
            print(
                f"    WARN: {overlay_path.name} is {im.size[0]}x{im.size[1]}, resizing to {width}x{height}",
                file=sys.stderr,
            )
            im = im.resize((width, height), Image.Resampling.LANCZOS)
        if has_alpha:
            canvas = Image.new("RGBA", (width, height), (*bg, 255))
            rgba = im.convert("RGBA")
            comp = Image.alpha_composite(canvas, rgba).convert("RGB")
            return comp.tobytes()
        return im.convert("RGB").tobytes()


def iter_manifests(frames_root: Path, clip_filter: str | None) -> list[tuple[Path, dict[str, Any]]]:
    items: list[tuple[Path, dict[str, Any]]] = []
    for mp in sorted(frames_root.rglob("manifest.json")):
        meta = json.loads(mp.read_text(encoding="utf-8"))
        if matches_clip(meta.get("source_rel", ""), clip_filter):
            items.append((mp.parent, meta))
    return items


def build_clip(
    clip_dir: Path,
    meta: dict[str, Any],
    out_path: Path,
    crf: int,
    bg: tuple[int, int, int],
    prefix: str = "overlay",
) -> int:
    width = int(meta["width"])
    height = int(meta["height"])
    fps_num = int(meta["fps_num"])
    fps_den = int(meta["fps_den"])
    unique_count = int(meta["unique_count"])
    frame_map: list[int] = [int(x) for x in meta["frame_map"]]

    missing: list[int] = []
    for uid in range(1, unique_count + 1):
        if not (clip_dir / f"{prefix}_{uid:04d}.png").exists():
            missing.append(uid)
    if missing:
        print(
            f"    note: {len(missing)}/{unique_count} {prefix} frame(s) missing; using solid key bg {bg} for them"
        )

    out_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        "ffmpeg",
        "-y",
        "-v",
        "error",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgb24",
        "-s",
        f"{width}x{height}",
        "-r",
        f"{fps_num}/{fps_den}",
        "-i",
        "-",
        "-c:v",
        "libx264",
        "-profile:v",
        "main",
        "-preset",
        "fast",
        "-tune",
        "zerolatency",
        "-g",
        "12",
        "-keyint_min",
        "12",
        "-bf",
        "0",
        "-pix_fmt",
        "yuv420p",
        "-crf",
        str(crf),
        "-movflags",
        "+faststart",
        str(out_path),
    ]

    use_disk_cache = unique_count > RAM_CACHE_LIMIT
    blank_bytes = bytes(bg) * (width * height)

    with tempfile.TemporaryDirectory(prefix="pndm_overlay_") as td:
        ram_cache: dict[int, bytes] = {}
        disk_cache: dict[int, Path] = {}
        for uid in range(1, unique_count + 1):
            ov_path = clip_dir / f"{prefix}_{uid:04d}.png"
            data = load_overlay_rgb_bytes(ov_path if ov_path.exists() else None, width, height, bg) if ov_path.exists() else blank_bytes
            if use_disk_cache:
                fp = Path(td) / f"u_{uid:04d}.rgb"
                if ov_path.exists():
                    fp.write_bytes(data)
                disk_cache[uid] = fp
            else:
                ram_cache[uid] = data

        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
        assert proc.stdin is not None
        try:
            for uid in frame_map:
                if use_disk_cache:
                    fp = disk_cache[uid]
                    proc.stdin.write(fp.read_bytes() if fp.exists() else blank_bytes)
                else:
                    proc.stdin.write(ram_cache[uid])
        finally:
            proc.stdin.close()
        rc = proc.wait()
        if rc != 0:
            raise RuntimeError(f"ffmpeg failed (exit {rc}) while encoding {out_path}")

    return len(frame_map)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def scan_png_overlays(frames_root: Path) -> tuple[str, list[dict[str, Any]]] | None:
    png_root = frames_root / "PNG_Overlays"
    manifest_path = png_root / "png_manifest.json"
    if not manifest_path.is_file():
        return None
    meta = json.loads(manifest_path.read_text(encoding="utf-8"))
    target_prefix = str(meta.get("target_prefix") or "Content/Bacchus/Art/Character/Fam/Texture").strip("/")
    results: list[dict[str, Any]] = []
    for item in meta.get("files", []):
        rel = str(item["rel"])
        orig_sha = str(item["orig_sha256"])
        fp = png_root / rel
        if not fp.exists():
            status = "deleted"
        elif sha256_file(fp) == orig_sha:
            status = "untouched"
        else:
            status = "edited"
        results.append({
            "rel": rel,
            "path": fp,
            "status": status,
            "width": item.get("width"),
            "height": item.get("height"),
        })
    return target_prefix, results


def cmd_build(args: argparse.Namespace) -> int:
    frames_root = Path(args.frames).resolve()
    out_root = Path(args.output).resolve()
    if not frames_root.is_dir():
        print(f"ERROR: frames directory not found: {frames_root}", file=sys.stderr)
        return 1

    items = iter_manifests(frames_root, args.clip)
    if not items:
        print(f"No manifest.json files matched under {frames_root}", file=sys.stderr)
        return 1

    built = 0
    skipped = 0
    for clip_dir, meta in items:
        rel = meta["source_rel"]
        prefix = resolve_clip_source(clip_dir, args.source)
        if prefix is None and not args.all:
            skipped += 1
            continue

        out_path = out_root / rel
        used_prefix = prefix or "overlay"
        print(f"  build {rel} [{used_prefix}_*.png] -> {out_path}")
        n = build_clip(clip_dir, meta, out_path, args.crf, args.bg, prefix=used_prefix)
        size_kb = out_path.stat().st_size / 1024.0
        print(f"    ok   {n} frames, {size_kb:.1f} KiB")
        built += 1

        if args.preview_dir:
            if used_prefix == "ref":
                print(
                    f"    WARN: skipping preview for {rel} (ref_*.png holds the overlay, not the base frame)",
                    file=sys.stderr,
                )
            else:
                prev_path = Path(args.preview_dir).resolve() / rel
                build_preview_clip(clip_dir, meta, prev_path, args.crf)

    png_copied = 0
    png_skipped = 0
    png_scan = scan_png_overlays(frames_root)
    if png_scan is not None and not args.clip:
        target_prefix, png_items = png_scan
        overlays_mod_root = MOD_DIR / "overlays"
        for item in png_items:
            if item["status"] != "edited":
                png_skipped += 1
                continue
            src_png: Path = item["path"]
            if not png_has_alpha(src_png):
                print(f"    WARN: PNG overlay {item['rel']} has no alpha channel (may draw opaque box)", file=sys.stderr)
            dst_png = overlays_mod_root / target_prefix / item["rel"]
            dst_png.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(src_png, dst_png)
            png_copied += 1
        print(f"PNG overlays: {png_copied} edited copied, {png_skipped} untouched/deleted skipped.")

    print(f"\nDone: {built} overlay .mp4(s) built, {skipped} untouched clip(s) skipped.")
    return 0


def build_preview_clip(clip_dir: Path, meta: dict[str, Any], out_path: Path, crf: int) -> int:
    width = int(meta["width"])
    height = int(meta["height"])
    fps_num = int(meta["fps_num"])
    fps_den = int(meta["fps_den"])
    unique_count = int(meta["unique_count"])
    frame_map: list[int] = [int(x) for x in meta["frame_map"]]

    out_path.parent.mkdir(parents=True, exist_ok=True)
    cmd = [
        "ffmpeg",
        "-y",
        "-v",
        "error",
        "-f",
        "rawvideo",
        "-pix_fmt",
        "rgb24",
        "-s",
        f"{width}x{height}",
        "-r",
        f"{fps_num}/{fps_den}",
        "-i",
        "-",
        "-c:v",
        "libx264",
        "-profile:v",
        "main",
        "-preset",
        "fast",
        "-tune",
        "zerolatency",
        "-g",
        "12",
        "-keyint_min",
        "12",
        "-bf",
        "0",
        "-pix_fmt",
        "yuv420p",
        "-crf",
        str(crf),
        "-movflags",
        "+faststart",
        str(out_path),
    ]
    use_disk_cache = unique_count > RAM_CACHE_LIMIT
    with tempfile.TemporaryDirectory(prefix="pndm_prev_") as td:
        ram_cache: dict[int, bytes] = {}
        disk_cache: dict[int, Path] = {}
        for uid in range(1, unique_count + 1):
            ref_path = clip_dir / f"ref_{uid:04d}.png"
            ov_path = clip_dir / f"overlay_{uid:04d}.png"
            with Image.open(ref_path) as ref_im:
                base = ref_im.convert("RGBA")
                if base.size != (width, height):
                    base = base.resize((width, height), Image.Resampling.LANCZOS)
                if ov_path.exists():
                    with Image.open(ov_path) as ov_im:
                        ov = ov_im.convert("RGBA")
                        if ov.size != (width, height):
                            ov = ov.resize((width, height), Image.Resampling.LANCZOS)
                        base = Image.alpha_composite(base, ov)
                data = base.convert("RGB").tobytes()
            if use_disk_cache:
                fp = Path(td) / f"p_{uid:04d}.rgb"
                fp.write_bytes(data)
                disk_cache[uid] = fp
            else:
                ram_cache[uid] = data

        proc = subprocess.Popen(cmd, stdin=subprocess.PIPE)
        assert proc.stdin is not None
        try:
            for uid in frame_map:
                proc.stdin.write(disk_cache[uid].read_bytes() if use_disk_cache else ram_cache[uid])
        finally:
            proc.stdin.close()
        rc = proc.wait()
        if rc != 0:
            raise RuntimeError(f"ffmpeg failed (exit {rc}) while encoding preview {out_path}")

    return len(frame_map)


def cmd_preview(args: argparse.Namespace) -> int:
    frames_root = Path(args.frames).resolve()
    items = iter_manifests(frames_root, args.clip)
    if not items:
        print(f"No manifest.json matched --clip {args.clip!r}", file=sys.stderr)
        return 1
    if len(items) > 1 and args.out:
        print(f"ERROR: --out requires a single matching clip (matched {len(items)})", file=sys.stderr)
        return 1

    for clip_dir, meta in items:
        rel = meta["source_rel"]
        out_path = Path(args.out).resolve() if args.out else Path("/tmp/piratespeak_preview") / rel
        n = build_preview_clip(clip_dir, meta, out_path, args.crf)
        print(f"  preview {rel} -> {out_path} ({n} frames, {out_path.stat().st_size / 1024.0:.1f} KiB)")
    return 0


def cmd_stats(args: argparse.Namespace) -> int:
    frames_root = Path(args.frames).resolve()
    items = iter_manifests(frames_root, args.clip)
    if not items:
        print(f"No manifest.json files found under {frames_root}", file=sys.stderr)
        return 1

    complete = 0
    partial = 0
    untouched = 0
    tot_raw = 0
    tot_uniq = 0
    tot_drawn = 0

    for clip_dir, meta in items:
        rel = meta["source_rel"]
        uniq = int(meta["unique_count"])
        raw = int(meta["total_frames"])
        prefix = resolve_clip_source(clip_dir, args.source)
        drawn = (
            sum(1 for uid in range(1, uniq + 1) if (clip_dir / f"{prefix}_{uid:04d}.png").exists())
            if prefix is not None
            else 0
        )
        tot_raw += raw
        tot_uniq += uniq
        tot_drawn += drawn
        if prefix is None or drawn == 0:
            untouched += 1
        elif drawn == uniq:
            complete += 1
            print(f"  DONE    {rel} ({drawn}/{uniq}, source={prefix})")
        else:
            partial += 1
            blank = uniq - drawn
            print(f"  PARTIAL {rel} ({drawn}/{uniq}, {blank} blank, source={prefix})")

    pct = 100.0 * (1.0 - tot_uniq / tot_raw) if tot_raw else 0.0
    print(
        f"\nClips: {len(items)} total ({complete} done, {partial} partial, {untouched} untouched)\n"
        f"Frames: {tot_raw} original -> {tot_uniq} unique (-{pct:.1f}%) | {tot_drawn}/{tot_uniq} drawn"
    )
    png_scan = scan_png_overlays(frames_root)
    if png_scan is not None and not args.clip:
        _, png_items = png_scan
        n_edit = sum(1 for x in png_items if x["status"] == "edited")
        n_untouched = sum(1 for x in png_items if x["status"] == "untouched")
        n_deleted = sum(1 for x in png_items if x["status"] == "deleted")
        print(
            f"PNG overlays: {len(png_items)} total "
            f"({n_edit} edited, {n_untouched} untouched, {n_deleted} deleted)"
        )
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Split unique MP4 frames for Krita and rebuild green-screen overlay MP4s.")
    sub = p.add_subparsers(dest="command", required=True)

    pe = sub.add_parser("extract", help="Extract unique/changed frames from reference MP4s.")
    pe.add_argument("--input", default=str(DEFAULT_INPUT), help="Folder containing reference .mp4 files")
    pe.add_argument("--frames", default=str(DEFAULT_FRAMES), help="Destination folder for per-clip frame folders")
    pe.add_argument("--clip", default=None, help="Only process clips whose relative path contains this substring")
    pe.add_argument("--mode", choices=["global", "consecutive"], default="global",
                    help="Deduplication mode: 'global' merges held + repeated loop frames (default); 'consecutive' merges held runs only")
    pe.add_argument("--pixel-diff", type=int, default=20, help="Per-channel difference threshold (0..255, default 20)")
    pe.add_argument("--frac-diff", type=float, default=0.001, help="Fraction of pixels that must differ (default 0.001)")
    pe.add_argument("--overwrite", action="store_true", help="Re-extract clips that already have manifest.json")
    pe.add_argument("--force", action="store_true", help="Allow --overwrite even when existing ref_*.png or PNG_Overlays files have been edited")
    pe.add_argument("--png-input", default=str(DEFAULT_PNG_INPUT), help="Folder containing static/flipbook reference PNG folders")
    pe.add_argument("--include-trick", action="store_true", help="Also include T_FAM_TRICK/ FX sprites in PNG_Overlays/")
    pe.set_defaults(func=cmd_extract)

    pb = sub.add_parser("build", help="Reassemble overlay_*.png (or transparent ref_*.png) frames into #00FF00 green-screen overlay .mp4s.")
    pb.add_argument("--frames", default=str(DEFAULT_FRAMES), help="Folder containing extracted per-clip folders")
    pb.add_argument("--output", default=str(DEFAULT_OUTPUT), help="Destination folder for overlay .mp4 files")
    pb.add_argument("--clip", default=None, help="Only build clips whose relative path contains this substring")
    pb.add_argument("--source", choices=["auto", "overlay", "ref"], default="auto",
                    help="Overlay frame source: 'auto' prefers overlay_*.png, else transparent ref_*.png (default)")
    pb.add_argument("--all", action="store_true", help="Also build untouched clips as solid green-screen videos")
    pb.add_argument("--crf", type=int, default=20, help="libx264 CRF quality (default 20)")
    pb.add_argument("--bg", type=parse_bg, default=(0, 255, 0), help="Chroma-key background R,G,B (default 0,255,0)")
    pb.add_argument("--preview-dir", default=None, help="Optionally write composite preview .mp4s here too")
    pb.set_defaults(func=cmd_build)

    pp = sub.add_parser("preview", help="Composite overlay_*.png over ref_*.png into a preview .mp4.")
    pp.add_argument("--frames", default=str(DEFAULT_FRAMES), help="Folder containing extracted per-clip folders")
    pp.add_argument("--clip", required=True, help="Substring selecting clip(s) to preview")
    pp.add_argument("--out", default=None, help="Output file path (single clip only; default /tmp/piratespeak_preview/...)")
    pp.add_argument("--crf", type=int, default=20, help="libx264 CRF quality (default 20)")
    pp.set_defaults(func=cmd_preview)

    ps = sub.add_parser("stats", help="Show drawing progress across extracted clips.")
    ps.add_argument("--frames", default=str(DEFAULT_FRAMES), help="Folder containing extracted per-clip folders")
    ps.add_argument("--clip", default=None, help="Only count clips whose relative path contains this substring")
    ps.add_argument("--source", choices=["auto", "overlay", "ref"], default="auto",
                    help="Overlay frame source: 'auto' prefers overlay_*.png, else transparent ref_*.png (default)")
    ps.set_defaults(func=cmd_stats)

    return p


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return args.func(args)


if __name__ == "__main__":
    raise SystemExit(main())
