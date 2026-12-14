#!/usr/bin/env python3
"""Convert legacy-format cooked Unreal assets (.uasset/.uexp/.ubulk, as produced by retoc to-legacy)
into typical files.  Pure stdlib + Pillow + numpy.  Used by pak_extract.py; can also be run alone:

    tools/ue_convert.py <legacy tree> -o <out tree> [--keep-raw]

Supported (UE 5.x, PCD3D_SM5 cooked, unversioned properties):
  Texture2D / TextureCube -> .png   (DXT1/3/5, BC4, BC5, BC6H, BC7 via Pillow's DDS decoder;
                                     B8G8R8A8, R8G8B8A8, G8, G16, FloatRGBA, A32B32G32R32F, R16F, ... via numpy)
        * largest stored mip only; BC5 (normal maps): the file stores X,Y in R,G and Z is reconstructed
          into B (z = sqrt(1-x^2-y^2)); HDR formats are clipped to 0..1 (8-bit PNG); G16 -> 16-bit PNG;
          cubemaps -> one horizontal strip of the six faces (+X -X +Y -Y +Z -Z).
        * No gamma conversion is done (the sRGB flag lives in unversioned properties and is ignored).
  SoundWave (Bink Audio) -> .wav via vgmstream-cli (modders-tools/vgmstream, $PANDEMONIUM_VGMSTREAM/$VGMSTREAM,
                                     third_party/vgmstream, or PATH; the cooked payload is Epic's 'UEBA' container,
                                     decoded by its BINKA codec). Without a vgmstream binary it falls back to
                                     .binka (UEBA header + raw streamed chunks from .ubulk, playable by vgmstream/Foobar).
        * RIFF/Ogg payloads, if any, would be written as .wav/.ogg.
  FileMediaSource / FontFace -> wrapper dropped when the corresponding media exists.
  Player-level and staff-roll DataTables -> JSON keyed by row name, with values in serialized property order.
Unsupported packages, including meshes and tables with unknown row layouts, are preserved.
"""
from __future__ import annotations

import importlib.util
import io, json, os, re, shutil, struct, subprocess, sys, tempfile
try:
    import numpy as np
except ImportError:  # texture conversion stays disabled; callers keep textures raw
    np = None

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPO_ROOT = os.path.dirname(ROOT)
VGMSTREAM_DIR = os.path.join(ROOT, "vgmstream")
VGMSTREAM_NAMES = (
    ("vgmstream-cli.exe", "vgmstream-cli") if os.name == "nt" else ("vgmstream-cli", "vgmstream-cli.exe")
)
RAW_EXT = (".uasset", ".uexp", ".ubulk", ".uptnl")
PACKAGE_TAG = 0x9E2A83C1


def _expand_vgmstream_path(value):
    path = os.path.expandvars(os.path.expanduser(os.fspath(value)))
    if os.path.isdir(path):
        return [os.path.join(path, name) for name in VGMSTREAM_NAMES]
    return [path]


def vgmstream_candidates(hint=None):
    """Return the paths searched for vgmstream-cli, in priority order."""
    cands = []
    if hint:
        cands.extend(_expand_vgmstream_path(hint))
    for var in ("PANDEMONIUM_VGMSTREAM", "VGMSTREAM"):
        env = os.environ.get(var)
        if env:
            cands.extend(_expand_vgmstream_path(env))
    for root in (
        VGMSTREAM_DIR,
        os.path.join(REPO_ROOT, "third_party", "vgmstream"),
        os.path.join(ROOT, "third_party", "vgmstream"),
    ):
        for name in VGMSTREAM_NAMES:
            cands.append(os.path.join(root, name))
    for name in VGMSTREAM_NAMES:
        found = shutil.which(name)
        if found:
            cands.append(found)
    return cands


def find_vgmstream(hint=None):
    """Path to a vgmstream-cli binary (or None)."""
    for c in vgmstream_candidates(hint):
        if c and os.path.isfile(c):
            return c
    return None


class Unsupported(Exception):
    pass


class MissingDependency(Unsupported):
    """Raised when numpy or Pillow is required but unavailable."""


CONVERSION_PACKAGES = ("numpy", "Pillow")


def missing_dependencies() -> list[str]:
    """Return pip package names needed for texture conversion but not importable."""
    missing: list[str] = []
    if np is None:
        missing.append("numpy")
    try:
        if importlib.util.find_spec("PIL") is None:
            missing.append("Pillow")
    except (ImportError, ValueError):
        missing.append("Pillow")
    return missing


def conversion_dependency_note() -> str | None:
    """One-line explanation for a missing texture-conversion dependency."""
    missing = missing_dependencies()
    if not missing:
        return None
    return (
        f"note: texture conversion is disabled; missing Python package(s): {', '.join(missing)}. "
        f"Install them with: {sys.executable} -m pip install {' '.join(CONVERSION_PACKAGES)}. "
        "Texture assets are kept raw."
    )


_DEPENDENCY_NOTE_PRINTED = False


def _announce_dependencies() -> None:
    global _DEPENDENCY_NOTE_PRINTED
    if _DEPENDENCY_NOTE_PRINTED:
        return
    _DEPENDENCY_NOTE_PRINTED = True
    note = conversion_dependency_note()
    if note:
        print(note, file=sys.stderr)


def _pillow():
    try:
        from PIL import Image
    except ImportError as exc:
        raise MissingDependency("Pillow") from exc
    return Image


# --------------------------------------------------------------------------------------------- package
class Asset:
    """Package summary + name map + import/export tables of a legacy cooked package."""

    def __init__(self, path):
        self.path = path
        base = os.path.splitext(path)[0]
        with open(path, "rb") as f:
            self.uasset = f.read()
        self.uexp = b""
        if os.path.exists(base + ".uexp"):
            with open(base + ".uexp", "rb") as f:
                self.uexp = f.read()
        self.ubulk = base + ".ubulk" if os.path.exists(base + ".ubulk") else None
        self.uptnl = base + ".uptnl" if os.path.exists(base + ".uptnl") else None
        b = self.uasset
        p = 0

        def u(f):
            nonlocal p
            v = struct.unpack_from("<" + f, b, p)
            p += struct.calcsize("<" + f)
            return v if len(v) > 1 else v[0]
        if u("I") != PACKAGE_TAG:
            raise ValueError("not a uasset")
        self.legacy = u("i")
        if self.legacy > -8:
            raise Unsupported("legacy file version %d" % self.legacy)
        u("i"); self.ue4 = u("i"); self.ue5 = u("i"); u("i")
        p += 20  # saved hash
        self.total = u("i")
        ncv = u("i")
        p += ncv * 20  # custom versions
        n = u("i")
        p += n if n > 0 else -2 * n  # package name
        self.pkgflags = u("I")
        nc, no = u("ii"); u("ii"); u("ii"); ec, eo = u("ii"); ic, io_ = u("ii")
        nxt = [u("i") for _ in range(12)]
        dep = min([v for v in nxt if v > eo] or [eo])
        self.names = []
        p = no
        for _ in range(nc):
            n = u("i")
            if n < 0:
                self.names.append(b[p:p - 2 * n - 2].decode("utf-16le")); p += -2 * n
            else:
                self.names.append(b[p:p + n - 1].decode("latin1")); p += n
            p += 4
        self.imports = []
        p = io_
        for _ in range(ic):
            cp = u("ii"); cn = u("ii"); outer = u("i"); on = u("ii"); u("i")
            self.imports.append((self.nm(cp), self.nm(cn), outer, self.nm(on)))
        stride = (dep - eo) // ec if ec else 0
        if ec and not 60 <= stride <= 160:
            raise ValueError("bad export stride %d" % stride)
        self.exports = []
        p = eo
        for _ in range(ec):
            q = p
            cls, sup, tmpl, outer = u("iiii"); on = u("ii"); u("I"); ssz, soff = u("qq")
            self.exports.append(dict(cls=cls, name=self.nm(on), size=ssz, off=soff, outer=outer))
            p = q + stride
        for e in self.exports:
            e["cname"] = self.cname(e)

    def nm(self, t):
        i, n = t
        r = self.names[i] if 0 <= i < len(self.names) else "?%d" % i
        return r if n == 0 else "%s_%d" % (r, n - 1)

    def cname(self, e):
        c = e["cls"]
        if c < 0 and -c - 1 < len(self.imports):
            return self.imports[-c - 1][3]
        if c > 0 and c - 1 < len(self.exports):
            return self.exports[c - 1]["name"]
        return "?"

    def data(self, e):
        o = e["off"] - self.total
        if o < 0:
            raise ValueError("export in header")
        d = self.uexp[o:o + e["size"]]
        if len(d) != e["size"]:
            raise ValueError("truncated export")
        return d

    def primary(self):
        tops = [e for e in self.exports if e["outer"] == 0]
        return tops[0] if tops else (self.exports[0] if self.exports else None)

    def bulk(self):
        if not self.ubulk:
            return b""
        with open(self.ubulk, "rb") as f:
            return f.read()


# --------------------------------------------------------------------------------------------- textures
# name -> ("bc", block bytes, dxgi/fourcc) | ("raw", bytes per pixel, numpy decoder name)
BC_FORMATS = {"PF_DXT1": (8, 71), "PF_DXT3": (16, 74), "PF_DXT5": (16, 77), "PF_BC4": (8, 80),
              "PF_BC5": (16, 83), "PF_BC6H": (16, 95), "PF_BC7": (16, 98)}
RAW_FORMATS = {"PF_B8G8R8A8": 4, "PF_R8G8B8A8": 4, "PF_G8": 1, "PF_A8": 1, "PF_G16": 2, "PF_FloatRGBA": 8,
               "PF_A32B32G32R32F": 16, "PF_R16F": 2, "PF_R32_FLOAT": 4, "PF_A16B16G16R16": 8,
               "PF_R8G8": 2, "PF_R16G16": 4, "PF_G16R16": 4, "PF_R32G32B32A32_UINT": 16}


def mip_size(fmt, x, y):
    if fmt in BC_FORMATS:
        return ((x + 3) // 4) * ((y + 3) // 4) * BC_FORMATS[fmt][0]
    if fmt in RAW_FORMATS:
        return x * y * RAW_FORMATS[fmt]
    raise Unsupported("pixel format " + fmt)


_PF_RE = re.compile(rb"([\x04-\x28])\x00\x00\x00(PF_[A-Za-z0-9_]+)\x00")


def parse_texture(a, e):
    """Return dict(w,h,slices,cube,fmt,data) for the largest stored mip of a Texture2D/TextureCube export."""
    d = a.data(e)
    m = _PF_RE.search(d)
    if not m or m.end() - m.start() != 4 + m.group(1)[0]:
        raise ValueError("no PixelFormat string")
    fmt = m.group(2).decode()
    q = m.start()
    w = h = packed = None
    for back in (12, 20):  # 20 when FTexturePlatformData has the OptData (ExtData, NumMipsInTail) pair
        if q - back >= 0:
            w, h, packed = struct.unpack_from("<iii", d, q - back)
            if back == 20 and not packed & 0x40000000:
                continue
            if back == 12 and packed & 0x40000000:
                continue
            break
    if not (0 < w <= 32768 and 0 < h <= 32768):
        raise ValueError("bad texture size %s x %s" % (w, h))
    cube = bool(packed & 0x80000000)
    slices = packed & 0x3FFFFFFF
    if slices < 1 or slices > 64:
        raise ValueError("bad slice count %d" % slices)
    p = m.end()
    first, nmips = struct.unpack_from("<ii", d, p)
    p += 8
    if not 0 <= first < 16 or not 1 <= nmips <= 20:
        raise ValueError("bad mip header")
    bulk = a.bulk()
    err = None
    for sx, sy in ((max(1, w >> first), max(1, h >> first)), (w, h)):
        size = mip_size(fmt, sx, sy) * slices
        # k mips live in .ubulk iff the largest-first running total matches the file size
        in_bulk = False
        if bulk:
            tot = 0
            for j in range(nmips):
                tot += mip_size(fmt, max(1, sx >> j), max(1, sy >> j)) * slices
                if tot == len(bulk):
                    in_bulk = True
                    break
            if not in_bulk and len(bulk) < size:
                err = "bulk data smaller than mip 0"
                continue
            in_bulk = in_bulk or len(bulk) >= size
        o = p + 4  # per-mip i32 marker, then (inline payload), then SizeX SizeY SizeZ
        if in_bulk:
            payload = bulk[:size]
        else:
            payload = d[o:o + size]
            o += size
        if len(payload) != size:
            err = "short mip data"
            continue
        if in_bulk or True:
            dims = struct.unpack_from("<3i", d, o) if o + 12 <= len(d) else None
            if dims is None or dims[0] != sx or dims[1] != sy or dims[2] not in (1, slices):
                err = "mip dims mismatch %s vs %sx%s" % (dims, sx, sy)
                continue
        return dict(w=sx, h=sy, slices=slices, cube=cube, fmt=fmt, data=payload, mips=nmips)
    raise ValueError(err or "mip parse failed")


def _dds(w, h, dxgi, data):
    hdr = struct.pack("<4s7I11I", b"DDS ", 124, 0x1007 | 0x80000, h, w, len(data), 0, 1, *([0] * 11))
    pf = struct.pack("<II4s5I", 32, 4, b"DX10", 0, 0, 0, 0, 0)
    caps = struct.pack("<5I", 0x1000, 0, 0, 0, 0)
    return hdr + pf + caps + struct.pack("<5I", dxgi, 3, 0, 1, 0) + data


def _decode_slice(fmt, w, h, buf):
    """Decode one 2D slice to a PIL image."""
    Image = _pillow()
    if np is None:
        raise MissingDependency("numpy")
    if fmt in BC_FORMATS:
        bs, dxgi = BC_FORMATS[fmt]
        # DDS decoders need whole blocks; pad is unnecessary since mip_size already rounds up
        im = Image.open(io.BytesIO(_dds(w, h, dxgi, buf)))
        im.load()
        if fmt == "PF_BC5":  # reconstruct Z of a tangent-space normal map into B
            r = np.asarray(im.convert("RGB")).astype(np.float32) / 127.5 - 1.0
            z = np.sqrt(np.clip(1.0 - r[..., 0] ** 2 - r[..., 1] ** 2, 0.0, 1.0))
            out = np.dstack([np.asarray(im.convert("RGB"))[..., :2], np.clip(z * 127.5 + 127.5, 0, 255).astype(np.uint8)])
            return Image.fromarray(out, "RGB")
        if fmt == "PF_BC4":
            return im.convert("L")
        return im
    bpp = RAW_FORMATS[fmt]
    a = np.frombuffer(buf, dtype=np.uint8, count=w * h * bpp)
    if fmt == "PF_B8G8R8A8":
        a = a.reshape(h, w, 4)[..., [2, 1, 0, 3]]
        return Image.fromarray(np.ascontiguousarray(a), "RGBA")
    if fmt == "PF_R8G8B8A8":
        return Image.fromarray(a.reshape(h, w, 4).copy(), "RGBA")
    if fmt in ("PF_G8", "PF_A8"):
        return Image.fromarray(a.reshape(h, w).copy(), "L")
    if fmt == "PF_G16":
        return Image.fromarray(a.view("<u2").reshape(h, w).astype(np.uint16), "I;16")
    if fmt == "PF_R8G8":
        a = a.reshape(h, w, 2)
        return Image.fromarray(np.dstack([a, np.zeros((h, w, 1), np.uint8)]), "RGB")
    if fmt in ("PF_R16G16", "PF_G16R16"):
        a = a.view("<u2").reshape(h, w, 2) >> 8
        return Image.fromarray(np.dstack([a, np.zeros((h, w, 1), a.dtype)]).astype(np.uint8), "RGB")
    if fmt == "PF_A16B16G16R16":
        a = (a.view("<u2").reshape(h, w, 4) >> 8).astype(np.uint8)[..., [3, 2, 1, 0]]
        return Image.fromarray(np.ascontiguousarray(a), "RGBA")
    if fmt in ("PF_FloatRGBA", "PF_A32B32G32R32F", "PF_R16F", "PF_R32_FLOAT"):
        if fmt == "PF_FloatRGBA":
            f = a.view("<f2").reshape(h, w, 4).astype(np.float32)
        elif fmt == "PF_A32B32G32R32F":
            f = a.view("<f4").reshape(h, w, 4)
        elif fmt == "PF_R16F":
            f = a.view("<f2").reshape(h, w, 1).astype(np.float32)
        else:
            f = a.view("<f4").reshape(h, w, 1)
        f = np.nan_to_num(np.clip(f, 0.0, 1.0))
        u8 = (f * 255.0 + 0.5).astype(np.uint8)
        if u8.shape[2] == 1:
            return Image.fromarray(u8[..., 0], "L")
        return Image.fromarray(u8, "RGBA")
    raise Unsupported("pixel format " + fmt)


def texture_to_image(t):
    Image = _pillow()
    w, h, n, fmt = t["w"], t["h"], t["slices"], t["fmt"]
    ss = mip_size(fmt, w, h)
    if t["cube"] and n == 6:
        faces = [_decode_slice(fmt, w, h, t["data"][i * ss:(i + 1) * ss]) for i in range(6)]
        mode = faces[0].mode
        strip = Image.new(mode, (w * 6, h))
        for i, f in enumerate(faces):
            strip.paste(f, (i * w, 0))
        return strip
    if n != 1:
        raise Unsupported("%d-slice texture" % n)
    return _decode_slice(fmt, w, h, t["data"][:ss])


# --------------------------------------------------------------------------------------------- sound
def parse_soundwave(a, e):
    d = a.data(e)
    i = d.find(b"ABEU")  # little-endian 'UEBA' header of cooked Bink Audio
    bulk = a.bulk()
    info = {"format": a.names[0] if a.names else "?"}
    if i >= 0 and i + 36 <= len(d):
        ver, ch = d[i + 4], d[i + 5]
        sr, ns = struct.unpack_from("<II", d, i + 8)
        info.update(channels=ch, rate=sr, samples=ns, seconds=round(ns / sr, 3) if sr else 0)
        # inline seek table (0 entries -> decoder uses the 'SEEK' chunks in the stream); the UEBA
        # header + seek table must lead the file for vgmstream's ueba.c to accept it.
        se = struct.unpack_from("<H", d, i + 0x18)[0]
        head = d[i:i + 0x1c + 2 * se]
        if not bulk:
            raise Unsupported("Bink Audio without .ubulk")
        return ".binka", head + bulk, info
    for blob in (bulk, d):
        if blob[:4] == b"RIFF":
            return ".wav", blob, info
        if blob[:4] == b"OggS":
            return ".ogg", blob, info
    raise Unsupported("SoundWave format " + info["format"])


# --------------------------------------------------------------------------------------------- driver
def parse_data_table(asset, export):
    data = asset.data(export)
    if len(data) < 14 or data[:2] != b"\x00\x03":
        raise Unsupported("unknown DataTable header")
    row_ref, reserved, count = struct.unpack_from("<iiI", data, 2)
    if reserved or not -len(asset.imports) <= row_ref < 0:
        raise Unsupported("unknown DataTable row reference")
    row_type = asset.imports[-row_ref - 1][3]
    if row_type not in ("BCS_PlayerLevelTableRow", "BCS_StaffRollRow"):
        raise Unsupported("unknown DataTable row layout: " + row_type)
    position = 14
    rows = {}
    for _ in range(count):
        name_index, name_number, fragment = struct.unpack_from("<iiH", data, position)
        position += 10
        if not 0 <= name_index < len(asset.names) or name_number < 0:
            raise ValueError("invalid DataTable row name")
        values = []
        if row_type == "BCS_StaffRollRow":
            if fragment != 0x0700:
                raise ValueError("unexpected staff-roll row header")
            for _ in range(3):
                length, = struct.unpack_from("<i", data, position)
                position += 4
                width = 2 if length < 0 else 1
                end = position + abs(length) * width
                if end > len(data) or (length and data[end - width:end] != bytes(width)):
                    raise ValueError("invalid staff-roll string")
                codec = "utf-16le" if width == 2 else "utf-8"
                values.append(data[position:end - width].decode(codec) if length else "")
                position = end
        else:
            # One fragment covers eight int32 slots. The optional zero mask
            # marks slots omitted from the serialized value stream.
            if fragment not in (0x1100, 0x1180):
                raise ValueError("unexpected player-level row header")
            mask = 0
            if fragment == 0x1180:
                mask = data[position]
                position += 1
            for slot in range(8):
                if mask & (1 << slot):
                    values.append(0)
                else:
                    values.append(struct.unpack_from("<i", data, position)[0])
                    position += 4
        name = asset.nm((name_index, name_number))
        if name in rows:
            raise ValueError("duplicate DataTable row: " + name)
        rows[name] = values
    if position != len(data):
        raise ValueError("unexpected DataTable trailer")
    return {"row_struct": row_type, "rows": rows}


def _raw_files(src_stem):
    return [src_stem + x for x in RAW_EXT if os.path.exists(src_stem + x)]


def process_asset(job):
    """job = (src_stem, out_stem, keep_raw, in_place[, vgmstream]).  Returns (class, status, info, error).

    status: converted | dropped | raw (kept, unsupported class) | failed (kept raw, error)."""
    if len(job) == 5:
        src_stem, out_stem, keep_raw, in_place, vg_path = job
    else:
        src_stem, out_stem, keep_raw, in_place = job
        vg_path = None
    cls, status, info, err = "?", "raw", None, None
    outs = []
    try:
        a = Asset(src_stem + ".uasset")
        e = a.primary()
        cls = e["cname"] if e else "?"
        if cls in ("Texture2D", "TextureCube"):
            t = parse_texture(a, e)
            im = texture_to_image(t)
            os.makedirs(os.path.dirname(out_stem), exist_ok=True)
            im.save(out_stem + ".png")
            outs.append(out_stem + ".png")
            info = "%dx%d %s" % (t["w"], t["h"], t["fmt"])
            status = "converted"
        elif cls == "SoundWave":
            ext, blob, info = parse_soundwave(a, e)
            os.makedirs(os.path.dirname(out_stem), exist_ok=True)
            info["extension"] = ext
            if ext == ".binka":
                vg = find_vgmstream() if vg_path is None else (vg_path or None)
            else:
                vg = None
            if vg:
                with tempfile.TemporaryDirectory(dir=os.path.dirname(out_stem)) as temp:
                    source = os.path.join(temp, "sound.binka")
                    target = os.path.join(temp, "sound.wav")
                    with open(source, "wb") as f:
                        f.write(blob)
                    try:
                        r = subprocess.run([os.path.abspath(vg), "-o", target, source],
                                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                        ok = r.returncode == 0 and os.path.isfile(target) and os.path.getsize(target) > 44
                    except OSError:
                        ok = False
                    if ok:
                        info["decoded"] = True
                        info["extension"] = ".wav"
                        os.replace(target, out_stem + ".wav")
                        outs.append(out_stem + ".wav")
                    else:
                        os.replace(source, out_stem + ".binka")
                        outs.append(out_stem + ".binka")
            else:
                with open(out_stem + ext, "wb") as f:
                    f.write(blob)
                outs.append(out_stem + ext)
            status = "converted"
        elif cls == "DataTable":
            table = parse_data_table(a, e)
            os.makedirs(os.path.dirname(out_stem), exist_ok=True)
            with open(out_stem + ".json", "w", encoding="utf-8") as file:
                json.dump(table, file, ensure_ascii=False, indent=2)
                file.write("\n")
            status = "converted"
        elif cls == "FileMediaSource":
            data = a.data(e)
            # Cooked file media sources store a path relative to Content.
            if len(data) >= 6:
                length, = struct.unpack_from("<i", data, 2)
                if 1 < length <= len(data) - 6 and data[5 + length] == 0:
                    relative = data[6:5 + length].decode("utf-8").replace("\\", "/")
                    parts = relative.removeprefix("./").split("/")
                    if relative.lower().endswith(".mp4") and all(
                        part not in ("", ".", "..") and ":" not in part for part in parts
                    ):
                        for stem in (src_stem, out_stem):
                            directory = os.path.dirname(stem)
                            while directory and os.path.basename(directory) != "Content":
                                parent = os.path.dirname(directory)
                                if parent == directory:
                                    break
                                directory = parent
                            if os.path.basename(directory) == "Content" and os.path.isfile(
                                os.path.join(directory, *parts)
                            ):
                                status = "dropped"
                                break
        elif cls == "FontFace":
            if any(os.path.isfile(stem + ext)
                   for stem in (src_stem, out_stem) for ext in (".ufont", ".ttf", ".otf")):
                status = "dropped"
    except MissingDependency:
        status = "raw"  # keep textures as .uasset/.uexp; conversion needs numpy/Pillow
    except Unsupported:
        pass
    except Exception as ex:
        status, err = "failed", "%s: %s" % (type(ex).__name__, ex)
        for o in outs:
            try:
                os.remove(o)
            except OSError:
                pass
    # raw file handling
    try:
        keep = keep_raw or status in ("raw", "failed")
        for f in _raw_files(src_stem):
            if keep:
                if not in_place:
                    dst = out_stem + os.path.splitext(f)[1]
                    os.makedirs(os.path.dirname(dst), exist_ok=True)
                    shutil.move(f, dst)
            else:
                os.remove(f)
    except Exception as ex:
        err = (err or "") + " [raw handling: %s]" % ex
    return cls, status, info, err


def collect_jobs(src_root, out_root, keep_raw, in_place, vgmstream=None):
    jobs = []
    for dp, _, fs in os.walk(src_root):
        for fn in fs:
            if fn.endswith(".uasset"):
                stem = os.path.join(dp, fn[:-7])
                rel = os.path.relpath(stem, src_root)
                if vgmstream is None:
                    jobs.append((stem, os.path.join(out_root, rel), keep_raw, in_place))
                else:
                    jobs.append((stem, os.path.join(out_root, rel), keep_raw, in_place, vgmstream))
    jobs.sort()
    return jobs


def move_leftovers(stage, out_root):
    """Move non-asset files (and orphan .ubulk etc.) left in the staging tree into the output tree."""
    for dp, _, fs in os.walk(stage):
        for fn in fs:
            s = os.path.join(dp, fn)
            d = os.path.join(out_root, os.path.relpath(s, stage))
            os.makedirs(os.path.dirname(d), exist_ok=True)
            if not os.path.exists(d):
                shutil.move(s, d)


def run_conversion(src_root, out_root, keep_raw=False, workers=4, in_place=False, quiet=False, vgmstream=None):
    """Convert every .uasset under src_root.  Output lands in out_root (== src_root when in_place).
    Returns summary dict."""
    from multiprocessing.pool import ThreadPool
    from collections import Counter, defaultdict
    _announce_dependencies()
    vg_resolved = find_vgmstream(vgmstream) or ""
    jobs = collect_jobs(src_root, out_root, keep_raw, in_place, vgmstream=vg_resolved)
    stats = defaultdict(Counter)
    errors = defaultdict(list)
    infos = defaultdict(list)
    n = len(jobs)
    if n:
        with ThreadPool(max(1, min(4, workers))) as pool:
            for k, (job, res) in enumerate(zip(jobs, pool.imap(process_asset, jobs, chunksize=4))):
                cls, status, info, err = res
                stats[cls][status] += 1
                if err:
                    errors[err.split(":")[0] + ": " + err.split(":", 1)[-1].strip()[:60]].append(job[0])
                if info and status == "converted" and cls == "SoundWave" and isinstance(info, dict):
                    infos[cls].append(info)
                if not quiet and (k + 1) % 500 == 0:
                    print("  converted %d/%d assets" % (k + 1, n), flush=True)
    if not in_place:
        move_leftovers(src_root, out_root)
    return dict(stats=stats, errors=errors, sounds=infos.get("SoundWave", []), total=n)


def print_summary(res, out=sys.stdout):
    stats, errors = res["stats"], res["errors"]
    print("\nconversion summary (%d packages)" % res["total"], file=out)
    print("  %-34s %9s %8s %9s %7s" % ("class", "converted", "dropped", "kept-raw", "failed"), file=out)
    for cls in sorted(stats, key=lambda c: -sum(stats[c].values())):
        s = stats[cls]
        print("  %-34s %9d %8d %9d %7d" % (cls[:34], s["converted"], s["dropped"], s["raw"], s["failed"]), file=out)
    if errors:
        print("  failures (kept raw):", file=out)
        for k, v in sorted(errors.items(), key=lambda kv: -len(kv[1])):
            print("    %4d x %s   e.g. %s" % (len(v), k, os.path.basename(v[0])), file=out)
    snd = res["sounds"]
    if snd:
        from collections import Counter
        rates = Counter((s.get("rate"), s.get("channels")) for s in snd if "rate" in s)
        secs = sum(s.get("seconds", 0) for s in snd)
        dec = sum(1 for s in snd if s.get("decoded"))
        formats = Counter(s["extension"] for s in snd)
        print("  audio: %d files (%d WAV via vgmstream), %.0f s total. Formats: %s. (Rate, channels): %s" % (
            len(snd), dec, secs, dict(formats), dict(rates)), file=out)



def main():
    import argparse
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("src", help="tree of legacy .uasset/.uexp/.ubulk files")
    ap.add_argument("-o", "--out", required=True, help="output tree (may equal src for in-place conversion)")
    ap.add_argument("--keep-raw", action="store_true")
    ap.add_argument("-j", "--workers", type=int, default=4)
    ap.add_argument("--vgmstream", help="path to vgmstream-cli (default: modders-tools/vgmstream/)")
    a = ap.parse_args()
    same = os.path.realpath(a.src) == os.path.realpath(a.out)
    if not same:
        print("note: raw files of unconverted assets are MOVED from the source tree", file=sys.stderr)
    res = run_conversion(a.src, a.out, a.keep_raw, a.workers, in_place=same, vgmstream=a.vgmstream)
    print_summary(res)


if __name__ == "__main__":
    main()
