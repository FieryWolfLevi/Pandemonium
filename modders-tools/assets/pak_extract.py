#!/usr/bin/env python3
"""Find and extract Unreal Engine .pak files (v10-v12 index, Oodle/zlib/none) with full paths.

    tools/pak_extract.py <game dir or .pak ...> [-o assets_export] [--oodle libpath] [--iostore]

* Every *.pak under the given paths is extracted, in name order (later paks override earlier ones,
  like UE's patch paks).
* Paths are the pak's own paths with the mount point ("../../../") stripped, i.e. relative to the
  game root:  <Project>/Content/..., Engine/...
* --iostore additionally runs `retoc to-legacy` on every folder holding .utoc files, producing
  staged packages and exports supported assets alongside the pak files.
* Encrypted paks are reported and skipped (no AES support).
"""
import argparse, ctypes, glob, os, struct, subprocess, sys, tempfile, zlib

MAGIC = 0x5A6F12E1
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OODLE_DIR = os.path.join(ROOT, "oodle")
OODLE_GLOBS = (
    "oo2core_*_win64.dll",
    "oo2core*.dll",
    "liboo2core*.so*",
    "oo2core*.so*",
    "liboo2core*.dylib",
    "oo2core*.dylib",
)
RETOC_DIR = os.path.join(ROOT, "retoc")
RETOC_NAMES = ("retoc.exe", "retoc")


class OodleUnavailable(ValueError):
    """Raised when an entry needs Oodle but no usable library was supplied."""


def oodle_candidates(hint=None):
    """Return the paths searched for an Oodle library, in priority order."""
    cands = []
    if hint:
        cands.append(os.fspath(hint))
    env = os.environ.get("OODLE_LIB")
    if env:
        cands.append(env)
    cands.append(os.path.join(ROOT, "third_party/retoc/bin/liboo2corelinux64.so.9"))
    if os.path.isdir(OODLE_DIR):
        for pattern in OODLE_GLOBS:
            cands.extend(sorted(glob.glob(os.path.join(OODLE_DIR, pattern))))
    return cands


def find_oodle(hint):
    for c in oodle_candidates(hint):
        if c and os.path.isfile(c):
            try:
                lib = ctypes.CDLL(os.path.abspath(c))
            except OSError:
                continue
            lib.OodleLZ_Decompress.restype = ctypes.c_longlong
            lib.OodleLZ_Decompress.argtypes = [ctypes.c_char_p, ctypes.c_longlong, ctypes.c_char_p,
                                               ctypes.c_longlong, ctypes.c_int, ctypes.c_int, ctypes.c_int,
                                               ctypes.c_void_p, ctypes.c_longlong, ctypes.c_void_p,
                                               ctypes.c_void_p, ctypes.c_void_p, ctypes.c_longlong, ctypes.c_int]
            return lib
    return None


def retoc_candidates(hint=None):
    """Return the paths searched for the retoc executable, in priority order."""
    cands = []
    if hint:
        cands.append(os.fspath(hint))
    env = os.environ.get("PANDEMONIUM_RETOC")
    if env:
        cands.append(env)
    for root in (RETOC_DIR, os.path.join(ROOT, "third_party/retoc/bin")):
        for name in RETOC_NAMES:
            cands.append(os.path.join(root, name))
    return cands


def find_retoc(hint=None):
    for c in retoc_candidates(hint):
        if c and os.path.isfile(c):
            return c
    return None


class Reader:
    def __init__(self, b):
        self.b, self.p = b, 0

    def unpack(self, fmt):
        v = struct.unpack_from("<" + fmt, self.b, self.p)
        self.p += struct.calcsize("<" + fmt)
        return v if len(v) > 1 else v[0]

    def fstr(self):
        n = self.unpack("i")
        if n < 0:
            n = -n
            s = self.b[self.p:self.p + 2 * n].decode("utf-16le")
            self.p += 2 * n
        else:
            s = self.b[self.p:self.p + n].decode("utf-8")
            self.p += n
        return s.rstrip("\0")


def read_index(f):
    f.seek(0, 2)
    size = f.tell()
    f.seek(max(0, size - 400))
    tail = f.read()
    m = tail.rfind(struct.pack("<I", MAGIC))
    if m < 0:
        raise ValueError("no pak footer magic")
    ver, ioff, isz = struct.unpack_from("<IQQ", tail, m + 4)
    if ver < 10:
        raise ValueError(f"pak version {ver} not supported (need >= 10)")
    if m >= 17 and tail[m - 1]:
        raise ValueError("index is encrypted")
    names = []
    for k in range(5):  # compression method names, 32 bytes each, after the 20-byte index hash
        o = m + 4 + 4 + 8 + 8 + 20 + 32 * k
        names.append(tail[o:o + 32].split(b"\0")[0].decode())
    f.seek(ioff)
    r = Reader(f.read(isz))
    mount = r.fstr()
    r.unpack("I"); r.unpack("Q")  # entry count, path hash seed
    if r.unpack("I"):
        r.p += 8 + 8 + 20  # path hash index (unused)
    fd = None
    if r.unpack("I"):
        fd = r.unpack("QQ"); r.p += 20
    if fd is None:
        raise ValueError("pak has no full directory index")
    n = r.unpack("I"); enc = r.b[r.p:r.p + n]
    f.seek(fd[0])
    d = Reader(f.read(fd[1]))
    files = []
    for _ in range(d.unpack("I")):
        dirname = d.fstr()
        for _ in range(d.unpack("I")):
            files.append((dirname + d.fstr(), d.unpack("i")))
    return ver, mount, names, enc, files


def decode_entry(enc, o):
    v = struct.unpack_from("<I", enc, o)[0]; o += 4
    method, encrypted, nblk, bsz = (v >> 23) & 0x3F, bool(v & (1 << 22)), (v >> 6) & 0xFFFF, v & 0x3F
    if bsz == 0x3F:
        bsz = struct.unpack_from("<I", enc, o)[0]; o += 4
    else:
        bsz <<= 11

    def num(bit):
        nonlocal o
        if v & (1 << bit):
            x = struct.unpack_from("<I", enc, o)[0]; o += 4
        else:
            x = struct.unpack_from("<Q", enc, o)[0]; o += 8
        return x
    off = num(31)
    usize = num(30)
    csize = num(29) if method else usize
    sizes = []
    if method and nblk:
        if nblk == 1 and not encrypted:
            sizes = [csize]
        else:
            sizes = list(struct.unpack_from("<%dI" % nblk, enc, o))
    return method, encrypted, bsz, off, usize, sizes


def entry_parts(mount, name):
    """Return safe relative components for a pak entry, or None when unsafe.

    Pak mounts and names always use forward slashes, but ``os.path.normpath``
    turns them into backslashes on Windows.  Strip the mount's leading ``..``
    components after normalising separators so extraction works on every OS.
    """
    raw = (mount + name).replace("\\", "/").lstrip("/")
    parts = [part for part in raw.split("/") if part not in ("", ".")]
    while parts and parts[0] == "..":
        parts.pop(0)
    if not parts or ".." in parts:
        return None
    if ":" in parts[0]:  # drive-relative or ADS path
        return None
    return parts


def extract_pak(path, outdir, oodle, quiet):
    real_out = os.path.realpath(outdir)
    with open(path, "rb") as f:
        ver, mount, names, enc, files = read_index(f)
        ok = bad = missing_oodle = 0
        for name, eo in files:
            parts = entry_parts(mount, name)
            if parts is None:
                print(f"  skip unsafe path {name}"); bad += 1; continue
            dest = os.path.join(real_out, *parts)
            if not os.path.realpath(dest).startswith(real_out + os.sep):
                print(f"  skip unsafe path {name}"); bad += 1; continue
            try:
                if eo < 0:
                    raise ValueError("non-encoded entry (unsupported)")
                method, encrypted, bsz, off, usize, sizes = decode_entry(enc, eo)
                if encrypted:
                    raise ValueError("encrypted")
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                with open(dest, "wb") as out:
                    if not method:
                        f.seek(off + 53)
                        left = usize
                        while left:
                            c = f.read(min(left, 1 << 24))
                            if not c:
                                raise ValueError("truncated pak")
                            out.write(c); left -= len(c)
                    else:
                        mname = names[method - 1].lower()
                        f.seek(off + 53 + 4 + 16 * len(sizes))
                        left = usize
                        for s in sizes:
                            src = f.read(s)
                            n = min(bsz or usize, left)
                            if mname == "oodle":
                                if not oodle:
                                    raise OodleUnavailable("Oodle library not found (use --oodle)")
                                dst = ctypes.create_string_buffer(n)
                                if oodle.OodleLZ_Decompress(src, s, dst, n, 0, 0, 0, None, 0, None, None, None, 0, 3) != n:
                                    raise ValueError("oodle decompress failed")
                                out.write(dst.raw)
                            elif mname in ("zlib", "gzip"):
                                out.write(zlib.decompress(src, 15 if mname == "zlib" else 31))
                            else:
                                raise ValueError(f"unsupported compression '{mname}'")
                            left -= n
                ok += 1
            except OodleUnavailable:
                bad += 1
                missing_oodle += 1
                if os.path.exists(dest):
                    os.remove(dest)
            except Exception as e:
                bad += 1
                print(f"  FAIL {name}: {e}")
                if os.path.exists(dest):
                    os.remove(dest)
        return ok, bad, missing_oodle


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("inputs", nargs="+", help=".pak files and/or directories to search recursively")
    ap.add_argument("-o", "--out", default="assets_export")
    ap.add_argument("--oodle", help="path to liboo2core*.so/.dll (default: third_party/retoc/bin)")
    ap.add_argument("--quiet-missing-oodle", action="store_true",
                    help="do not print one summary line for entries skipped without Oodle")
    ap.add_argument("--iostore", action="store_true", help="also convert .utoc/.ucas containers via retoc")
    ap.add_argument("--retoc", help="path to the retoc executable (default: modders-tools/retoc/)")
    ap.add_argument("--vgmstream", help="path to the vgmstream-cli executable (default: modders-tools/vgmstream/)")
    ap.add_argument("--quiet-missing-vgmstream", action="store_true",
                    help="do not print one summary line when .binka audio was left undecoded")
    ap.add_argument("--keep-raw", action="store_true", help="keep original Unreal packages alongside converted assets")
    a = ap.parse_args()

    paks, utoc_dirs = [], set()
    for i in a.inputs:
        if os.path.isfile(i) and i.lower().endswith(".pak"):
            paks.append(i)
        elif os.path.isfile(i) and i.lower().endswith((".utoc", ".ucas")):
            utoc_dirs.add(os.path.dirname(os.path.abspath(i)))
        for dp, _, fs in os.walk(i) if os.path.isdir(i) else []:
            for fn in fs:
                if fn.lower().endswith(".pak"):
                    paks.append(os.path.join(dp, fn))
                elif fn.lower().endswith(".utoc"):
                    utoc_dirs.add(dp)
    paks = sorted(set(paks), key=lambda p: os.path.basename(p).lower())
    if not paks and not (a.iostore and utoc_dirs):
        sys.exit("no matching archives found")
    os.makedirs(a.out, exist_ok=True)
    oodle = find_oodle(a.oodle)
    tot_ok = tot_bad = tot_missing_oodle = 0
    for p in paks:
        print(f"== {p}")
        try:
            ok, bad, missing_oodle = extract_pak(p, a.out, oodle, False)
        except Exception as e:
            print(f"  skipped: {e}"); tot_bad += 1; continue
        print(f"  {ok} files extracted, {bad} failed")
        tot_ok += ok; tot_bad += bad; tot_missing_oodle += missing_oodle
    saw_binka = False
    vgmstream_path = None
    vgmstream_dir = os.path.join(ROOT, "vgmstream")
    if a.iostore:
        retoc_path = find_retoc(a.retoc)
        if retoc_path is None:
            print(
                "note: retoc not found. IoStore content in .utoc/.ucas (including Text/localization "
                "and most game assets) will NOT be extracted; only loose .pak entries will be. "
                f"Place retoc.exe (Windows) or retoc (Linux) in {RETOC_DIR}, pass --retoc <path>, "
                "or set PANDEMONIUM_RETOC."
            )
            tot_bad += 1
        else:
            import ue_convert

            vgmstream_dir = ue_convert.VGMSTREAM_DIR
            vgmstream_path = ue_convert.find_vgmstream(a.vgmstream)
            retoc = os.path.abspath(retoc_path)
            env = dict(os.environ)
            env["LD_LIBRARY_PATH"] = os.pathsep.join(
                part for part in (os.path.dirname(retoc), env.get("LD_LIBRARY_PATH")) if part
            )
            for directory in sorted(utoc_dirs):
                print(f"== retoc to-legacy {directory}", flush=True)
                with tempfile.TemporaryDirectory(prefix=".iostore-", dir=a.out) as temp:
                    stage = os.path.join(temp, "legacy")
                    try:
                        result = subprocess.run([retoc, "to-legacy", directory, stage], env=env)
                    except OSError as exc:
                        print(f"  retoc could not start: {exc}", file=sys.stderr)
                        tot_bad += 1
                        continue
                    if result.returncode:
                        print(f"  retoc exited with {result.returncode}. Processing recovered files.")
                        if not os.path.isdir(stage) or not any(os.scandir(stage)):
                            tot_bad += 1
                    summary = ue_convert.run_conversion(
                        stage, a.out, keep_raw=a.keep_raw, vgmstream=vgmstream_path
                    )
                    ue_convert.print_summary(summary)
                    saw_binka = saw_binka or any(
                        s.get("extension") == ".binka" for s in summary["sounds"]
                    )
                    tot_bad += sum(len(paths) for paths in summary["errors"].values())
    if tot_missing_oodle and not a.quiet_missing_oodle:
        print(
            f"note: {tot_missing_oodle} Oodle-compressed entries were skipped because no Oodle "
            "library was found. Place oo2core_*_win64.dll (or liboo2core*.so*) in "
            f"{OODLE_DIR}, pass --oodle <path>, or set OODLE_LIB to extract them."
        )
    if saw_binka and vgmstream_path is None and not a.quiet_missing_vgmstream:
        print(
            "note: vgmstream-cli not found; Bink audio was kept as .binka instead of decoding to .wav "
            "(needed for export-voices catalog). Place vgmstream-cli.exe (Windows) or vgmstream-cli "
            f"(Linux/macOS) in {vgmstream_dir}, pass --vgmstream <path>, or set "
            "PANDEMONIUM_VGMSTREAM/VGMSTREAM."
        )
    print(f"done: {tot_ok} files, {tot_bad} problems -> {a.out}")
    sys.exit(1 if tot_bad else 0)


if __name__ == "__main__":
    main()
