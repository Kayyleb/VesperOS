#!/usr/bin/env python3
# ai-bench.py
"""Measure Vesper's AI tiers on this machine (docs/plans/M4-ai.md, "Our own tests").

Usage: python3 tools/bench/ai-bench.py [--screen | --qualify] [--tier TIER] [options]
       python3 tools/bench/ai-bench.py --check-pins
       python3 tools/bench/ai-bench.py --clean

Runs the pinned llama.cpp server (tools/bench/ai-bench.pins) on the models of one tier, with
Brave open on 10 local pages, and reports each gate as pass, fail, inconclusive or
unmeasured. Writes ai-bench-<date>/ with results.json, summary.md and a .tar.gz of those
two for sharing; raw logs stay in its raw/ folder and are never packed. Nothing is
uploaded.

Linux x86_64 in a Plasma Wayland session, as a normal user; Python 3.11+ standard library
only. Downloads go to ~/.cache/vesper-ai-bench (--clean deletes that folder only).

The pure functions (parsing, checks, statistics, gates, reports) take their inputs as
arguments, and paths under /proc and /sys go through a root directory, so tests can run
them on any Unix with fake trees and a fake llama-server. Hidden options for tests and
development: --root DIR (fake /proc, /sys, /etc; also lifts the Linux-only check),
--llama-dir DIR (an unpacked build), --model-file KEY=PATH (a local model), --trials N and
--embed-chunks N each mark the run diagnostic (no gate can pass); --cache DIR moves the
download cache.
"""
# Author: Kayyleb
# Created: 2026-12-17
# License: GPL-3.0-or-later
import argparse
import atexit
import dataclasses
import datetime
import gzip
import hashlib
import http.client
import io
import json
import math
import os
import platform
import random
import re
import secrets
import shutil
import signal
import socket
import sqlite3
import stat
import statistics
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.request

VERSION = "1"
HERE = os.path.dirname(os.path.abspath(__file__))
PINS_PATH = os.path.join(HERE, "ai-bench.pins")
FIXTURES = os.path.join(HERE, "ai-bench")
GiB = 1024 ** 3
MiB = 1024 ** 2

# Workload (the plan's "Our own tests").
CTX = 8192
BATCH = 2048
UBATCH = 512
ANSWER_TOKENS = 128          # fixed-length answer after each prompt, for generation speed
PROMPT_SIZES = (512, 2048)
FULL_CTX_PROMPT = 7900       # near-full 8k context run, for memory (7900 + 128 < 8192)
TRIALS = {"screen": 5, "qualify": 20}
EMBED_CHUNKS = {"screen": 500, "qualify": 10000}
EMBED_BATCH = 8
EMBED_WORDS = 180            # about 250 tokens per chunk
SAMPLING = {"temperature": 0.0, "top_k": 1, "top_p": 1.0, "seed": 42}
PROMPT_TOLERANCE = 2         # tokens a templated prompt may miss its target length by

# Gates to start from.
GATE_FIRST_CONTENT = {512: 2.0, 2048: 5.0}   # seconds, p95, strictly under
MEM_FLOOR = 4 * GiB                          # MemAvailable left for the desktop
VRAM_RESERVE = 1 * GiB                       # device memory left for the compositor
EMBED_RATE = 2.78                            # chunks/s: 10,000 chunks in one idle hour
COOL_DELTA = 3.0                             # deg C above the starting temperature
CUDA_MIN_DRIVER = (570, 26)                  # CUDA 12.8 needs NVIDIA driver 570.26+

LICENSES = {"apache-2.0", "mit"}

# Tiers: each row is a separate result. placement "full" means every layer on the run's
# device (all on CPU for the cpu backend); "experts-in-ram" keeps MoE experts in RAM.
TIERS = {
    "basic": {"gen_min": 8, "rows": [("qwen3.5-2b", "full"), ("qwen3.5-0.8b", "full")],
              "backends": ["cpu"]},
    "standard": {"gen_min": 15, "rows": [("qwen3.5-4b", "full")],
                 "backends": ["vulkan", "cpu"]},
    "performance": {"gen_min": 15, "rows": [("qwen3.5-9b", "full")],
                    "plus_option": ("qwen3.6-35b-a3b", "experts-in-ram"),
                    "backends": ["vulkan"]},
    "plus": {"gen_min": 15, "rows": [("qwen3.6-35b-a3b", "full")], "backends": ["vulkan"]},
}
# vesper-ai-tier (config/includes.chroot/usr/local/bin) prints low, mid or high; the
# benchmark tier each maps to, with a note for the summary.
DETECTED_TIERS = {"low": ("basic", ", below the Basic minimum"),
                  "mid": ("basic", ""),
                  "high": ("standard", "; choose --tier performance or --tier plus to test those")}
EMBED_MODEL = "qwen3-embedding-0.6b"
TINY_MODEL = "qwen3.5-0.8b"   # the CUDA preflight runs this before any large download

# Always reported unmeasured in version 1, so these options can't qualify.
UNMEASURED = [
    ("compositor_missed_frames", "KWin's missed frames can't be measured from an app; "
     "a wp_presentation client is planned"),
    ("vision_files", "not measured in version 1"),
    ("photo_tagger", "not measured in version 1"),
    ("qwen4_lookup_table", "Qwen4's lookup table read from SSD is not measured in version 1, "
     "so Qwen4-35B-A3B is not run"),
    ("ram_speed", "needs root (dmidecode); the script runs as a normal user"),
]


# Short error codes for the shared report; the full text stays in the local raw/ folder.
ERROR_CODES = ("download", "verify", "archive", "install", "disk", "lock", "server_start",
               "server_timeout", "server_http", "server_stream", "request", "device",
               "cancelled", "interrupted", "other")


class BenchError(Exception):
    """A failure to report. msg is the script's own wording (numbers, pinned file names,
    device names); detail is outside text (a server message, a log line), kept only in the
    local raw/ folder; code is one of ERROR_CODES, for the shared report."""

    def __init__(self, msg, code="other", detail=None):
        super().__init__(msg)
        self.msg, self.code, self.detail = msg, code, detail

    def __str__(self):
        return self.msg + (f": {self.detail}" if self.detail else "")


# ---------------------------------------------------------------------------- pins

@dataclasses.dataclass(frozen=True)
class Pin:
    kind: str       # "llama" or "model"
    key: str        # cpu, vulkan, cuda, cudart; or a model key such as qwen3.5-2b
    repo: str
    revision: str
    file: str
    size: int
    sha256: str
    license: str
    optional: bool = False

    @property
    def url(self):
        if self.kind == "llama":
            return f"https://github.com/{self.repo}/releases/download/{self.revision}/{self.file}"
        return f"https://huggingface.co/{self.repo}/resolve/{self.revision}/{self.file}"

    @property
    def is_archive(self):
        return self.file.endswith(".tar.gz")


class PinError(ValueError):
    pass


_REPO_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$")
_FILE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]*$")
_KEY_RE = re.compile(r"^[a-z0-9][a-z0-9._-]*$")


def parse_pins(text):
    """Parse ai-bench.pins text into {(kind, key): Pin}; raise PinError naming the line."""
    pins = {}
    llama_tag = None                      # (tag, line) of the first llama entry
    for n, raw in enumerate(text.splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        f = line.split()
        if len(f) not in (8, 9):
            raise PinError(f"line {n}: expected 8 or 9 fields, got {len(f)}")
        kind, key, repo, rev, name, size, sha, lic = f[:8]
        optional = False
        if len(f) == 9:
            if f[8] != "optional":
                raise PinError(f"line {n}: 9th field must be 'optional'")
            optional = True
        if kind not in ("llama", "model"):
            raise PinError(f"line {n}: unknown kind {kind!r}")
        if not _KEY_RE.match(key):
            raise PinError(f"line {n}: bad key {key!r}")
        if kind == "llama" and key not in ("cpu", "vulkan", "cuda", "cudart"):
            raise PinError(f"line {n}: llama key must be cpu, vulkan, cuda or cudart")
        if not _REPO_RE.match(repo):
            raise PinError(f"line {n}: bad repository {repo!r}")
        if kind == "llama" and not re.fullmatch(r"b\d+", rev):
            raise PinError(f"line {n}: llama revision must be a release tag like b1234")
        if kind == "model" and not re.fullmatch(r"[0-9a-f]{40}", rev):
            raise PinError(f"line {n}: model revision must be a 40-hex commit")
        # A file name is one path component: no slashes, no "..", nothing hidden.
        if not _FILE_RE.match(name) or ".." in name:
            raise PinError(f"line {n}: bad file name {name!r}")
        if not size.isdigit() or int(size) <= 0:
            raise PinError(f"line {n}: size must be a positive integer")
        if not re.fullmatch(r"[0-9a-f]{64}", sha):
            raise PinError(f"line {n}: sha256 must be 64 lowercase hex digits")
        if lic not in LICENSES:
            raise PinError(f"line {n}: license {lic!r} is not apache-2.0 or mit")
        if (kind, key) in pins:
            raise PinError(f"line {n}: duplicate entry {kind} {key}")
        if kind == "llama":
            if llama_tag is None:
                llama_tag = (rev, n)
            elif rev != llama_tag[0]:
                raise PinError(f"line {n}: llama tag {rev} differs from {llama_tag[0]} on "
                               f"line {llama_tag[1]}; all llama entries share one release tag")
        pins[(kind, key)] = Pin(kind, key, repo, rev, name, int(size), sha, lic, optional)
    return pins


def _first_llama_tag(pins):
    return next(p.revision for (kind, _), p in pins.items() if kind == "llama")


def sha256_file(path, bufsize=1 << 20):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while chunk := f.read(bufsize):
            h.update(chunk)
    return h.hexdigest()


def verify_file(path, pin, check_hash=True):
    """Check a file against its pin. Returns (state, reason): state is "ok", "missing",
    "partial" (shorter than pinned), "oversize" or "bad-hash". Size is checked first so a
    partial file is never hashed; check_hash=False stops there."""
    try:
        size = os.stat(path).st_size
    except FileNotFoundError:
        return "missing", f"{pin.file} is missing"
    if size < pin.size:
        return "partial", f"{pin.file} is partial ({size} of {pin.size} bytes)"
    if size > pin.size:
        return "oversize", f"{pin.file} is {size} bytes, pinned {pin.size}"
    if not check_hash:
        return "ok", ""
    digest = sha256_file(path)
    if digest != pin.sha256:
        return "bad-hash", f"{pin.file} SHA-256 {digest} does not match the pin"
    return "ok", ""


def pin_path(cache, pin):
    """Where a pinned file lives in the cache (revision in the path, so updates coexist)."""
    if pin.kind == "llama":
        return os.path.join(cache, "llama", pin.revision, pin.file)
    return os.path.join(cache, "models", pin.repo.replace("/", "__"), pin.revision, pin.file)


# A verification record sits next to each cached file after a full SHA-256 check: the
# digest and the file's stat. While both still match, the file counts as verified without
# reading it again (first-use runs must not warm the file cache before the timed start).

def record_path(path):
    return path + ".verified"


def _stat_key(st):
    return {"size": st.st_size, "mtime_ns": st.st_mtime_ns, "ino": st.st_ino, "dev": st.st_dev}


def write_record(path, sha256, before=None):
    """Note a fully checked file's digest and stat next to it. before is the stat taken
    before hashing: if the file changed since, no record is written."""
    st = os.stat(path, follow_symlinks=False)
    if not stat.S_ISREG(st.st_mode) or (before is not None and _stat_key(before) != _stat_key(st)):
        return False
    tmp = record_path(path) + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump({"sha256": sha256, **_stat_key(st)}, f)
    os.replace(tmp, record_path(path))
    return True


def drop_record(path):
    try:
        os.remove(record_path(path))
    except FileNotFoundError:
        pass


def verified_quickly(path, pin):
    """True when path has a verification record matching both its current stat and the
    pin's size and SHA-256 (no reading of the file itself)."""
    try:
        st = os.stat(path, follow_symlinks=False)
        with open(record_path(path), encoding="utf-8") as f:
            rec = json.load(f)
    except (OSError, ValueError):
        return False
    return (stat.S_ISREG(st.st_mode) and st.st_size == pin.size and
            rec == {"sha256": pin.sha256, **_stat_key(st)})


def verify_and_record(path, pin):
    """verify_file with the full hash; on success write the verification record."""
    try:
        before = os.stat(path, follow_symlinks=False)
    except FileNotFoundError:
        return "missing", f"{pin.file} is missing"
    state, why = verify_file(path, pin)
    if state == "ok":
        write_record(path, pin.sha256, before)
    else:
        drop_record(path)
    return state, why


def download_pin(pin, cache, opener=None, log=print, chunk=1 << 20, allow_download=True):
    """Download a pinned file into the cache, resuming a .part file, and verify it before
    moving it into place. Returns the verified path; a file that doesn't verify is deleted
    and BenchError raised. Writing stops as soon as the server sends more than the pinned
    size. allow_download=False only accepts a cached copy (the run's download plan said
    none was needed)."""
    dest = pin_path(cache, pin)
    if verified_quickly(dest, pin):
        return dest
    if os.path.lexists(dest):
        if verify_and_record(dest, pin)[0] == "ok":
            return dest
        if not allow_download:
            raise BenchError(f"{pin.file} no longer matches its pin; run again to download it",
                             "verify")
        os.remove(dest)
    elif not allow_download:
        raise BenchError(f"{pin.file} is missing; run again to download it", "download")
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    part = dest + ".part"
    have = os.path.getsize(part) if os.path.exists(part) else 0
    if have > pin.size:
        os.remove(part)
        have = 0
    if have < pin.size:
        if not pin.url.startswith("https://"):
            raise BenchError(f"refusing a non-HTTPS URL for {pin.file}", "download")
        req = urllib.request.Request(pin.url, headers={"User-Agent": f"vesper-ai-bench/{VERSION}"})
        if have:
            req.add_header("Range", f"bytes={have}-")
        opener = opener or urllib.request.build_opener()
        log(f"  downloading {pin.file} ({pin.size / GiB:.2f} GiB"
            + (f", resuming at {have / GiB:.2f}" if have else "") + ")")
        with opener.open(req, timeout=60) as resp:
            # A server that ignores Range sends the whole file again: start over.
            resumed = bool(have) and getattr(resp, "status", 200) == 206
            headers = getattr(resp, "headers", None)
            span = headers.get("Content-Range") if resumed and headers is not None else None
            if span is not None and not span.startswith(f"bytes {have}-"):
                raise BenchError(f"the server resumed {pin.file} at the wrong offset", "download")
            written = have if resumed else 0
            too_long = False
            with open(part, "ab" if resumed else "wb") as out:
                while block := resp.read(chunk):
                    if written + len(block) > pin.size:
                        too_long = True
                        break
                    out.write(block)
                    written += len(block)
            if too_long:
                os.remove(part)
                raise BenchError(f"the server sent more than the pinned {pin.size} bytes of "
                                 f"{pin.file}", "download")
    before = os.stat(part)
    state, reason = verify_file(part, pin)
    if state != "ok":
        if state != "partial":
            os.remove(part)
        raise BenchError(f"download did not verify: {reason}", "verify")
    os.replace(part, dest)
    write_record(dest, pin.sha256, before)
    return dest


# --------------------------------------------------------------- safe extraction

def unpack(archive, folder, free_bytes=None):
    """Unpack a tar archive into folder (created if needed) with Python's "data" filter: no
    absolute paths, no "..", no links or devices leaving the folder. free_bytes, if given,
    is a callable(path) used to check room for the unpacked size first."""
    if not hasattr(tarfile, "data_filter"):
        raise BenchError("this Python has no tarfile extraction filters; use 3.11.4 or newer",
                         "archive")
    os.makedirs(folder, exist_ok=True)
    try:
        with tarfile.open(archive, "r:*") as tar:
            unpacked = sum(m.size for m in tar.getmembers() if m.isfile())
            free = (free_bytes or (lambda p: shutil.disk_usage(p).free))(folder)
            if unpacked > free:
                raise BenchError(f"not enough disk to unpack: {unpacked / GiB:.2f} GiB needed",
                                 "disk")
            tar.extractall(folder, filter="data")
    except tarfile.FilterError as e:
        raise BenchError(f"unsafe archive {os.path.basename(archive)}: {type(e).__name__}",
                         "archive") from None
    except tarfile.TarError as e:
        raise BenchError(f"bad archive {os.path.basename(archive)}", "archive",
                         detail=str(e)) from None


def safe_extract(archive, dest, free_bytes=None):
    """Unpack a tar archive (see unpack) into a private staging folder next to dest, then
    move it to dest in one rename. dest must not exist: an install is never swapped in
    place. On any error the staging folder is removed and nothing is left behind."""
    dest = os.path.abspath(dest)
    if os.path.lexists(dest):
        raise BenchError(f"{os.path.basename(dest)} already exists", "install")
    parent = os.path.dirname(dest)
    os.makedirs(parent, exist_ok=True)
    staging = tempfile.mkdtemp(prefix=".staging-", dir=parent)
    try:
        unpack(archive, staging, free_bytes)
        os.rename(staging, dest)
        staging = None
    finally:
        if staging:
            shutil.rmtree(staging, ignore_errors=True)
    return dest


MANIFEST = ".vesper-manifest.json"


def scan_install(top):
    """{relative path: {"sha256": hex} or {"link": target}} for everything under top except
    the manifest; None if it holds anything else (a device, a socket, a FIFO)."""
    out = {}
    for d, dirs, files in os.walk(top):
        dirs.sort()
        for name in sorted(files) + [x for x in dirs if os.path.islink(os.path.join(d, x))]:
            path = os.path.join(d, name)
            rel = os.path.relpath(path, top)
            if rel == MANIFEST:
                continue
            st = os.lstat(path)
            if stat.S_ISLNK(st.st_mode):
                out[rel] = {"link": os.readlink(path)}
            elif stat.S_ISREG(st.st_mode):
                out[rel] = {"sha256": sha256_file(path)}
            else:
                return None
    return out


def write_manifest(top, pins_digest):
    with open(os.path.join(top, MANIFEST), "w", encoding="utf-8") as f:
        json.dump({"pins": pins_digest, "files": scan_install(top)}, f, indent=0, sort_keys=True)


def check_install(top, pins_digest):
    """Whether an installed build still matches its manifest: every file present with its
    SHA-256, no file added, every link pointing where it did. Returns (ok, reason)."""
    if os.path.islink(top) or not os.path.isdir(top):
        return False, "not a folder"
    try:
        with open(os.path.join(top, MANIFEST), encoding="utf-8") as f:
            manifest = json.load(f)
    except (OSError, ValueError):
        return False, "no readable manifest"
    if not isinstance(manifest, dict) or manifest.get("pins") != pins_digest:
        return False, "manifest is for other pins"
    if scan_install(top) != manifest.get("files"):
        return False, "installed files differ from the manifest"
    return True, ""


def install_build(parts, top, pins_digest, free_bytes=None):
    """Install a build: parts is [(archive, subfolder)] (the build, and for CUDA its runtime
    in "cudart"), unpacked together into one private staging folder with a manifest, then
    published under top with one rename. top must not exist."""
    top = os.path.abspath(top)
    if os.path.lexists(top):
        raise BenchError(f"{os.path.basename(top)} already exists", "install")
    parent = os.path.dirname(top)
    os.makedirs(parent, exist_ok=True)
    staging = tempfile.mkdtemp(prefix=".staging-", dir=parent)
    try:
        for archive, sub in parts:
            unpack(archive, os.path.join(staging, sub) if sub else staging, free_bytes)
        write_manifest(staging, pins_digest)
        os.rename(staging, top)
        staging = None
    finally:
        if staging:
            shutil.rmtree(staging, ignore_errors=True)
    return top


def find_file(top, name):
    """First regular file called name under top (archives differ in their layout)."""
    for d, dirs, files in os.walk(top):
        dirs.sort()
        if name in files and os.path.isfile(os.path.join(d, name)):
            return os.path.join(d, name)
    return None


def lib_dirs(top):
    """Folders under top holding shared libraries, for LD_LIBRARY_PATH."""
    out = []
    for d, dirs, files in os.walk(top):
        dirs.sort()
        if any(".so" in f for f in files):
            out.append(d)
    return out


# ------------------------------------------------------------------ devices

@dataclasses.dataclass(frozen=True)
class Device:
    name: str          # as llama.cpp names it: Vulkan0, CUDA0
    backend: str       # Vulkan, CUDA
    index: int
    description: str
    total_mib: int
    free_mib: int


_DEVICE_RE = re.compile(r"^\s*([A-Za-z][A-Za-z_]*?)(\d+):\s+(.*?)\s+\((\d+) MiB, (\d+) MiB free\)\s*$")
BACKEND_PREFIX = {"vulkan": "Vulkan", "cuda": "CUDA"}


def parse_list_devices(text):
    """Parse `llama-server --list-devices` output into Devices; other lines are ignored."""
    out = []
    for line in text.splitlines():
        m = _DEVICE_RE.match(line)
        if m:
            out.append(Device(m[1] + m[2], m[1], int(m[2]), m[3], int(m[4]), int(m[5])))
    return out


def select_device(devices, backend, wanted=None):
    """Pick the device a run uses. Returns (Device or None, error or None). cpu uses no
    device; a GPU backend needs exactly one candidate unless one is named."""
    if backend == "cpu":
        return None, None
    prefix = BACKEND_PREFIX[backend]
    cands = [d for d in devices if d.backend == prefix]
    if wanted:
        for d in cands:
            if d.name == wanted:
                return d, None
        listed = ", ".join(d.name for d in cands) or "none"
        return None, f"{wanted} is not listed by the {backend} build (listed: {listed})"
    if not cands:
        return None, f"the {backend} build lists no {prefix} device"
    if len(cands) > 1:
        return None, (f"several {prefix} devices ({', '.join(d.name for d in cands)}): "
                      f"name one with --device {backend}=NAME")
    return cands[0], None


_OFFLOAD_RE = re.compile(r"offloaded (\d+)/(\d+) layers to GPU")
_USING_RE = re.compile(r"using device ([A-Za-z][A-Za-z_]*\d+) \(")
_BUFFER_RE = re.compile(r"(\S+) (model|KV) buffer size\s*=\s*([\d.]+) MiB")


def _is_device_buffer(name):
    return re.fullmatch(r"[A-Za-z]+\d+", name) is not None


def check_offload(log_text, backend, device_name, placement="full"):
    """Check from the server's load log where the model went. Returns (valid, reason,
    info). A CPU run must put nothing on a GPU; a GPU run must offload every layer to its
    named device and no other. A fallback or unexpected split makes the run invalid."""
    info = {"offloaded": None, "layers": None, "devices": [], "buffers": {}, "kv": {}}
    m = None
    for m in _OFFLOAD_RE.finditer(log_text):
        pass
    if m:
        info["offloaded"], info["layers"] = int(m[1]), int(m[2])
    info["devices"] = sorted(set(_USING_RE.findall(log_text)))
    for name, kind, mib in _BUFFER_RE.findall(log_text):
        info["buffers"][name] = info["buffers"].get(name, 0.0) + float(mib)
        if kind == "KV":
            info["kv"][name] = info["kv"].get(name, 0.0) + float(mib)
    gpu_buffers = sorted(n for n in info["buffers"] if _is_device_buffer(n))

    if backend == "cpu":
        if info["devices"] or gpu_buffers:
            return False, f"CPU run used a GPU ({', '.join(info['devices'] or gpu_buffers)})", info
        if info["offloaded"]:
            return False, f"CPU run offloaded {info['offloaded']} layers", info
        return True, "", info

    if info["offloaded"] is None:
        return False, "no offload line in the load log (log format changed?)", info
    others = sorted((set(info["devices"]) | set(gpu_buffers)) - {device_name})
    if device_name not in info["devices"] and device_name not in gpu_buffers:
        return False, (f"fell back: the server used {', '.join(others) or 'no GPU'} "
                       f"instead of {device_name}"), info
    if others:
        return False, f"model split onto {', '.join(others)} besides {device_name}", info
    if info["offloaded"] != info["layers"]:
        return False, f"only {info['offloaded']}/{info['layers']} layers on {device_name}", info
    if placement == "experts-in-ram":
        # Only the expert weights belong in RAM; the KV cache stays on the GPU.
        cpu_model = [n for n in info["buffers"]
                     if n.startswith("CPU") and info["buffers"][n] > info["kv"].get(n, 0.0)]
        if not cpu_model:
            return False, "experts were not kept in RAM (no CPU model buffer)", info
        cpu_kv = sorted(n for n in info["kv"] if not _is_device_buffer(n))
        if cpu_kv:
            return False, f"KV cache went to {', '.join(cpu_kv)} instead of {device_name}", info
        # Positive evidence is required: a log without KV lines proves nothing.
        if not info["kv"].get(device_name, 0) > 0:
            return False, f"no KV buffer on {device_name} in the load log", info
    return True, "", info


# ------------------------------------------------------------ streamed output

class SSEParser:
    """Incremental server-sent-events parser: feed bytes, get each event's data string."""

    def __init__(self):
        self._buf = b""
        self._data = []

    def feed(self, chunk):
        self._buf += chunk
        out = []
        while (i := self._buf.find(b"\n")) >= 0:
            line, self._buf = self._buf[:i], self._buf[i + 1:]
            if line.endswith(b"\r"):
                line = line[:-1]
            if not line:
                if self._data:
                    out.append("\n".join(self._data))
                    self._data = []
                continue
            if line.startswith(b":"):
                continue                       # comment / keep-alive
            field, _, value = line.partition(b":")
            if value.startswith(b" "):
                value = value[1:]
            if field == b"data":
                self._data.append(value.decode("utf-8", "replace"))
        return out

    def close(self):
        """Events left when the stream ends without a final blank line."""
        out = self.feed(b"\n") if self._buf else []
        if self._data:
            out.append("\n".join(self._data))
            self._data = []
        return out


def visible_content(text):
    """True when answer text holds something printable: whitespace and a leading
    <think>...</think> block (thinking printed into the answer) don't count."""
    s = text.lstrip()
    if s and "<think>".startswith(s):
        return False                      # maybe the start of a <think> tag split across deltas
    if s.startswith("<think>"):
        end = s.find("</think>")
        if end < 0:
            return False
        s = s[end + len("</think>"):]
    return any(c.isprintable() and not c.isspace() for c in s)


def scan_stream(chunks, t0, clock):
    """Read a streamed chat completion. chunks yields bytes; clock() is monotonic time and
    t0 the time the request was sent. Returns first_visible (seconds after t0 of the first
    printable answer text, or None), content, reasoning, timings, usage, events and done.
    Role-only deltas, whitespace and reasoning_content never count as visible."""
    res = {"first_visible": None, "content": "", "reasoning": "", "timings": None,
           "usage": None, "events": 0, "done": False}
    parser = SSEParser()

    def handle(data):
        if data.strip() == "[DONE]":
            res["done"] = True
            return
        try:
            ev = json.loads(data)
        except ValueError:
            raise BenchError("server sent an event that is not JSON", "server_stream") from None
        res["events"] += 1
        if isinstance(ev, dict) and ev.get("error"):
            err = ev["error"]
            msg = err.get("message") if isinstance(err, dict) else str(err)
            raise BenchError("server error in stream", "server_stream", detail=str(msg))
        if not isinstance(ev, dict):
            return
        for ch in ev.get("choices") or []:
            delta = ch.get("delta") or {}
            if isinstance(delta.get("content"), str):
                res["content"] += delta["content"]
            elif isinstance(ch.get("text"), str):          # /completion-style events
                res["content"] += ch["text"]
            if isinstance(delta.get("reasoning_content"), str):
                res["reasoning"] += delta["reasoning_content"]
        if res["first_visible"] is None and visible_content(res["content"]):
            res["first_visible"] = clock() - t0
        if isinstance(ev.get("timings"), dict):
            res["timings"] = ev["timings"]
        if isinstance(ev.get("usage"), dict):
            res["usage"] = ev["usage"]

    for chunk in chunks:
        for data in parser.feed(chunk):
            handle(data)
    for data in parser.close():
        handle(data)
    return res


def check_counts(timings, expected_prompt, expected_answer, tolerance=PROMPT_TOLERANCE):
    """Check the server's own token counts for one request. Returns a list of problems
    (empty when fine): prompt-cache use, a prompt that isn't the expected length after
    templating, or an answer that isn't the fixed length."""
    if not isinstance(timings, dict):
        return ["the server sent no timings"]
    problems = []
    if timings.get("cache_n", 0):
        problems.append(f"{timings['cache_n']} prompt tokens came from the cache")
    pn = timings.get("prompt_n")
    if not isinstance(pn, int):
        problems.append("no prompt token count")
    elif expected_prompt is None:
        problems.append("expected prompt length unknown (no apply-template answer)")
    elif abs(pn - expected_prompt) > tolerance:
        problems.append(f"evaluated {pn} prompt tokens, expected {expected_prompt}")
    if expected_answer is not None:
        gn = timings.get("predicted_n")
        if gn != expected_answer:
            problems.append(f"generated {gn} tokens, expected {expected_answer}")
    return problems


def check_props(props, threads=None):
    """Check the server's /props against the settings we asked for. Returns problems."""
    problems = []
    gen = props.get("default_generation_settings") or {}
    n_ctx = gen.get("n_ctx", props.get("n_ctx"))
    if n_ctx != CTX:
        problems.append(f"context is {n_ctx}, expected {CTX}")
    slots = props.get("total_slots")
    if slots != 1:
        problems.append(f"{slots} slots, expected 1")
    return problems


def combine_thinking(checks):
    """One thinking state from the off/on/off checks of every pass: a failure in any pass
    fails, and it passes only when every pass passed."""
    if not checks:
        return {"state": "unmeasured", "reason": "not run"}
    for want_fail in (True, False):
        for c in checks:
            if (c["state"] == "fail") == want_fail and c["state"] != "pass":
                return dict(c)
    return {"state": "pass", "reason": ""}


def thinking_verdict(off1, on, off2):
    """Thinking off, on, off: off must stay off after an on request. Each argument is a
    scan_stream result. Returns (state, reason)."""
    def leaked(r):
        return r["reasoning"].strip() or "<think>" in r["content"]
    if leaked(off1):
        return "fail", "thinking was on in the first 'off' request"
    if leaked(off2):
        return "fail", "thinking stayed on after an 'on' request"
    if not on["reasoning"].strip() and "<think>" not in on["content"]:
        return "inconclusive", "the 'on' request showed no reasoning, so the switch wasn't exercised"
    return "pass", ""


# ------------------------------------------------------------------- samplers

class Root:
    """/proc, /sys and /etc under a root folder; "/" on a real run, a fake tree in tests."""

    def __init__(self, root="/"):
        self.root = root

    def path(self, *parts):
        return os.path.join(self.root, *parts)

    def read(self, *parts):
        try:
            with open(self.path(*parts), encoding="utf-8", errors="replace") as f:
                return f.read()
        except OSError:
            return None


def parse_meminfo(text):
    """/proc/meminfo -> {field: bytes} (kB values converted)."""
    out = {}
    for line in (text or "").splitlines():
        m = re.match(r"^(\w+(?:\(\w+\))?):\s+(\d+)(?:\s+kB)?\s*$", line)
        if m:
            out[m[1]] = int(m[2]) * (1024 if line.rstrip().endswith("kB") else 1)
    return out


def parse_vmstat(text):
    out = {}
    for line in (text or "").splitlines():
        parts = line.split()
        if len(parts) == 2 and parts[1].isdigit():
            out[parts[0]] = int(parts[1])
    return out


def parse_psi(text):
    """/proc/pressure/memory -> {"some": {"avg10": float, ..., "total": int}, "full": ...}."""
    out = {}
    for line in (text or "").splitlines():
        parts = line.split()
        if not parts or parts[0] not in ("some", "full"):
            continue
        vals = {}
        for kv in parts[1:]:
            k, _, v = kv.partition("=")
            try:
                vals[k] = int(v) if k == "total" else float(v)
            except ValueError:
                pass
        out[parts[0]] = vals
    return out


def parse_status_kb(text, field):
    """A kB field (VmHWM, VmRSS) from /proc/<pid>/status, in bytes, or None."""
    m = re.search(rf"^{field}:\s+(\d+)\s+kB", text or "", re.M)
    return int(m[1]) * 1024 if m else None


def amd_cards(root):
    """amdgpu cards with memory counters: [card name] (card0, card1, ...)."""
    base = root.path("sys", "class", "drm")
    out = []
    try:
        names = sorted(os.listdir(base))
    except OSError:
        return out
    for name in names:
        if not re.fullmatch(r"card\d+", name):
            continue
        dev = os.path.join("sys", "class", "drm", name, "device")
        if (root.read(dev, "vendor") or "").strip() == "0x1002" and \
                root.read(dev, "mem_info_vram_total") is not None:
            out.append(name)
    return out


def read_amdgpu_mem(root, card):
    """VRAM and GTT used/total in bytes for one amdgpu card (None where unreadable).
    On an APU (680M) most GPU memory is GTT, which is system RAM."""
    dev = ("sys", "class", "drm", card, "device")
    out = {}
    for key in ("vram_used", "vram_total", "gtt_used", "gtt_total"):
        raw = (root.read(*dev, f"mem_info_{key}") or "").strip()
        out[key] = int(raw) if raw.isdigit() else None
    return out


def parse_pp_dpm(text):
    """The active clock in MHz from amdgpu pp_dpm_sclk ("1: 2200Mhz *")."""
    for line in (text or "").splitlines():
        if line.rstrip().endswith("*"):
            m = re.search(r"(\d+)\s*Mhz", line, re.I)
            if m:
                return int(m[1])
    return None


NVIDIA_GPU_FIELDS = ("index", "name", "driver_version", "memory.total", "memory.used",
                     "memory.free", "temperature.gpu", "clocks.sm")


def _nv_value(v):
    v = v.strip()
    if not v or v.startswith("[") or v in ("N/A", "Not Supported"):
        return None
    try:
        return int(v)
    except ValueError:
        try:
            return float(v)
        except ValueError:
            return v


def parse_nvidia_gpus(text):
    """nvidia-smi --query-gpu=<NVIDIA_GPU_FIELDS> --format=csv,noheader,nounits -> dicts.
    Memory is MiB. No UUIDs or serials are asked for."""
    out = []
    for line in (text or "").splitlines():
        parts = [p.strip() for p in line.split(",")]
        if len(parts) != len(NVIDIA_GPU_FIELDS):
            continue
        row = {k: _nv_value(v) for k, v in zip(NVIDIA_GPU_FIELDS, parts)}
        if not isinstance(row["index"], int):
            continue
        row["name"] = parts[1]
        row["driver_version"] = parts[2]
        out.append(row)
    return out


def parse_nvidia_apps(text):
    """nvidia-smi --query-compute-apps=pid,used_memory --format=csv,noheader,nounits ->
    {pid: MiB}, summed over GPUs."""
    out = {}
    for line in (text or "").splitlines():
        parts = [p.strip() for p in line.split(",")]
        if len(parts) == 2 and parts[0].isdigit() and isinstance(_nv_value(parts[1]), int):
            out[int(parts[0])] = out.get(int(parts[0]), 0) + _nv_value(parts[1])
    return out


def driver_meets(version, minimum=CUDA_MIN_DRIVER):
    """True when an NVIDIA driver version string ("570.86.15") is at least minimum."""
    nums = re.findall(r"\d+", version or "")
    if len(nums) < 2:
        return False
    return tuple(int(n) for n in nums[:2]) >= tuple(minimum)


def read_temps(root):
    """hwmon temperatures: [(chip, label, degrees C)]."""
    out = []
    base = root.path("sys", "class", "hwmon")
    try:
        mons = sorted(os.listdir(base))
    except OSError:
        return out
    for mon in mons:
        chip = (root.read("sys", "class", "hwmon", mon, "name") or "").strip()
        try:
            files = sorted(os.listdir(os.path.join(base, mon)))
        except OSError:
            continue
        for f in files:
            m = re.fullmatch(r"temp(\d+)_input", f)
            if not m:
                continue
            raw = (root.read("sys", "class", "hwmon", mon, f) or "").strip()
            if not raw.lstrip("-").isdigit():
                continue
            label = (root.read("sys", "class", "hwmon", mon, f"temp{m[1]}_label") or "").strip()
            out.append((chip, label or f"temp{m[1]}", int(raw) / 1000.0))
    return out


def cpu_temp(temps):
    """The CPU package temperature from read_temps output, or None."""
    prefer = [("k10temp", "Tctl"), ("zenpower", "Tdie"), ("coretemp", "Package id 0")]
    for chip, label in prefer:
        for c, l, v in temps:
            if c == chip and l == label:
                return v
    for c, _l, v in temps:
        if c in ("k10temp", "coretemp", "zenpower", "cpu_thermal"):
            return v
    return None


def gpu_temp(temps):
    for c, l, v in temps:
        if c == "amdgpu" and l in ("edge", "junction", "temp1"):
            return v
    return None


def power_source(root):
    """"ac", "battery", "desktop" (no battery and no mains entry) or "unknown"."""
    base = root.path("sys", "class", "power_supply")
    try:
        names = sorted(os.listdir(base))
    except FileNotFoundError:
        return "desktop"
    except OSError:
        return "unknown"
    has_battery = online = False
    for n in names:
        typ = (root.read("sys", "class", "power_supply", n, "type") or "").strip()
        if typ == "Battery":
            # Peripheral batteries (mice) have scope Device; they don't power the machine.
            if (root.read("sys", "class", "power_supply", n, "scope") or "").strip() != "Device":
                has_battery = True
        elif typ in ("Mains", "USB", "USB_C", "USB_PD"):
            if (root.read("sys", "class", "power_supply", n, "online") or "").strip() == "1":
                online = True
    if online:
        return "ac"
    if has_battery:
        return "battery"
    return "desktop" if not names else "unknown"


def on_ac(source):
    return source in ("ac", "desktop")


def cpu_mhz(root):
    """Average current CPU clock in MHz from cpufreq, or None."""
    base = root.path("sys", "devices", "system", "cpu")
    vals = []
    try:
        names = os.listdir(base)
    except OSError:
        return None
    for n in names:
        if re.fullmatch(r"cpu\d+", n):
            raw = (root.read("sys", "devices", "system", "cpu", n, "cpufreq",
                             "scaling_cur_freq") or "").strip()
            if raw.isdigit():
                vals.append(int(raw) / 1000.0)
    return round(sum(vals) / len(vals)) if vals else None


def physical_cores(cpuinfo):
    """Physical cores from /proc/cpuinfo (unique physical id, core id), or None."""
    seen = set()
    phys = core = None
    for line in (cpuinfo or "").splitlines() + [""]:
        if not line.strip():
            if core is not None:
                seen.add((phys, core))
            phys = core = None
            continue
        k, _, v = line.partition(":")
        k = k.strip()
        if k == "physical id":
            phys = v.strip()
        elif k == "core id":
            core = v.strip()
    return len(seen) or None


def cpu_flags(cpuinfo):
    m = re.search(r"^flags\s*:\s*(.*)$", cpuinfo or "", re.M)
    return set(m[1].split()) if m else set()


def cpu_model(cpuinfo):
    m = re.search(r"^model name\s*:\s*(.*)$", cpuinfo or "", re.M)
    return m[1].strip() if m else None


def cuda_smi_index(cuda_index, env=None):
    """The nvidia-smi index of llama.cpp's CUDA<n>, or (None, reason). CUDA_DEVICE_ORDER=
    PCI_BUS_ID (set for every run) makes CUDA's order match nvidia-smi's; with
    CUDA_VISIBLE_DEVICES set, CUDA<n> is the n-th listed GPU. UUIDs or MIG instances there
    can't be matched to nvidia-smi rows."""
    env = os.environ if env is None else env
    visible = env.get("CUDA_VISIBLE_DEVICES")
    if visible is None:
        return cuda_index, ""
    listed = [p.strip() for p in visible.split(",")]
    if not all(p.isdigit() for p in listed):
        return None, ("CUDA_VISIBLE_DEVICES is not a list of plain GPU indexes (UUIDs or MIG), "
                      "so this GPU can't be matched to nvidia-smi")
    if cuda_index >= len(listed):
        return None, "CUDA_VISIBLE_DEVICES lists fewer GPUs than llama.cpp reported"
    return int(listed[cuda_index]), ""


def telemetry_for(device, cards, root, nvidia, env=None):
    """Map a llama.cpp device to where its memory is read. Returns ("amdgpu", card),
    ("nvidia", index) or (None, reason)."""
    if device is None:
        return None, "cpu run"
    desc = device.description.lower()
    if device.backend == "CUDA":
        index, why = cuda_smi_index(device.index, env)
        if index is None:
            return None, why
        if any(g["index"] == index for g in nvidia):
            return "nvidia", index
        return None, "nvidia-smi doesn't list this GPU"
    if "nvidia" in desc or "geforce" in desc or "rtx" in desc:
        named = [g for g in nvidia if g["name"] and g["name"].lower() in desc]
        if len(named) == 1:
            return "nvidia", named[0]["index"]
        return None, "can't tell which NVIDIA GPU this Vulkan device is"
    if "amd" in desc or "radeon" in desc or "radv" in desc:
        if len(cards) == 1:
            return "amdgpu", cards[0]
        total = device.total_mib * MiB
        near = [c for c in cards
                if (read_amdgpu_mem(root, c)["vram_total"] or 0) and
                abs(read_amdgpu_mem(root, c)["vram_total"] - total) <= 0.1 * total]
        if len(near) == 1:
            return "amdgpu", near[0]
        return None, "can't tell which AMD card this Vulkan device is"
    return None, "no telemetry for this GPU vendor"


class Sampler:
    """Samples memory, pressure, swap, temperatures and GPU memory in a thread.
    pid() gives the server pid to read VmHWM from (or None between servers)."""

    def __init__(self, root, telemetry=None, nvidia_smi=None, interval=0.5):
        self.root = root
        self.telemetry = telemetry or (None, None)
        self.nvidia_smi = nvidia_smi
        self.interval = interval
        self.samples = []
        self.pid = None
        self._stop = threading.Event()
        self._thread = None
        self._lock = threading.Lock()

    def sample_once(self):
        r = self.root
        mem = parse_meminfo(r.read("proc", "meminfo"))
        vm = parse_vmstat(r.read("proc", "vmstat"))
        psi = parse_psi(r.read("proc", "pressure", "memory"))
        s = {"t": time.monotonic(), "mem_available": mem.get("MemAvailable"),
             "swap_used": (mem["SwapTotal"] - mem["SwapFree"])
             if "SwapTotal" in mem and "SwapFree" in mem else None,
             "pswpin": vm.get("pswpin"), "pswpout": vm.get("pswpout"),
             "psi_some_total": psi.get("some", {}).get("total"),
             "psi_full_total": psi.get("full", {}).get("total"),
             "psi_some_avg10": psi.get("some", {}).get("avg10"),
             "power": power_source(r)}
        pid = self.pid
        if pid:
            st = r.read("proc", str(pid), "status")
            s["vmhwm"] = parse_status_kb(st, "VmHWM")
            s["vmrss"] = parse_status_kb(st, "VmRSS")
        temps = read_temps(r)
        s["cpu_temp"], s["gpu_temp"] = cpu_temp(temps), gpu_temp(temps)
        kind, which = self.telemetry
        if kind == "amdgpu":
            s.update(read_amdgpu_mem(r, which))
        elif kind == "nvidia" and self.nvidia_smi:
            gpus = parse_nvidia_gpus(self.nvidia_smi("gpus"))
            g = next((g for g in gpus if g["index"] == which), None)
            if g:
                s["nv_used_mib"], s["nv_free_mib"] = g["memory.used"], g["memory.free"]
                s["nv_total_mib"] = g["memory.total"]
            if pid:
                s["nv_server_mib"] = parse_nvidia_apps(self.nvidia_smi("apps")).get(pid, 0)
        with self._lock:
            self.samples.append(s)
        return s

    def mark(self):
        with self._lock:
            return len(self.samples)

    def since(self, start):
        with self._lock:
            return list(self.samples[start:])

    def _loop(self):
        while not self._stop.is_set():
            try:
                self.sample_once()
            except Exception:        # a sampler hiccup must not end the run
                pass
            self._stop.wait(self.interval)

    def start(self):
        self._thread = start_thread(self._loop)

    def stop(self):
        self._stop.set()
        if self._thread:
            self._thread.join(5)


def summarize_samples(samples):
    """Memory summary for a block of samples (see Sampler.sample_once for the fields)."""
    def vals(k):
        return [s[k] for s in samples if s.get(k) is not None]

    def delta(k):
        v = vals(k)
        return v[-1] - v[0] if len(v) >= 2 else None

    def lo(k):
        v = vals(k)
        return min(v) if v else None

    def hi(k):
        v = vals(k)
        return max(v) if v else None

    vram_free = [s["vram_total"] - s["vram_used"] for s in samples
                 if s.get("vram_total") is not None and s.get("vram_used") is not None]
    power = []
    for s in samples:
        if s.get("power") and (not power or power[-1] != s["power"]):
            power.append(s["power"])
    return {
        "samples": len(samples),
        "mem_available_min": lo("mem_available"),
        "swap_in_pages": delta("pswpin"), "swap_out_pages": delta("pswpout"),
        "swap_used_max": hi("swap_used"),
        "psi_some_us": delta("psi_some_total"), "psi_full_us": delta("psi_full_total"),
        "psi_some_avg10_max": hi("psi_some_avg10"),
        "server_vmhwm": hi("vmhwm"),
        "vram_used_max": hi("vram_used"), "vram_total": hi("vram_total"),
        "vram_free_min": min(vram_free) if vram_free else None,
        "gtt_used_max": hi("gtt_used"), "gtt_total": hi("gtt_total"),
        "nv_free_min_mib": lo("nv_free_mib"), "nv_used_max_mib": hi("nv_used_mib"),
        "nv_server_max_mib": hi("nv_server_mib"),
        # Device memory used by others (Brave, KWin) at the server's peak.
        "nv_others_mib": max((s["nv_used_mib"] - s.get("nv_server_mib", 0)) for s in samples
                             if s.get("nv_used_mib") is not None) if vals("nv_used_mib") else None,
        "cpu_temp_max": hi("cpu_temp"), "gpu_temp_max": hi("gpu_temp"),
        "power_sources": power,
    }


# ------------------------------------------------------------------ statistics

def p95_nearest_rank(values):
    """95th percentile by nearest rank: the ceil(0.95 n)-th smallest. With 5 values that
    is the largest."""
    v = sorted(x for x in values if x is not None)
    if not v:
        return None
    return v[math.ceil(0.95 * len(v)) - 1]


def median_spread(values):
    """{"median", "min", "max", "spread"}: spread is (max - min) / median."""
    v = sorted(x for x in values if x is not None)
    if not v:
        return None
    med = statistics.median(v)
    return {"median": med, "min": v[0], "max": v[-1],
            "spread": (v[-1] - v[0]) / med if med else None}


# ------------------------------------------------------------------------ gates

STATES = ("pass", "fail", "inconclusive", "unmeasured")
SCREEN_CAP = "screen mode can't pass a gate"


def evaluate_gate(values, threshold, *, stat, higher_is_better, mode, expected_n=0,
                  caps=(), unmeasured_reason="not measured"):
    """One gate's state from its measurements.

    stat: "p95" (nearest rank), "median" or "min". A latency gate passes when the stat is
    strictly under threshold; a higher-is-better gate when it is at or over it.
    Only a --qualify run with no caps and at least expected_n values can pass. Otherwise
    a result that would pass is "inconclusive"; one that misses is "fail", except a p95
    miss whose median still passes, which is "inconclusive" (with few trials p95 is the
    single slowest one). No values: "unmeasured".
    Returns {"state", "value", "median", "n", "reason"}."""
    v = [x for x in values if x is not None and not (isinstance(x, float) and math.isnan(x))]
    if not v:
        return {"state": "unmeasured", "value": None, "median": None, "n": 0,
                "reason": unmeasured_reason}
    value = {"p95": p95_nearest_rank, "median": statistics.median, "min": min}[stat](v)
    med = statistics.median(v)

    def ok(x):
        return x >= threshold if higher_is_better else x < threshold

    out = {"state": None, "value": value, "median": med, "n": len(v), "reason": ""}
    limits = list(caps)
    if mode != "qualify":
        limits.insert(0, SCREEN_CAP)
    if expected_n and len(v) < expected_n:
        limits.append(f"only {len(v)} of {expected_n} trials valid")
    if ok(value):
        out["state"] = "inconclusive" if limits else "pass"
        out["reason"] = "; ".join(limits)
    elif stat == "p95" and limits and ok(med):
        out["state"] = "inconclusive"
        out["reason"] = "; ".join(["p95 missed but the median passed"] + limits)
    else:
        out["state"] = "fail"
    return out


# ------------------------------------------------------------------ the report

# Allowlist of what results.json may hold. Leaves: "str" (free text, cleaned), "num",
# "bool", "sha" (64 hex), "states", "code" (one of ERROR_CODES), "version" (reduced to a
# version number), "name" (a hardware or system name, reduced to plain words), "devname"
# (a llama.cpp device such as Vulkan0), "screen" (a mode such as 1920x1080@60). Lists use
# a one-element list with the item schema. "*" in a dict allows other keys whose name
# passes the "*key" check ("ident": a lowercase identifier; "buffer": a llama.cpp buffer
# name) and holds no secret word.
_GATE = {"gate": "str", "config": "str", "backend": "str", "state": "states", "value": "num",
         "median": "num", "threshold": "num", "unit": "str", "stat": "str", "n": "num",
         "reason": "str"}
_TRIAL = {"state": "str", "prompt": "num", "first_content_s": "num", "launch_to_ready_s": "num",
          "prompt_tokens": "num", "expected_prompt_tokens": "num", "answer_tokens": "num",
          "prompt_tok_s": "num", "gen_tok_s": "num", "problems": ["str"],
          "memory_samples": "num", "mem_available_min": "num"}
_MEMORY = {"samples": "num", "mem_available_min": "num", "swap_in_pages": "num",
           "swap_out_pages": "num", "swap_used_max": "num", "psi_some_us": "num",
           "psi_full_us": "num", "psi_some_avg10_max": "num", "server_vmhwm": "num",
           "vram_used_max": "num", "vram_total": "num", "vram_free_min": "num",
           "gtt_used_max": "num", "gtt_total": "num", "nv_free_min_mib": "num",
           "nv_used_max_mib": "num", "nv_server_max_mib": "num", "nv_others_mib": "num",
           "cpu_temp_max": "num", "gpu_temp_max": "num", "power_sources": ["str"]}
_THINKING = {"state": "str", "reason": "str"}
REPORT_SCHEMA = {
    "schema": "num",
    "script": {"version": "version", "sha256": "sha", "pins_sha256": "sha", "pages_sha256": "sha",
               "tasks_sha256": "sha", "llama_tag": "version"},
    "run": {"date": "str", "mode": "str", "tier": "str", "tier_source": "str",
            "backends": ["str"], "trials": "num", "first_use": "bool",
            "uptime_min": "num", "sustained_min": "num", "no_browser": "bool",
            "caps": ["str"], "started_power": "str", "power_changes": ["str"],
            "duration_min": "num", "interrupted": "bool", "error": "str", "error_code": "code"},
    "system": {"kernel": "version", "distro": "name", "install": "str", "session": "name",
               "desktop": "name", "plasma": "version", "kwin": "version", "brave": "version",
               "mesa": "version", "nvidia_driver": "version", "cpu": "name",
               "logical_cpus": "num", "physical_cores": "num", "avx2": "bool", "mem_total": "num",
               "screens": ["screen"], "power_profile": "name", "laptop": "bool"},
    "devices": [{"name": "devname", "description": "name", "total_mib": "num", "free_mib": "num",
                 "backend_build": "name"}],
    "cuda": {"state": "str", "reason": "str", "error_code": "code"},
    "baseline": {"browser": "str", "reason": "str", "pages_loaded": "num", "load_s": "num",
                 "memory": _MEMORY},
    "results": [{"config": "str", "model": "str", "quant": "str", "backend": "str",
                 "device": "devname", "placement": "str", "state": "str", "reason": "str",
                 "error_code": "code", "telemetry": "str",
                 "settings": {"*": "str", "*key": "ident"},
                 "offload": {"offloaded": "num", "layers": "num", "devices": ["devname"],
                             "buffers": {"*": "num", "*key": "buffer"}},
                 "thinking": _THINKING, "thinking_checks": [_THINKING],
                 "resident": [_TRIAL], "unloaded": [_TRIAL], "first_use": [_TRIAL],
                 "full_context": [_TRIAL],
                 "cooling": [{"state": "str", "temp": "num"}], "desktop_load": ["str"],
                 "metrics": {"*": "num", "*key": "ident"}, "memory": _MEMORY,
                 "sustained": [{"minutes": "num", "first_tok_s": "num", "final_tok_s": "num",
                                "log": [{"t_s": "num", "tok_s": "num", "cpu_mhz": "num",
                                         "cpu_temp": "num", "gpu_temp": "num",
                                         "gpu_mhz": "num"}]}],
                 "llama_bench": {"pp_tok_s": "num", "tg_tok_s": "num"}}],
    "embedding": {"state": "str", "reason": "str", "error_code": "code", "backend": "str",
                  "device": "devname", "chunks": "num", "seconds": "num", "chunks_per_s": "num",
                  "estimated_10k_min": "num", "estimate": "bool", "desktop_load": ["str"],
                  "memory": _MEMORY},
    "quality": {"state": "str", "reason": "str", "error_code": "code", "tasks": "num",
                "auto_checks": [{"config": "str", "passed": "num", "total": "num"}],
                "skipped": [{"config": "str", "reason": "str"}]},
    "gates": [_GATE],
    "unmeasured": [{"item": "str", "reason": "str"}],
}

# A path runs from a leading / or ~/ (not inside a word, so "20/33" and "tok/s" stay) to
# the end of the text or a closing quote or bracket: spaces can't split it.
_PATH_RE = re.compile(r"(?<![\w.~-])(?:~[\w.-]*/|/)(?=[\w.+@~-])[^\"'`)\]}>]*")
_UUID_RE = re.compile(r"\b(?:GPU-|MIG-)?[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-"
                      r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b")
_HEX_RE = re.compile(r"\b[0-9a-fA-F]{24,}\b")
_EMAIL_RE = re.compile(r"[\w.+-]+@[\w-]+(?:\.[\w-]+)+")
_PCI_RE = re.compile(r"\b[0-9a-fA-F]{4}:[0-9a-fA-F]{2}:[0-9a-fA-F]{2}\.[0-7]\b")
_VERSION_RE = re.compile(r"(?<![\w.+~-])(b\d{1,7}|\d{1,6}(?:\.\d{1,9}){0,4})"
                         r"([-+~][0-9A-Za-z]{1,20}(?:[.+~-][0-9A-Za-z]{1,20}){0,5})?(?![\w.])")
_NAME_TOKEN_RE = re.compile(r"[A-Za-z0-9()._+,-]+")
_NAME_LABELS = ("sn", "s/n", "serial", "uuid", "id", "pci", "bus")
DEVNAME_RE = re.compile(r"(?:Vulkan|CUDA|ROCm|SYCL|Metal)\d{1,2}")
BUFFER_NAME_RE = re.compile(r"CPU(?:_Mapped|_REPACK|_AARCH64)?|"
                            r"(?:CUDA|Vulkan|ROCm|SYCL|Metal)(?:\d{1,2}(?:_Split)?|_Host|_Split)")
_KEY_PATTERNS = {"ident": re.compile(r"[a-z0-9_]{1,48}"), "buffer": BUFFER_NAME_RE}


def _secret_list(secret_words):
    return sorted((w for w in secret_words if w and len(w) >= 2), key=len, reverse=True)


def clean_text(text, secret_words=(), limit=300):
    """Remove what could identify a person or machine from free text: paths, the given
    secret words (key, user name, host name, home folder), UUIDs, long hex strings, e-mail
    addresses and PCI addresses."""
    s = str(text)
    # Paths first: replacing a user name inside one first would leave "/home/[removed]/x".
    s = _PATH_RE.sub("[path]", s)
    for w in _secret_list(secret_words):
        s = s.replace(w, "[removed]")
    s = _UUID_RE.sub("[id]", s)
    s = _EMAIL_RE.sub("[email]", s)
    s = _PCI_RE.sub("[pci]", s)
    s = _HEX_RE.sub("[hex]", s)
    s = "".join(c if c.isprintable() else " " for c in s)
    return s[:limit]


def _has_secret(text, secret_words):
    low = text.lower()
    return any(w.lower() in low for w in secret_words if w and len(w) >= 3)


def clean_version(text, secret_words=()):
    """The first version number in text ("plasmashell 6.3.5" -> "6.3.5", "b13435",
    "6.12.43+deb13-amd64"), or None. A suffix holding a secret word or a long hex string is
    dropped, leaving the number."""
    m = _VERSION_RE.search(_PATH_RE.sub(" ", str(text)))
    if not m:
        return None
    core, suffix = m[1], m[2] or ""
    if suffix and (len(suffix) > 40 or _has_secret(suffix, secret_words) or
                   re.search(r"[0-9a-fA-F]{8,}", suffix)):
        suffix = ""
    return core + suffix


def clean_name(text, secret_words=(), limit=80):
    """A hardware or system name reduced to plain words: tokens with characters outside
    letters, digits and ()._+,- are dropped (paths, addresses, markers), as are serial-like
    tokens (long, six or more digits, long hex), the token after a label such as "SN", and
    any token holding a secret word. None if nothing is left."""
    s = clean_text(text, secret_words, limit=1000)
    out, skip = [], False
    for tok in s.split():
        if skip:
            skip = False
            continue
        bare = tok.strip("()[],.:;")
        if bare.lower() in _NAME_LABELS:
            skip = True
            continue
        if not _NAME_TOKEN_RE.fullmatch(tok):
            continue
        digits = sum(c.isdigit() for c in bare)
        if len(bare) > 20 or digits >= 6:
            continue
        if len(bare) >= 8 and digits and re.fullmatch(r"[0-9A-Fa-f-]+", bare):
            continue
        if _has_secret(tok, secret_words):
            continue
        out.append(tok)
    s = " ".join(out)[:limit].strip()
    return s or None


def _key_ok(key, kind, secret_words):
    return (isinstance(key, str) and _KEY_PATTERNS[kind].fullmatch(key) is not None and
            not _has_secret(key, secret_words))


def filter_report(data, schema=REPORT_SCHEMA, secret_words=()):
    """Copy only allowlisted fields from data, reducing every string to its expected form.
    Unknown keys and values of the wrong type are dropped."""
    if isinstance(schema, dict):
        if not isinstance(data, dict):
            return None
        out = {}
        for k, v in data.items():
            if isinstance(k, str) and not k.startswith("*") and k in schema:
                sub = schema[k]
            elif "*" in schema and _key_ok(k, schema.get("*key", "ident"), secret_words):
                sub = schema["*"]
            else:
                continue
            fv = filter_report(v, sub, secret_words)
            if fv is not None or v is None:
                out[k] = fv
        return out
    if isinstance(schema, list):
        if not isinstance(data, (list, tuple)):
            return None
        return [x for x in (filter_report(i, schema[0], secret_words) for i in data)
                if x is not None]
    if data is None:
        return None
    if schema == "num":
        if isinstance(data, bool) or not isinstance(data, (int, float)):
            return None
        return None if isinstance(data, float) and not math.isfinite(data) else data
    if schema == "bool":
        return data if isinstance(data, bool) else None
    if schema == "sha":
        return data if isinstance(data, str) and re.fullmatch(r"[0-9a-f]{64}", data) else None
    if schema == "states":
        return data if data in STATES else None
    if schema == "code":
        return data if data in ERROR_CODES else None
    if isinstance(data, bool) or not isinstance(data, (str, int, float)):
        return None
    if schema == "str":
        return clean_text(data, secret_words)
    if schema == "version":
        return clean_version(data, secret_words)
    if schema == "name":
        return clean_name(data, secret_words)
    if schema == "devname":
        return data if isinstance(data, str) and DEVNAME_RE.fullmatch(data) else None
    if schema == "screen":
        ok = isinstance(data, str) and re.fullmatch(r"\d{2,5}x\d{2,5}@\d{1,3}(?:\.\d{1,3})?", data)
        return data if ok else None
    raise ValueError(f"bad schema leaf {schema!r}")


def personal_words(env=None, home=None):
    """Words that must never reach a report: user name, host name, home folder."""
    env = os.environ if env is None else env
    words = {env.get("USER"), env.get("LOGNAME"), home or os.path.expanduser("~")}
    try:
        words.add(socket.gethostname())
        words.add(socket.gethostname().split(".")[0])
    except OSError:
        pass
    try:
        import pwd
        pw = pwd.getpwuid(os.getuid())
        words.update({pw.pw_name, pw.pw_dir})
        words.update(p for p in re.split(r"[,\s]+", pw.pw_gecos or "") if len(p) >= 3)
    except (ImportError, KeyError):
        pass
    # Very short or generic words would blank out ordinary text.
    return [w for w in words if w and len(w) >= 3 and w not in ("/", "root", "localhost")]


def fmt(v, unit="", nd=2):
    if v is None:
        return "-"
    if unit == "GiB":
        return f"{v / GiB:.{nd}f} GiB"
    if isinstance(v, float):
        return f"{v:.{nd}f}{(' ' + unit) if unit else ''}"
    return f"{v}{(' ' + unit) if unit else ''}"


def build_summary(report):
    """summary.md from the already filtered report (so it can't hold more than it)."""
    r = report
    run, sysi = r.get("run", {}), r.get("system", {})
    lines = [f"# Vesper AI bench, {run.get('date', '?')}", "",
             f"Mode: {run.get('mode')}; tier: {run.get('tier')} ({run.get('tier_source')}); "
             f"backends: {', '.join(run.get('backends') or [])}; trials per case: {run.get('trials')}.",
             ""]
    if run.get("caps"):
        lines += ["No gate can pass in this run because: " + "; ".join(run["caps"]) + ".", ""]
    if run.get("error"):
        lines += [f"The run stopped early: {run['error']}", ""]
    lines += ["## Gates", "", "| Gate | Model | Backend | State | Value | Gate value | Note |",
              "|---|---|---|---|---|---|---|"]
    for g in r.get("gates", []):
        unit = g.get("unit") or ""
        val = fmt(g.get("value"), "GiB" if unit == "bytes" else unit)
        thr = fmt(g.get("threshold"), "GiB" if unit == "bytes" else unit, 2)
        lines.append(f"| {g.get('gate')} | {g.get('config') or '-'} | {g.get('backend') or '-'} | "
                     f"**{g.get('state')}** | {val} | {thr} | {g.get('reason') or ''} |")
    lines += ["", "## Results", ""]
    for res in r.get("results", []):
        lines.append(f"### {res.get('config')} on {res.get('backend')}"
                     f" ({res.get('device') or 'CPU'}, {res.get('placement')})")
        if res.get("state") != "valid":
            lines.append(f"- {res.get('state')}: {res.get('reason')}")
        m = res.get("metrics") or {}
        for k in sorted(m):
            lines.append(f"- {k}: {fmt(m[k])}")
        mem = res.get("memory") or {}
        if mem:
            lines.append(f"- MemAvailable low point: {fmt(mem.get('mem_available_min'), 'GiB')}; "
                         f"server VmHWM: {fmt(mem.get('server_vmhwm'), 'GiB')}")
        th = res.get("thinking") or {}
        if th:
            lines.append(f"- thinking off/on/off: {th.get('state')} {th.get('reason') or ''}")
        lines.append("")
    emb = r.get("embedding") or {}
    if emb:
        lines += ["## Embedding", "",
                  f"- {emb.get('state')}: {fmt(emb.get('chunks_per_s'))} chunks/s over "
                  f"{emb.get('chunks')} chunks" +
                  (f"; 10,000 chunks estimated at {fmt(emb.get('estimated_10k_min'))} min"
                   if emb.get("estimate") else "") + (f" ({emb['reason']})" if emb.get("reason") else ""),
                  ""]
    q = r.get("quality") or {}
    if q:
        lines += ["## Quality", "", f"- {q.get('state')}: {q.get('reason') or ''}"]
        for a in q.get("auto_checks") or []:
            lines.append(f"- {a.get('config')}: automatic rubric checks {a.get('passed')}/{a.get('total')}")
        for sk in q.get("skipped") or []:
            lines.append(f"- {sk.get('config')}: not run ({sk.get('reason')})")
        lines.append("")
    lines += ["## Not measured", ""]
    for u in r.get("unmeasured", []):
        lines.append(f"- {u.get('item')}: {u.get('reason')}")
    lines += ["", "## System", ""]
    for k in sorted(sysi):
        lines.append(f"- {k}: {sysi[k]}")
    for d in r.get("devices", []):
        lines.append(f"- device {d.get('name')}: {d.get('description')} ({d.get('total_mib')} MiB)")
    lines += ["", "Before you share this: hardware and driver details together can still "
              "identify a machine.", ""]
    return "\n".join(lines)


def make_archive(src_dir, names, out_path, mtime, top=None):
    """Pack the named files from src_dir into a .tar.gz with owner and group 0 and no
    user or group names; the gzip header carries no file name. Members go under top/."""
    with open(out_path, "wb") as raw:
        with gzip.GzipFile(filename="", mode="wb", fileobj=raw, mtime=mtime) as gz:
            with tarfile.open(fileobj=gz, mode="w", format=tarfile.USTAR_FORMAT) as tar:
                for name in names:
                    with open(os.path.join(src_dir, name), "rb") as f:
                        data = f.read()
                    ti = tarfile.TarInfo(f"{top}/{name}" if top else name)
                    ti.size, ti.mtime, ti.mode = len(data), mtime, 0o644
                    ti.uid = ti.gid = 0
                    ti.uname = ti.gname = ""
                    tar.addfile(ti, io.BytesIO(data))
    return out_path


def list_archive(path):
    with tarfile.open(path, "r:gz") as tar:
        return [{"name": m.name, "size": m.size, "uid": m.uid, "gid": m.gid,
                 "uname": m.uname, "gname": m.gname} for m in tar.getmembers()]


# ------------------------------------------------------------- plans and text

def plan_passes(backends, trials):
    """Laptop runs alternate backends: with two or more, the trials of each backend are
    split over two passes, in order then reversed (A B, B A), so neither always runs on a
    cooler machine. Returns [(backend, n_trials)]."""
    if len(backends) < 2 or trials < 2:
        return [(b, trials) for b in backends]
    first = (trials + 1) // 2
    return [(b, first) for b in backends] + [(b, trials - first) for b in reversed(backends)]


_WORDS = ("the archive notes river morning window garden paper street music kitchen "
          "station winter letter market bridge orange table village summer coffee "
          "engine lantern harbor forest yellow meeting report silver valley planet "
          "evening library painting holiday candle mountain teacher journey quiet "
          "careful bright simple modern gentle ancient narrow open early late small "
          "large warm cold green blue red written measured planned visited returned "
          "opened closed carried painted moved and of to in on with for from about "
          "over under after before while because").split()


def synthetic_text(n_words, seed):
    """Deterministic filler prose: n_words words in sentences, the same for a seed."""
    rng = random.Random(seed)
    out, sentence = [], []
    for _ in range(n_words):
        sentence.append(rng.choice(_WORDS))
        if len(sentence) >= rng.randint(8, 16):
            out.append(" ".join(sentence).capitalize() + ".")
            sentence = []
    if sentence:
        out.append(" ".join(sentence).capitalize() + ".")
    return " ".join(out)


def synthetic_chunks(n, words, seed):
    return [synthetic_text(words, seed * 100003 + i) for i in range(n)]


def auto_check(task, output):
    """Automatic hints from a quality task's written rubric (the reviewer decides):
    tags: at least rubric.min_ok acceptable tags and no forbidden ones; summary: every
    fact kept (any of its phrasings); launcher: the JSON intent and args expected.
    Returns {"ok": bool, "detail": str}."""
    kind, rub = task["kind"], task["rubric"]
    text = output.strip()
    if kind == "tags":
        tags = [t.strip().strip(".#\"'").lower() for t in re.split(r"[,\n]", text) if t.strip()]
        good = [t for t in tags if t in {a.lower() for a in rub["acceptable"]}]
        bad = [t for t in tags if t in {a.lower() for a in rub.get("forbidden", [])}]
        ok = len(good) >= rub.get("min_ok", 1) and not bad
        return {"ok": ok, "detail": f"{len(good)} acceptable, {len(bad)} forbidden of {len(tags)}"}
    if kind == "summary":
        low = text.lower()
        kept = [any(p.lower() in low for p in fact) for fact in rub["facts"]]
        too_long = len(text.split()) > rub.get("max_words", 10 ** 6)
        return {"ok": all(kept) and not too_long,
                "detail": f"{sum(kept)}/{len(kept)} facts kept" + ("; too long" if too_long else "")}
    if kind == "launcher":
        got = None
        dec = json.JSONDecoder()
        for i, c in enumerate(text):      # the first complete JSON object in the answer
            if c == "{":
                try:
                    got = dec.raw_decode(text, i)[0]
                    break
                except ValueError:
                    continue
        if not isinstance(got, dict):
            return {"ok": False, "detail": "no JSON object"}

        def norm(v):
            return v.strip().lower() if isinstance(v, str) else v
        want_args = {k: norm(v) for k, v in rub["args"].items()}
        got_args = {k: norm(v) for k, v in (got.get("args") or {}).items()} \
            if isinstance(got.get("args"), dict) else {}
        ok = norm(got.get("intent")) == norm(rub["intent"]) and got_args == want_args
        return {"ok": ok, "detail": f"intent {got.get('intent')!r}"}
    raise ValueError(f"unknown task kind {kind!r}")


def quality_messages(task):
    kind = task["kind"]
    if kind == "tags":
        ask = ("Suggest up to 5 short tags for this document. Answer with the tags only, "
               "comma-separated, lowercase.\n\n" + task["input"])
    elif kind == "summary":
        ask = ("Summarize this document in at most 3 sentences. Keep every name, date and "
               "number that matters.\n\n" + task["input"])
    else:
        rub = task["rubric"]
        ask = ("You turn a desktop launcher request into JSON: {\"intent\": ..., \"args\": {...}}. "
               "Intents: " + ", ".join(rub["intents"]) + ". "
               + (f"Arguments: {rub['arg_names']}. " if rub.get("arg_names") else "")
               + (rub["context"] + " " if rub.get("context") else "")
               + "Answer with the JSON only.\n\nRequest: " + task["input"])
    return [{"role": "user", "content": ask}]


def pages_digest(pages_dir):
    h = hashlib.sha256()
    for name in sorted(os.listdir(pages_dir)):
        h.update(name.encode() + b"\0")
        with open(os.path.join(pages_dir, name), "rb") as f:
            h.update(f.read() + b"\0")
    return h.hexdigest()


def parse_kscreen(text):
    """Current modes ("1920x1080@60") from kscreen-doctor -o (colors stripped)."""
    text = re.sub(r"\x1b\[[0-9;]*m", "", text or "")
    return re.findall(r"\d+:(\d+x\d+@[\d.]+)\*", text)


def run_dir_name(base, date):
    """ai-bench-<date>, or -2, -3 ... if taken."""
    name = f"ai-bench-{date}"
    n = 2
    while os.path.exists(os.path.join(base, name)):
        name = f"ai-bench-{date}-{n}"
        n += 1
    return name


# --------------------------------------------------------- process control

# Signals that end a run. They are blocked while a child is started and registered, and
# blocked for good in our worker threads, so they always reach the main thread outside
# that window and never leave a started process group unregistered.
STOP_SIGNALS = frozenset({signal.SIGINT, signal.SIGTERM, signal.SIGHUP})


def _child_unblock():
    """Runs in the child between fork and exec: the child must not inherit our blocked
    mask (a mask survives exec)."""
    signal.pthread_sigmask(signal.SIG_UNBLOCK, STOP_SIGNALS)


def start_thread(target, *args):
    """A daemon thread that never receives STOP_SIGNALS (it inherits a blocked mask)."""
    t = threading.Thread(target=target, args=args, daemon=True)
    old = signal.pthread_sigmask(signal.SIG_BLOCK, STOP_SIGNALS)
    try:
        t.start()
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, old)
    return t


class Registry:
    """Every child runs in its own process group (start_new_session); stop_all signals
    exactly those groups, never anything else. A group leader is never reaped before its
    group has been killed, so its group id can't be reused while we may still signal it."""

    def __init__(self):
        self.procs = []
        self.closed = False
        self._lock = threading.Lock()

    def spawn(self, argv, **kw):
        kw.setdefault("stdin", subprocess.DEVNULL)
        old = signal.pthread_sigmask(signal.SIG_BLOCK, STOP_SIGNALS)
        try:
            p = subprocess.Popen(argv, start_new_session=True, preexec_fn=_child_unblock, **kw)
            with self._lock:
                closed = self.closed
                if not closed:
                    self.procs.append(p)
            if closed:                    # stop_all already ran (another thread is exiting)
                self._kill(p)
                raise BenchError("the run is stopping", "interrupted")
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, old)
        return p

    @staticmethod
    def alive(p):
        """Whether p is still running, without reaping it (a reaped leader would free its
        group id for reuse before we signal the group)."""
        if p.returncode is not None:
            return False
        if hasattr(os, "waitid"):
            try:
                r = os.waitid(os.P_PID, p.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT)
            except ChildProcessError:
                return False
            return r is None
        return p.poll() is None

    @staticmethod
    def _kill(p):
        """SIGKILL the whole group (leader still unreaped), then reap the leader."""
        try:
            os.killpg(p.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            pass

    def stop(self, p, grace=5.0):
        """SIGTERM the group, wait for the leader, SIGKILL whatever is left of the group,
        then reap. The leader is only reaped after the group has been killed."""
        if p.returncode is None:
            try:
                os.killpg(p.pid, signal.SIGTERM)
            except (ProcessLookupError, PermissionError):
                pass
            end = time.monotonic() + grace
            while self.alive(p) and time.monotonic() < end:
                time.sleep(0.05)
            self._kill(p)
        with self._lock:
            if p in self.procs:
                self.procs.remove(p)

    def stop_all(self):
        with self._lock:
            self.closed = True
            procs = list(reversed(self.procs))
        for p in procs:
            self.stop(p, grace=3.0)

    def run(self, argv, timeout=30, env=None):
        """Run a short command in its own group; returns (exit code, stdout+stderr text)
        or (None, reason) when it can't run or times out. Output is read on a thread; when
        the leader exits (seen without reaping it) the group is killed, so a helper it left
        behind can't outlive it, and only then is the leader reaped."""
        try:
            p = self.spawn(argv, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, env=env)
        except OSError as e:
            return None, f"can't run {os.path.basename(argv[0])}: {e.strerror}"
        chunks = []

        def read():
            try:
                while c := p.stdout.read1(65536):
                    chunks.append(c)
            except (OSError, ValueError):
                pass
        reader = start_thread(read)
        end = time.monotonic() + timeout
        while self.alive(p) and time.monotonic() < end:
            time.sleep(0.01)
        timed_out = self.alive(p)
        if timed_out:
            self.stop(p)
        else:
            self._kill(p)
            with self._lock:
                if p in self.procs:
                    self.procs.remove(p)
        reader.join(5)
        try:
            p.stdout.close()
        except OSError:
            pass
        if timed_out:
            return None, f"{os.path.basename(argv[0])} timed out"
        return p.returncode, b"".join(chunks).decode("utf-8", "replace")


def install_signal_handlers(registry):
    """Ctrl-C, SIGTERM and SIGHUP stop every group we started (via the finally blocks
    and atexit), then exit."""
    def on_signal(signum, _frame):
        raise SystemExit(128 + signum)
    for sig in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(sig, on_signal)
    # Set SIGINT explicitly: a shell starting us in the background may have ignored it.
    signal.signal(signal.SIGINT, signal.default_int_handler)
    atexit.register(registry.stop_all)


# llama-server b13435 logs each address once it has loaded the model and is ready:
# "srv  server_on_li: listening on http://127.0.0.1:PORT" (tools/server/server.cpp,
# server_on_listening; the host may be shown as localhost).
_LISTENING_RE = re.compile(r"listening on https?://(?:127\.0\.0\.1|localhost):(\d{1,5})\b")
# python3 -m http.server 0: "Serving HTTP on 127.0.0.1 port PORT (http://...) ..."
_SERVING_RE = re.compile(r"Serving HTTP on 127\.0\.0\.1 port (\d{1,5})\b")


def listening_port(log_text, pattern=_LISTENING_RE):
    """The loopback port a server says it is listening on, or None."""
    m = pattern.search(log_text or "")
    if not m or not 0 < int(m[1]) < 65536:
        return None
    return int(m[1])


def http_json(port, method, path, body=None, key=None, timeout=30):
    """One request to 127.0.0.1:port. Returns (status, parsed JSON or None)."""
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        headers = {"Content-Type": "application/json"}
        if key:
            headers["Authorization"] = f"Bearer {key}"
        conn.request(method, path, body=json.dumps(body) if body is not None else None,
                     headers=headers)
        resp = conn.getresponse()
        data = resp.read()
        try:
            return resp.status, json.loads(data) if data else None
        except ValueError:
            return resp.status, None
    finally:
        conn.close()


# ----------------------------------------------------------- llama-server

class Server:
    """One llama-server process on 127.0.0.1 with a random API key passed through the
    environment (LLAMA_API_KEY), never argv."""

    def __init__(self, bench, build, model_path, backend, device, placement,
                 embedding=False, log_name="server", priority_low=False):
        self.b, self.build, self.model = bench, build, model_path
        self.backend, self.device, self.placement = backend, device, placement
        self.embedding, self.log_name, self.priority_low = embedding, log_name, priority_low
        self.key = secrets.token_hex(16)
        bench.secrets.append(self.key)
        self.proc = self.port = None
        self.log_path = None

    def argv(self):
        # --port 0: the server binds a free port itself and logs it (no window in which
        # another process could take a port we picked and receive the key).
        a = [self.build["server"], "-m", self.model, "--host", "127.0.0.1", "--port", "0",
             "-c", str(CTX), "-np", "1", "-b", str(BATCH), "-ub", str(UBATCH),
             "-t", str(self.b.threads), "--jinja", "--reasoning-format", "deepseek"]
        if self.backend == "cpu":
            a += ["--device", "none", "-ngl", "0"]
        else:
            a += ["--device", self.device.name, "-ngl", "999"]
            if self.placement == "experts-in-ram":
                a += ["--cpu-moe"]
        if self.embedding:
            a += ["--embedding"]
        if self.priority_low:
            pre = []
            if shutil.which("nice"):
                pre += ["nice", "-n", "19"]
            if shutil.which("ionice"):
                pre += ["ionice", "-c", "3"]
            a = pre + a           # nice and ionice exec the server: same pid
        return a

    def settings(self):
        return {"ctx": str(CTX), "slots": "1", "batch": str(BATCH), "ubatch": str(UBATCH),
                "threads": str(self.b.threads), "kv_cache": "f16",
                "offload": "none" if self.backend == "cpu" else
                ("all layers, experts in RAM" if self.placement == "experts-in-ram" else "all layers"),
                "device": self.device.name if self.device else "none",
                "sampling": json.dumps(SAMPLING, sort_keys=True),
                "thinking": "off per request (chat_template_kwargs)",
                "cache_prompt": "false",
                "priority": "nice 19, ionice idle" if self.priority_low else "normal"}

    def start(self):
        """Start, read the bound port from the log, then wait for /health. Returns
        launch-to-ready seconds."""
        env = {k: v for k, v in os.environ.items()
               if not k.startswith(("LLAMA_ARG_", "GGML_", "LLAMA_API_KEY"))}
        env["LLAMA_API_KEY"] = self.key
        env["CUDA_DEVICE_ORDER"] = "PCI_BUS_ID"
        env["LD_LIBRARY_PATH"] = ":".join(self.build["libs"] + [env.get("LD_LIBRARY_PATH", "")]).rstrip(":")
        self.b.touched.add(self.model)
        self.port = None
        self.log_path = os.path.join(self.b.raw, f"{self.log_name}-{self.b.next_id()}.log")
        log = open(self.log_path, "wb")
        t0 = time.monotonic()
        try:
            self.proc = self.b.reg.spawn(self.argv(), stdout=log, stderr=subprocess.STDOUT, env=env)
        except OSError as e:
            raise BenchError(f"can't start llama-server: {e.strerror}", "server_start") from None
        finally:
            log.close()
        self.b.sampler.pid = self.proc.pid
        deadline = t0 + self.b.args.start_timeout
        while time.monotonic() < deadline and Registry.alive(self.proc):
            if self.port is None:
                self.port = listening_port(self.log_text())
            if self.port is not None:
                try:
                    st, _ = http_json(self.port, "GET", "/health", key=self.key, timeout=5)
                    if st == 200:
                        return time.monotonic() - t0
                except (OSError, http.client.HTTPException):
                    pass
            time.sleep(0.1)
        alive = Registry.alive(self.proc)
        self.stop()
        last = self.log_tail()
        if alive:
            what = "not ready" if self.port else "no listening port in its log"
            raise BenchError(f"llama-server {what} after {self.b.args.start_timeout} s",
                             "server_timeout")
        raise BenchError("llama-server exited during start-up", "server_start",
                         detail=last.strip().splitlines()[-1] if last.strip() else "no output")

    def log_text(self):
        try:
            with open(self.log_path, encoding="utf-8", errors="replace") as f:
                return f.read()
        except (OSError, TypeError):
            return ""

    def log_tail(self, n=20):
        return "\n".join(self.log_text().splitlines()[-n:])

    def stop(self):
        if self.proc:
            self.b.reg.stop(self.proc)
            self.b.sampler.pid = None

    def api(self, method, path, body=None, timeout=None):
        try:
            st, data = http_json(self.port, method, path, body, self.key,
                                 timeout or self.b.args.request_timeout)
        except (OSError, http.client.HTTPException) as e:
            raise BenchError(f"{path.strip('/')} request failed: {type(e).__name__}",
                             "request") from None
        if st != 200:
            msg = (data or {}).get("error", {}) if isinstance(data, dict) else {}
            msg = msg.get("message") if isinstance(msg, dict) else msg
            raise BenchError(f"{path.strip('/')} request returned HTTP {st}", "server_http",
                             detail=str(msg) if msg else None)
        return data

    def chat(self, messages, max_tokens, thinking=False, ignore_eos=True):
        """A streamed chat request; returns scan_stream's result plus "t0"-relative time."""
        body = {"messages": messages, "stream": True, "max_tokens": max_tokens,
                "cache_prompt": False, "ignore_eos": ignore_eos,
                "stream_options": {"include_usage": True},
                "chat_template_kwargs": {"enable_thinking": thinking}, **SAMPLING}
        timeout = self.b.args.request_timeout
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=timeout)
        try:
            t0 = time.monotonic()
            conn.request("POST", "/v1/chat/completions", body=json.dumps(body),
                         headers={"Content-Type": "application/json",
                                  "Authorization": f"Bearer {self.key}"})
            resp = conn.getresponse()
            if resp.status != 200:
                raise BenchError(f"chat request returned HTTP {resp.status}", "server_http")
            deadline = t0 + timeout

            def chunks():
                while True:
                    if time.monotonic() > deadline:
                        raise BenchError(f"request timed out after {timeout} s", "request")
                    c = resp.read1(65536)
                    if not c:
                        return
                    yield c
            return scan_stream(chunks(), t0, time.monotonic)
        except (OSError, http.client.HTTPException) as e:
            raise BenchError(f"chat request failed: {type(e).__name__}", "request") from None
        finally:
            conn.close()


def expected_tokens(server, messages):
    """Prompt tokens the server should evaluate for these messages after templating (its
    own template and tokenizer), or None if it can't say."""
    try:
        prompt = server.api("POST", "/apply-template",
                            {"messages": messages,
                             "chat_template_kwargs": {"enable_thinking": False}})["prompt"]
        return len(server.api("POST", "/tokenize", {"content": prompt, "add_special": True,
                                                    "parse_special": True})["tokens"])
    except (BenchError, KeyError, TypeError):
        return None


class Prompts:
    """Prompts of an exact templated length, cut from synthetic text with the server's
    own tokenizer, and their expected token counts after templating."""

    INSTRUCTION = "Read these notes, then continue them in the same style.\n\n"

    def __init__(self, server):
        self.s = server
        text = synthetic_text(int(FULL_CTX_PROMPT * 1.2), seed=7)
        self.tokens = server.api("POST", "/tokenize", {"content": text})["tokens"]
        self.cache = {}

    def messages(self, body):
        return [{"role": "user", "content": self.INSTRUCTION + body}]

    def make(self, target):
        """(messages, expected prompt tokens) aiming at target tokens after templating.
        The expected count may still miss target after the attempts; the trial checks it
        against target (prompt_problems) and is invalid when it does."""
        if target in self.cache:
            return self.cache[target]
        n = max(16, target - 40)
        for _ in range(4):
            body = self.s.api("POST", "/detokenize", {"tokens": self.tokens[:n]})["content"]
            msgs = self.messages(body)
            exp = expected_tokens(self.s, msgs)
            if exp is None or abs(exp - target) <= PROMPT_TOLERANCE:
                break
            n = max(1, n + target - exp)
        self.cache[target] = (msgs, exp)
        return msgs, exp


def prompt_problems(target, expected, timings):
    """Problems with a trial's prompt length against the size it stands for: the
    calibrated (templated) length and the server's own count must both be within
    PROMPT_TOLERANCE of target."""
    problems = []
    if expected is not None and abs(expected - target) > PROMPT_TOLERANCE:
        problems.append(f"calibrated prompt is {expected} tokens, target {target}")
    pn = timings.get("prompt_n") if isinstance(timings, dict) else None
    if isinstance(pn, int) and abs(pn - target) > PROMPT_TOLERANCE:
        problems.append(f"evaluated {pn} prompt tokens for a {target}-token trial")
    return problems


# ------------------------------------------------------------------- the run

class Bench:
    def __init__(self, args):
        self.args = args
        self.root = Root(args.root)
        self.reg = Registry()
        self.secrets = personal_words()
        self.report = {"schema": 1, "results": [], "gates": [], "unmeasured": []}
        self._id = 0
        self.threads = None
        self.sampler = None
        self.raw = None
        self.touched = set()        # model files read so far in this run (hashed or loaded)
        self.to_download = set()    # (kind, key) of the pins the download plan accepted
        self.browser_lost = False

    def next_id(self):
        self._id += 1
        return self._id

    def say(self, msg):
        print(msg, flush=True)

    # ---- setup

    def system_info(self):
        r = self.root
        cpuinfo = r.read("proc", "cpuinfo") or ""
        mem = parse_meminfo(r.read("proc", "meminfo"))
        osr = r.read("etc", "os-release") or ""
        m = re.search(r'^PRETTY_NAME="?([^"\n]*)"?', osr, re.M)
        live = os.path.exists(r.path("run", "live", "medium")) or \
            "boot=live" in (r.read("proc", "cmdline") or "")
        info = {"kernel": platform.release(), "distro": m[1] if m else None,
                "install": "live" if live else "installed",
                "session": os.environ.get("XDG_SESSION_TYPE"),
                "desktop": os.environ.get("XDG_CURRENT_DESKTOP"),
                "cpu": cpu_model(cpuinfo), "logical_cpus": os.cpu_count(),
                "physical_cores": physical_cores(cpuinfo), "avx2": "avx2" in cpu_flags(cpuinfo),
                "mem_total": mem.get("MemTotal"),
                "laptop": power_source(r) in ("ac", "battery") and self._has_battery()}
        for key, argv in (("plasma", ["plasmashell", "--version"]),
                          ("kwin", ["kwin_wayland", "--version"]),
                          ("power_profile", ["powerprofilesctl", "get"])):
            if shutil.which(argv[0]):
                rc, out = self.reg.run(argv, timeout=10)
                if rc == 0 and out.strip():
                    info[key] = out.strip().splitlines()[-1]
        if shutil.which("kscreen-doctor"):
            rc, out = self.reg.run(["kscreen-doctor", "-o"], timeout=10)
            if rc == 0:
                info["screens"] = parse_kscreen(out)
        if shutil.which("dpkg-query"):
            rc, out = self.reg.run(["dpkg-query", "-W", "-f=${Version}", "mesa-vulkan-drivers"],
                                   timeout=10)
            if rc == 0 and out.strip():
                info["mesa"] = out.strip()
        nv = self.nvidia_gpus()
        if nv:
            info["nvidia_driver"] = nv[0]["driver_version"]
        return info

    def _has_battery(self):
        base = self.root.path("sys", "class", "power_supply")
        try:
            return any((self.root.read("sys", "class", "power_supply", n, "type") or "").strip()
                       == "Battery" for n in os.listdir(base))
        except OSError:
            return False

    def nvidia_smi(self, what):
        if not shutil.which("nvidia-smi"):
            return ""
        if what == "gpus":
            argv = ["nvidia-smi", "--query-gpu=" + ",".join(NVIDIA_GPU_FIELDS),
                    "--format=csv,noheader,nounits"]
        else:
            argv = ["nvidia-smi", "--query-compute-apps=pid,used_memory",
                    "--format=csv,noheader,nounits"]
        rc, out = self.reg.run(argv, timeout=10)
        return out if rc == 0 else ""

    def nvidia_gpus(self):
        return parse_nvidia_gpus(self.nvidia_smi("gpus"))

    def resolve_tier(self):
        """(tier, source). vesper-ai-tier prints the shipped hardware tiers low, mid or high;
        they map to the benchmark's: low -> basic (below the Basic minimum), mid -> basic,
        high -> standard. Performance and Plus are never detected: choose them with --tier."""
        if self.args.tier:
            return self.args.tier, "chosen with --tier"
        if shutil.which("vesper-ai-tier"):
            rc, out = self.reg.run(["vesper-ai-tier"], timeout=20)
            words = re.findall(r"[a-z]+", (out or "").lower()) if rc == 0 else []
            for w in reversed(words):
                if w in DETECTED_TIERS:
                    tier, note = DETECTED_TIERS[w]
                    return tier, f"vesper-ai-tier said {w}{note}"
                if w in TIERS:
                    return w, f"vesper-ai-tier said {w}"
        return "basic", "default (vesper-ai-tier gave no tier)"

    # ---- downloads

    def plan_files(self, pins, rows, backends, embedding):
        needed = []
        for b in backends:
            needed.append(pins[("llama", b)])
            if b == "cuda":
                needed.append(pins[("llama", "cudart")])
        if "cuda" in backends:
            needed.append(pins[("model", TINY_MODEL)])
        for key, _placement in rows:
            needed.append(pins[("model", key)])
        if embedding:
            needed.append(pins[("model", EMBED_MODEL)])
        seen, out = set(), []
        for p in needed:
            if (p.kind, p.key) not in seen:
                seen.add((p.kind, p.key))
                out.append(p)
        return out

    def plan_state(self, pin):
        """("cached", 0) for a verified file, else ("download", bytes still to fetch). A
        complete file without a matching verification record is hashed now, so the plan
        (and its consent and space budget) is based on verified state."""
        path = pin_path(self.cache, pin)
        if verified_quickly(path, pin):
            return "cached", 0
        if verify_file(path, pin, check_hash=False)[0] == "ok":
            self.say(f"  checking {pin.file} ({pin.size / GiB:.2f} GiB) against its pin")
            self.touched.add(path)
            if verify_and_record(path, pin)[0] == "ok":
                return "cached", 0
            self.say(f"  {pin.file} doesn't match its pin; it will be downloaded again")
            os.remove(path)                      # corrupt, so of no use
            return "download", pin.size
        part = path + ".part"
        have = os.path.getsize(part) if os.path.isfile(part) else 0
        return "download", pin.size - have if have <= pin.size else pin.size

    def confirm_downloads(self, files):
        plan = [(p, *self.plan_state(p)) for p in files]
        todo = [(p, left) for p, state, left in plan if state != "cached"]
        if todo and self.args.first_use:
            raise BenchError("--first-use doesn't download: run once without it first, then reboot",
                             "download")
        compressed = sum(left for _, left in todo)
        # Archive contents aren't pinned, so their unpacked size is estimated at 3x;
        # unpack checks the exact size before unpacking.
        unpacked = sum(3 * p.size for p, _ in todo if p.is_archive)
        need = compressed + unpacked + GiB
        free = shutil.disk_usage(self.cache).free
        self.say("Files for this run:")
        for p, state, left in plan:
            shown = "cached" if state == "cached" else (
                f"{left / GiB:.2f} GiB" + (f" (resuming; {p.size / GiB:.2f} GiB in all)"
                                           if left < p.size else ""))
            self.say(f"  {p.repo} {p.revision[:12]} {p.file} ({p.license}): {shown}")
        self.say(f"Download {compressed / GiB:.2f} GiB; with unpacking about {need / GiB:.2f} GiB "
                 f"of disk; free: {free / GiB:.2f} GiB.")
        if need > free:
            raise BenchError("not enough free disk for this run", "disk")
        if todo and not self.args.yes:
            if not sys.stdin.isatty():
                raise BenchError("downloads needed: run again with --yes to accept them", "download")
            if input("Continue? [y/N] ").strip().lower() not in ("y", "yes"):
                raise BenchError("cancelled", "cancelled")
        self.to_download = {(p.kind, p.key) for p, _ in todo}

    def get_file(self, pin):
        """A verified local copy of a pinned file. Only files the accepted plan listed are
        downloaded; any other must still verify (by its record, or hashed now)."""
        override = dict(self.args.model_file or [])
        if pin.kind == "model" and pin.key in override:
            return override[pin.key]
        path = pin_path(self.cache, pin)
        if not verified_quickly(path, pin):
            self.touched.add(path)
        try:
            return download_pin(pin, self.cache, log=self.say,
                                allow_download=(pin.kind, pin.key) in self.to_download)
        except OSError as e:
            raise BenchError(f"download of {pin.file} failed: {type(e).__name__}",
                             "download") from None

    def get_build(self, pins, backend):
        """Unpacked llama.cpp build for a backend: {"server", "bench", "libs", "top"}.
        Each build lives in a folder named from the pins it holds (for CUDA, the build and
        its runtime), installed in one rename with a manifest that is checked before every
        use; an install that doesn't match is removed and installed again."""
        if self.args.llama_dir:
            top = self.args.llama_dir
        else:
            pin = pins[("llama", backend)]
            parts = [(pin, "")] + ([(pins[("llama", "cudart")], "cudart")] if backend == "cuda" else [])
            digest = hashlib.sha256("\n".join(p.sha256 for p, _ in parts).encode()).hexdigest()
            top = os.path.join(self.cache, "llama", pin.revision, f"{backend}-{digest[:16]}")
            if os.path.lexists(top):
                ok, why = check_install(top, digest)
                if not ok:
                    self.say(f"  the {backend} build doesn't match its manifest ({why}); reinstalling")
                    if os.path.islink(top) or not os.path.isdir(top):
                        os.remove(top)
                    else:
                        shutil.rmtree(top)
            if not os.path.lexists(top):
                install_build([(self.get_file(p), sub) for p, sub in parts], top, digest)
        server = find_file(top, "llama-server")
        if not server:
            raise BenchError(f"no llama-server in the {backend} build", "install")
        return {"server": server, "bench": find_file(top, "llama-bench"),
                "libs": lib_dirs(top), "top": top}

    def list_devices(self, build):
        env = dict(os.environ)
        env["LD_LIBRARY_PATH"] = ":".join(build["libs"])
        env["CUDA_DEVICE_ORDER"] = "PCI_BUS_ID"
        rc, out = self.reg.run([build["server"], "--list-devices"], timeout=60, env=env)
        with open(os.path.join(self.raw, f"list-devices-{self.next_id()}.log"), "w") as f:
            f.write(out or "")
        return parse_list_devices(out or "") if rc == 0 else []

    # ---- browser and pages

    def start_browser(self):
        base = self.report["baseline"] = {"browser": "unmeasured"}
        if self.args.no_browser:
            base["reason"] = "--no-browser (diagnostic run)"
            return
        brave = self.args.brave or next(
            (shutil.which(n) for n in ("brave-origin", "brave-browser", "brave-browser-stable", "brave")
             if shutil.which(n)), None)
        if not brave:
            base["reason"] = "Brave not found (open the browser once to install it)"
            return
        rc, out = self.reg.run([brave, "--version"], timeout=20)
        if rc == 0:
            self.report["system"]["brave"] = out.strip().splitlines()[-1] if out.strip() else None
        pages = os.path.join(FIXTURES, "pages")
        names = sorted(n for n in os.listdir(pages) if n.endswith(".html"))
        log_path = os.path.join(self.raw, "pages.log")
        # Port 0: the page server binds a free port and prints it.
        with open(log_path, "wb") as log:
            self.page_server = self.reg.spawn(
                [sys.executable, "-I", "-u", "-m", "http.server", "0",
                 "--bind", "127.0.0.1", "--directory", pages], stdout=log, stderr=subprocess.STDOUT)
        port = None
        end = time.monotonic() + 10
        while port is None and time.monotonic() < end and Registry.alive(self.page_server):
            with open(log_path, encoding="utf-8", errors="replace") as f:
                port = listening_port(f.read(), _SERVING_RE)
            if port is None:
                time.sleep(0.1)
        if port is None or not self._wait_port(port, self.page_server):
            base["reason"] = "the page server didn't start"
            return
        self.profile = tempfile.mkdtemp(prefix="ai-bench-brave-")
        argv = [brave, f"--user-data-dir={self.profile}", "--no-first-run",
                "--no-default-browser-check", "--disable-background-networking",
                "--disable-component-update", "--disable-sync", "--disable-default-apps",
                "--disable-extensions", "--no-pings", "--password-store=basic", "--new-window"]
        argv += [f"http://127.0.0.1:{port}/{n}" for n in names]
        t0 = time.monotonic()
        with open(os.path.join(self.raw, "brave.log"), "wb") as log:
            self.browser = self.reg.spawn(argv, stdout=log, stderr=subprocess.STDOUT)
        # Each page reports onload by fetching /loaded?p=NN from the page server.
        loaded = set()
        while time.monotonic() - t0 < 90 and len(loaded) < len(names):
            with open(log_path, encoding="utf-8", errors="replace") as f:
                loaded = set(re.findall(r'"GET /loaded\?p=(\d+)', f.read()))
            time.sleep(0.5)
        base["pages_loaded"] = len(loaded)
        if len(loaded) < len(names):
            base["reason"] = f"only {len(loaded)} of {len(names)} pages loaded"
            return
        base["load_s"] = round(time.monotonic() - t0, 2)
        base["browser"] = "measured"
        time.sleep(5)          # let the pages settle before the baseline

    def browser_check(self):
        """At the start and end of each measured block: "valid" while the benchmark's Brave
        and page server still run, "invalid" once either has gone (the baseline is then
        marked lost), "none" in a run without the browser load."""
        base = self.report.get("baseline") or {}
        if self.browser_lost:
            return "invalid"
        if base.get("browser") != "measured":
            return "none"
        if all(Registry.alive(p) for p in (getattr(self, "browser", None),
                                           getattr(self, "page_server", None)) if p):
            return "valid"
        self.browser_lost = True
        base.update(browser="lost", reason="Brave or its page server exited during the run")
        self.say("  the benchmark browser has exited: later blocks have no desktop load")
        return "invalid"

    @staticmethod
    def _wait_port(port, proc, timeout=10):
        end = time.monotonic() + timeout
        while time.monotonic() < end and Registry.alive(proc):
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=1):
                    return True
            except OSError:
                time.sleep(0.1)
        return False

    def stop_browser(self):
        for name in ("browser", "page_server"):
            p = getattr(self, name, None)
            if p:
                self.reg.stop(p)
        prof = getattr(self, "profile", None)
        if prof:
            shutil.rmtree(prof, ignore_errors=True)

    # ---- cooling

    def wait_cool(self, start_temp):
        """Laptops: wait until the CPU is within COOL_DELTA of the starting temperature.
        Returns {"state": "not needed" | "cooled" | "timeout", "temp": C or None}."""
        if start_temp is None or not self.report["system"].get("laptop"):
            return {"state": "not needed", "temp": None}
        end = time.monotonic() + 15 * 60
        t = None
        while time.monotonic() < end:
            t = cpu_temp(read_temps(self.root))
            if t is None or t <= start_temp + COOL_DELTA:
                return {"state": "cooled", "temp": t}
            self.say(f"  cooling: {t:.0f} C, waiting for {start_temp + COOL_DELTA:.0f} C")
            time.sleep(15)
        self.say("  cooling timed out: this pass can't qualify speed gates")
        return {"state": "timeout", "temp": t}

    # ---- one model on one backend

    @staticmethod
    def new_result(pin, placement, backend, device, telemetry):
        # Lists hold one entry per pass (laptop runs measure each backend in two passes).
        return {"config": pin.key, "model": pin.file,
                "quant": "Q4_K_M" if "Q4_K_M" in pin.file else None,
                "backend": backend, "device": device.name if device else None,
                "placement": placement, "state": "valid", "reason": "",
                "telemetry": telemetry[0] or telemetry[1],
                "resident": [], "unloaded": [], "first_use": [], "full_context": [],
                "thinking_checks": [], "sustained": [], "cooling": [], "desktop_load": [],
                "metrics": {}}

    def fit_check(self, pin, placement, backend, device):
        """Why the model can't be loaded now (rough fit: file + 1.5 GiB working set, keeping
        the memory floor and the VRAM reserve), or None."""
        avail = self._mem_available() or 0
        need_ram = pin.size + int(1.5 * GiB) if backend == "cpu" or placement == "experts-in-ram" \
            else int(1.5 * GiB)
        if avail - need_ram < MEM_FLOOR:
            return (f"not enough free memory: needs about {need_ram / GiB:.1f} GiB plus the "
                    "4 GiB floor")
        if device and placement == "full" and pin.size + GiB > device.free_mib * MiB - VRAM_RESERVE:
            return (f"{device.name} has {device.free_mib} MiB free; the model doesn't fit with "
                    "the 1 GiB reserve")
        return None

    def first_use_file(self, pin):
        """(path, reason first use is unmeasured or None, hash after the run). A cold start
        needs a file nothing in this run has read: launched unhashed only when its
        verification record matches; otherwise it is hashed first and the start is warm."""
        override = dict(self.args.model_file or [])
        if pin.key in override:
            return override[pin.key], None, False
        path = pin_path(self.cache, pin)
        if path in self.touched:
            return self.get_file(pin), "the model was already read in this run (warm start)", False
        if verified_quickly(path, pin):
            return path, None, True
        return (self.get_file(pin), "not verified before the cold start (hashed first, so warm)",
                False)

    def _sample_now(self):
        try:
            self.sampler.sample_once()
        except Exception:        # a sampler hiccup must not end the run
            pass

    def run_block(self, res, pin, placement, backend, device, build, trials, telemetry):
        """Measure one model on one backend into res (see new_result)."""
        key = pin.key
        why = self.fit_check(pin, placement, backend, device)
        if why:
            res.update(state="skipped", reason=why)
            return res
        first_use = self.args.first_use
        mark = self.sampler.mark()
        before = self._mem_available()
        current = []            # the running server, stopped in finally

        def server():
            srv = Server(self, build, model_path, backend, device, placement,
                         log_name=f"{key}-{backend}")
            current[:] = [srv]
            return srv

        def trial(srv, n_prompt, msgs, expected, launch=None):
            r = srv.chat(msgs, ANSWER_TOKENS)
            t = r["timings"] or {}
            problems = check_counts(r["timings"], expected, ANSWER_TOKENS)
            problems += prompt_problems(n_prompt, expected, r["timings"])
            if r["first_visible"] is None:
                problems.append("no visible content")
            return {"state": "invalid" if problems else "ok", "prompt": n_prompt,
                    "first_content_s": r["first_visible"], "launch_to_ready_s": launch,
                    "prompt_tokens": t.get("prompt_n"), "expected_prompt_tokens": expected,
                    "answer_tokens": t.get("predicted_n"),
                    "prompt_tok_s": t.get("prompt_per_second"),
                    "gen_tok_s": t.get("predicted_per_second"), "problems": problems}

        try:
            if first_use:
                model_path, warm, hash_after = self.first_use_file(pin)
                # Right after boot the first thing to touch the model is this request, so
                # the prompt (about 512 tokens) isn't calibrated first; its length is
                # checked afterwards and the server's own count reported.
                srv = server()
                launch = srv.start()
                res["settings"] = srv.settings()
                res["offload"], ok = self._offload(srv, backend, device, placement, res)
                msgs = [{"role": "user", "content": Prompts.INSTRUCTION + synthetic_text(390, 7)}]
                r = srv.chat(msgs, ANSWER_TOKENS)
                exp = expected_tokens(srv, msgs)
                srv.stop()
                t = r["timings"] or {}
                problems = check_counts(r["timings"], exp, ANSWER_TOKENS)
                if r["first_visible"] is None:
                    problems.append("no visible content")
                if not ok:
                    problems.append("offload check failed")
                if hash_after:            # after the timed request, so it can't warm it
                    state, why = verify_and_record(model_path, pin)
                    if state != "ok":
                        problems.append(why)
                        res.update(state="invalid", reason=why)
                res["first_use"].append({
                    "state": "invalid" if problems else ("unmeasured" if warm else "ok"),
                    "prompt": t.get("prompt_n"),
                    "first_content_s": r["first_visible"], "launch_to_ready_s": launch,
                    "prompt_tokens": t.get("prompt_n"), "expected_prompt_tokens": exp,
                    "answer_tokens": t.get("predicted_n"),
                    "problems": problems + ([warm] if warm else [])})
                return res

            model_path = self.get_file(pin)
            srv = server()
            srv.start()
            res["settings"] = srv.settings()
            res["offload"], ok = self._offload(srv, backend, device, placement, res)
            if not ok:
                return res
            probs = check_props(srv.api("GET", "/props"))
            if probs:
                res.update(state="invalid", reason="; ".join(probs))
                return res
            prompts = Prompts(srv)
            made = {n: prompts.make(n) for n in PROMPT_SIZES}
            srv.chat(made[512][0], 16)                       # warm-up, discarded
            short = [{"role": "user", "content": "Name one colour of the sky, in one word."}]
            th = [srv.chat(short, 256, thinking=t, ignore_eos=False) for t in (False, True, False)]
            st, why = thinking_verdict(*th)
            res["thinking_checks"].append({"state": st, "reason": why})
            res["thinking"] = combine_thinking(res["thinking_checks"])
            self.say(f"  {key} on {backend}: resident trials")
            for _ in range(trials):
                for n in PROMPT_SIZES:
                    res["resident"].append(trial(srv, n, *made[n]))
            # Near-full context, for the memory gates: samples are taken right before and
            # after it (server still loaded) on top of the sampler's own.
            fc_mark = self.sampler.mark()
            self._sample_now()
            fc = trial(srv, FULL_CTX_PROMPT, *prompts.make(FULL_CTX_PROMPT))
            self._sample_now()
            fc_samples = [x for x in self.sampler.since(fc_mark) if x.get("mem_available") is not None]
            fc["memory_samples"] = len(fc_samples)
            fc["mem_available_min"] = min((x["mem_available"] for x in fc_samples), default=None)
            res["full_context"].append(fc)
            if self.args.sustained:
                res["sustained"].append(self.sustained(srv, made[512], telemetry))
            srv.stop()
            if self.args.llama_bench and build.get("bench"):
                res["llama_bench"] = self.llama_bench(build, model_path, backend, device, placement)

            # Unloaded: a new server process for each request (the 60 s unload case). The
            # file cache is not controlled; the gates say so.
            self.say(f"  {key} on {backend}: unloaded trials")
            for _ in range(trials):
                for n in PROMPT_SIZES:
                    srv = server()
                    launch = srv.start()
                    _, ok = self._offload(srv, backend, device, placement, None)
                    tr = trial(srv, n, *made[n], launch=launch)
                    if not ok:
                        tr["state"] = "invalid"
                        tr["problems"].append("offload check failed")
                    res["unloaded"].append(tr)
                    srv.stop()
        except BenchError as e:
            res.update(state="error", reason=e.msg, error_code=e.code, error_detail=str(e))
        except BaseException:
            res.update(state="interrupted", reason="the run was interrupted",
                       error_code="interrupted")
            raise
        finally:
            self._metrics(res)
            for srv in current:
                srv.stop()
            self.wait_recovered(before)
            res["memory"] = summarize_samples(self.sampler.since(mark))
        return res

    def _mem_available(self):
        return parse_meminfo(self.root.read("proc", "meminfo")).get("MemAvailable")

    def wait_recovered(self, before, timeout=30):
        """After a server exits, keep sampling until MemAvailable is back within 5% of
        where it was before it started (at most timeout seconds)."""
        if not before:
            return
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            now = self._mem_available()
            if now is None or now >= 0.95 * before:
                return
            time.sleep(0.5)

    def _offload(self, srv, backend, device, placement, res):
        ok, reason, info = check_offload(srv.log_text(), backend, device.name if device else None,
                                         placement)
        if res is not None and not ok:
            res.update(state="invalid", reason=reason)
        return info, ok

    @staticmethod
    def _metrics(res):
        m = res["metrics"]
        for state in ("resident", "unloaded"):
            for n in PROMPT_SIZES:
                vals = [t["first_content_s"] for t in res[state] if t["prompt"] == n and t["state"] == "ok"]
                if vals:
                    m[f"first_content_{n}_{state}_p95_s"] = p95_nearest_rank(vals)
                    m[f"first_content_{n}_{state}_median_s"] = statistics.median(vals)
        gen = [t["gen_tok_s"] for t in res["resident"] if t["state"] == "ok"]
        ms = median_spread(gen)
        if ms:
            m.update({"gen_tok_s_median": ms["median"], "gen_tok_s_min": ms["min"],
                      "gen_tok_s_max": ms["max"], "gen_tok_s_spread": ms["spread"]})
        for n in PROMPT_SIZES:
            pp = [t["prompt_tok_s"] for t in res["resident"] if t["prompt"] == n and t["state"] == "ok"]
            if pp:
                m[f"prompt_tok_s_{n}_median"] = statistics.median(pp)
        ready = [t["launch_to_ready_s"] for t in res["unloaded"] if t.get("launch_to_ready_s")]
        if ready:
            m["launch_to_ready_median_s"] = statistics.median(ready)
        for t in res["first_use"]:
            if t["state"] == "ok":
                m["first_use_launch_to_ready_s"] = t["launch_to_ready_s"]
                m["first_use_first_content_s"] = t["first_content_s"]

    def sustained(self, srv, made, telemetry):
        """--sustained: generate continuously, logging speed, clocks and temperatures
        every 30 s; report the first and final rates."""
        end = time.monotonic() + self.args.sustained * 60
        t0 = time.monotonic()
        log, next_log, last = [], 0.0, None
        while time.monotonic() < end:
            r = srv.chat(made[0], ANSWER_TOKENS)
            last = (r["timings"] or {}).get("predicted_per_second")
            el = time.monotonic() - t0
            if el >= next_log:
                temps = read_temps(self.root)
                gpu_mhz = None
                if telemetry[0] == "amdgpu":
                    gpu_mhz = parse_pp_dpm(self.root.read("sys", "class", "drm", telemetry[1],
                                                          "device", "pp_dpm_sclk"))
                elif telemetry[0] == "nvidia":
                    g = next((g for g in self.nvidia_gpus() if g["index"] == telemetry[1]), {})
                    gpu_mhz = g.get("clocks.sm")
                log.append({"t_s": round(el), "tok_s": last, "cpu_mhz": cpu_mhz(self.root),
                            "cpu_temp": cpu_temp(temps), "gpu_temp": gpu_temp(temps),
                            "gpu_mhz": gpu_mhz})
                next_log += 30
        return {"minutes": self.args.sustained, "first_tok_s": log[0]["tok_s"] if log else None,
                "final_tok_s": last, "log": log}

    def llama_bench(self, build, model_path, backend, device, placement):
        """llama-bench prompt and generation rates, diagnostics only."""
        argv = [build["bench"], "-m", model_path, "-p", "512", "-n", "128", "-r", "3", "-o", "json",
                "-t", str(self.threads)]
        argv += ["-dev", "none", "-ngl", "0"] if backend == "cpu" else ["-dev", device.name, "-ngl", "999"]
        if placement == "experts-in-ram":
            argv += ["-ncmoe", "999"]
        env = dict(os.environ, LD_LIBRARY_PATH=":".join(build["libs"]), CUDA_DEVICE_ORDER="PCI_BUS_ID")
        rc, out = self.reg.run(argv, timeout=1800, env=env)
        with open(os.path.join(self.raw, f"llama-bench-{self.next_id()}.log"), "w") as f:
            f.write(out or "")
        out_d = {}
        try:
            for row in json.loads(out[out.index("["):]):
                if row.get("n_prompt") and not row.get("n_gen"):
                    out_d["pp_tok_s"] = row.get("avg_ts")
                elif row.get("n_gen") and not row.get("n_prompt"):
                    out_d["tg_tok_s"] = row.get("avg_ts")
        except (ValueError, TypeError, AttributeError):
            pass
        return out_d

    # ---- CUDA preflight

    def cuda_preflight(self, pins, devices_by_backend):
        """CUDA only when the driver is new enough and the tiny model runs fully on the
        GPU, before any large download. Returns (ok, reason, BenchError or None)."""
        gpus = self.nvidia_gpus()
        if not gpus:
            return False, "nvidia-smi found no NVIDIA GPU", None
        drv = gpus[0]["driver_version"]
        if not driver_meets(drv):
            return False, (f"driver {drv} is older than {'.'.join(map(str, CUDA_MIN_DRIVER))}, "
                           "the minimum for CUDA 12.8"), None
        try:
            build = self.get_build(pins, "cuda")
        except BenchError as e:
            return False, e.msg, e
        devices = self.list_devices(build)
        devices_by_backend["cuda"] = (devices, build)
        dev, err = select_device(devices, "cuda", self.args.device.get("cuda"))
        if err:
            return False, err, None
        srv = None
        try:
            srv = Server(self, build, self.get_file(pins[("model", TINY_MODEL)]), "cuda", dev,
                         "full", log_name="cuda-preflight")
            srv.start()
            ok, reason, _ = check_offload(srv.log_text(), "cuda", dev.name)
            if not ok:
                return False, f"tiny model check: {reason}", None
            r = srv.chat([{"role": "user", "content": "Say hello."}], 8, ignore_eos=False)
            if not r["content"].strip():
                return False, "tiny model produced no text on the GPU", None
        except BenchError as e:
            return False, f"tiny model check: {e.msg}", e
        finally:
            if srv:
                srv.stop()
        return True, "", None

    # ---- embedding

    def embedding(self, pins, backend, device, build):
        mode = self.args.mode
        n = self.args.embed_chunks or EMBED_CHUNKS[mode]
        out = {"backend": backend, "device": device.name if device else None, "chunks": n,
               "estimate": mode != "qualify", "state": "measured", "reason": ""}
        mark = self.sampler.mark()
        srv = Server(self, build, self.get_file(pins[("model", EMBED_MODEL)]), backend, device,
                     "full", embedding=True, log_name="embedding", priority_low=(mode == "qualify"))
        db_path = os.path.join(self.raw, "embeddings.sqlite")
        try:
            srv.start()
            ok, reason, _ = check_offload(srv.log_text(), backend, device.name if device else None)
            if not ok:
                out.update(state="invalid", reason=reason)
                return out
            chunks = synthetic_chunks(n, EMBED_WORDS, seed=11)
            db = sqlite3.connect(db_path)
            db.execute("CREATE TABLE IF NOT EXISTS emb (id INTEGER PRIMARY KEY, dim INTEGER, v BLOB)")
            t0 = time.monotonic()
            for i in range(0, n, EMBED_BATCH):
                batch = chunks[i:i + EMBED_BATCH]
                data = srv.api("POST", "/v1/embeddings", {"input": batch})
                vecs = [d["embedding"] for d in data["data"]]
                if len(vecs) != len(batch):
                    raise BenchError("the embedding server returned the wrong number of vectors")
                db.executemany("INSERT INTO emb (dim, v) VALUES (?, ?)",
                               [(len(v), json.dumps(v).encode()) for v in vecs])
                db.commit()
            secs = time.monotonic() - t0
            db.close()
            out.update(seconds=round(secs, 2), chunks_per_s=n / secs if secs else None,
                       estimated_10k_min=(10000 / (n / secs)) / 60 if secs else None)
        finally:
            srv.stop()
            out["memory"] = summarize_samples(self.sampler.since(mark))
        return out

    # ---- quality

    def quality(self, pins, configs, chosen):
        """Quality tasks on the configurations measured valid: configs is [(key, placement,
        backend)]. Each is checked again for fit and, once loaded, for placement."""
        with open(os.path.join(FIXTURES, "tasks.json"), encoding="utf-8") as f:
            tasks = json.load(f)["tasks"]
        outputs, skipped = {}, []
        for key, placement, b in configs:
            dev, build, _ = chosen[b]
            pin = pins[("model", key)]
            label = key if placement == "full" else f"{key} ({placement})"
            why = self.fit_check(pin, placement, b, dev)
            if why:
                skipped.append({"config": label, "reason": why})
                continue
            srv = Server(self, build, self.get_file(pin), b, dev, placement,
                         log_name=f"quality-{key}")
            try:
                srv.start()
                ok, why, _ = check_offload(srv.log_text(), b, dev.name if dev else None, placement)
                if not ok:
                    skipped.append({"config": label, "reason": why})
                    continue
                outputs[label] = {t["id"]: srv.chat(quality_messages(t), 256,
                                                    ignore_eos=False)["content"].strip()
                                  for t in tasks}
            finally:
                srv.stop()
        if not outputs:
            with open(os.path.join(self.out, "review-sheet.md"), "w", encoding="utf-8") as f:
                f.write("# Quality review sheet\n\nNo configuration was measured valid and "
                        "loaded, so there is nothing to review.\n")
            return {"state": "unmeasured", "tasks": len(tasks), "skipped": skipped,
                    "reason": "no configuration was measured valid and loaded"}
        # Review sheet with model names hidden: labels shuffled per task, key kept apart.
        rng = random.SystemRandom()
        sheet = ["# Quality review sheet", "",
                 "Model names are hidden. For each output write a verdict (good / acceptable / "
                 "poor) and any critical error (a wrong fact, a wrong action, unsafe advice).", ""]
        key_map, autos = {}, {k: [0, 0] for k in outputs}
        for t in tasks:
            models = list(outputs)
            rng.shuffle(models)
            key_map[t["id"]] = {}
            sheet += [f"## {t['id']} ({t['kind']})", "", "Input:", "",
                      "> " + t["input"].replace("\n", "\n> "),
                      "", "Rule: " + t["rule"], ""]
            for i, m in enumerate(models):
                label = chr(ord("A") + i)
                key_map[t["id"]][label] = m
                chk = auto_check(t, outputs[m][t["id"]])
                autos[m][0] += chk["ok"]
                autos[m][1] += 1
                sheet += [f"### Output {label}", "", "```", outputs[m][t["id"]], "```", "",
                          "Verdict: ____  Critical errors: ____", ""]
        with open(os.path.join(self.out, "review-sheet.md"), "w", encoding="utf-8") as f:
            f.write("\n".join(sheet))
        with open(os.path.join(self.raw, "review-key.json"), "w", encoding="utf-8") as f:
            json.dump(key_map, f, indent=1)
        return {"state": "unmeasured", "tasks": len(tasks), "skipped": skipped,
                "reason": "awaiting the reviewer's verdicts (review-sheet.md); "
                          "automatic rubric checks are hints only",
                "auto_checks": [{"config": k, "passed": v[0], "total": v[1]} for k, v in autos.items()]}

    # ---- gates

    def gates(self, caps, gen_min):
        out = []
        mode = self.args.mode
        trials = self.trials
        for res in self.report["results"]:
            base = {"config": res["config"], "backend": res["backend"]}
            block_caps = list(caps)
            if res["state"] != "valid":
                reason = f"{res['state']}: {res['reason']}"
                for g in ("first_content", "generation_speed", "mem_available_floor"):
                    out.append({**base, "gate": g, "state": "unmeasured", "reason": reason})
                continue
            if self.args.first_use:
                continue
            if "invalid" in res.get("desktop_load", []):
                block_caps.append("the browser load was lost during this configuration")
            # Speed gates need every pass to start cool and a validated decoding workload.
            speed_caps = list(block_caps)
            if any(c.get("state") == "timeout" for c in res.get("cooling", [])):
                speed_caps.append("cooling timed out before a pass, so its speed may be "
                                  "throttled; it can't qualify sustained speed")
            th = res.get("thinking") or {"state": "unmeasured", "reason": "not run"}
            th_why = None
            if th["state"] != "pass":
                th_why = "thinking off/on/off check " + th["state"] + \
                    (f": {th['reason']}" if th.get("reason") else "")
            th_state = "fail" if th["state"] == "fail" else "unmeasured"
            # Memory gates need a valid near-full-context trial in every pass, sampled.
            fcs = res.get("full_context") or []
            bad = [t for t in fcs if t.get("state") != "ok"]
            if not fcs:
                fc_why = "no near-full-context trial"
            elif bad:
                fc_why = "near-full-context trial invalid: " + "; ".join(bad[0].get("problems") or [])
            elif any(not t.get("memory_samples") for t in fcs):
                fc_why = "no memory samples during the near-full-context trial"
            else:
                fc_why = None

            for state in ("resident", "unloaded"):
                for n in PROMPT_SIZES:
                    vals = [t["first_content_s"] for t in res[state]
                            if t["prompt"] == n and t["state"] == "ok"]
                    g = evaluate_gate(vals, GATE_FIRST_CONTENT[n], stat="p95", higher_is_better=False,
                                      mode=mode, expected_n=trials, caps=speed_caps)
                    if state == "unloaded":
                        g["reason"] = "; ".join(x for x in (g["reason"], "file cache uncontrolled") if x)
                    out.append({**base, **_require(g, th_why, th_state),
                                "gate": f"first_content_{n}_{state}",
                                "threshold": GATE_FIRST_CONTENT[n], "unit": "s", "stat": "p95"})
            gen = [t["gen_tok_s"] for t in res["resident"] if t["state"] == "ok"]
            g = evaluate_gate(gen, gen_min, stat="median", higher_is_better=True,
                              mode=mode, expected_n=2 * trials, caps=speed_caps)
            out.append({**base, **_require(g, th_why, th_state),
                        "gate": "generation_speed", "threshold": gen_min, "unit": "tok/s",
                        "stat": "median"})
            mem = res.get("memory") or {}
            mins = [mem.get("mem_available_min")]
            g = evaluate_gate(mins, MEM_FLOOR, stat="min", higher_is_better=True,
                              mode=mode, caps=block_caps,
                              unmeasured_reason="MemAvailable not readable")
            out.append({**base, **_require(g, fc_why, "unmeasured"),
                        "gate": "mem_available_floor", "threshold": MEM_FLOOR, "unit": "bytes",
                        "stat": "min"})
            if res["backend"] != "cpu":
                free = None
                why = "no telemetry for this device: " + str(res.get("telemetry"))
                if mem.get("nv_free_min_mib") is not None:
                    free = mem["nv_free_min_mib"] * MiB
                elif mem.get("vram_free_min") is not None:
                    if (mem.get("vram_total") or 0) >= 6 * GiB:
                        free = mem["vram_free_min"]
                    else:
                        why = "integrated GPU: its memory is RAM, covered by the MemAvailable gate"
                g = evaluate_gate([free], VRAM_RESERVE, stat="min", higher_is_better=True,
                                  mode=mode, caps=block_caps, unmeasured_reason=why)
                if free is not None:
                    g = _require(g, fc_why, "unmeasured")
                out.append({**base, **g, "gate": "vram_reserve", "threshold": VRAM_RESERVE,
                            "unit": "bytes", "stat": "min"})
        out.append({"gate": "compositor_missed_frames", "state": "unmeasured",
                    "reason": UNMEASURED[0][1]})
        emb = self.report.get("embedding")
        if emb:
            ecaps = list(caps)
            if mode == "qualify" and not on_ac(self.report["run"].get("started_power")):
                ecaps.append("the qualifying embedding run must be on AC power")
            if emb.get("estimate"):
                ecaps.append("10,000-chunk time is an estimate from a shorter run")
            if "invalid" in emb.get("desktop_load", []):
                ecaps.append("the browser load was lost during the embedding run")
            vals = [emb.get("chunks_per_s")] if emb.get("state") == "measured" else []
            out.append({**evaluate_gate(vals, EMBED_RATE, stat="min", higher_is_better=True,
                                        mode=mode, caps=ecaps,
                                        unmeasured_reason=emb.get("reason") or "not run"),
                        "gate": "embedding_rate", "config": EMBED_MODEL, "backend": emb.get("backend"),
                        "threshold": EMBED_RATE, "unit": "chunks/s", "stat": "overall"})
        # Reasons that hold for the whole run are listed once (run.caps), not per gate.
        run_level = set(caps) | {SCREEN_CAP}
        for g in out:
            if g.get("reason"):
                g["reason"] = "; ".join(p for p in g["reason"].split("; ") if p not in run_level)
        return out

    # ---- main flow

    def execute(self):
        a = self.args
        started = time.monotonic()
        date = datetime.date.today().isoformat()
        rep = self.report
        with open(PINS_PATH, encoding="utf-8") as f:
            pins_text = f.read()
        pins = parse_pins(pins_text)
        rep["script"] = {"version": VERSION, "sha256": sha256_file(os.path.abspath(__file__)),
                         "pins_sha256": hashlib.sha256(pins_text.encode()).hexdigest(),
                         "pages_sha256": pages_digest(os.path.join(FIXTURES, "pages")),
                         "tasks_sha256": sha256_file(os.path.join(FIXTURES, "tasks.json")),
                         "llama_tag": _first_llama_tag(pins)}
        cpuinfo = self.root.read("proc", "cpuinfo")
        self.threads = physical_cores(cpuinfo) or os.cpu_count() or 4
        self.trials = a.trials or TRIALS[a.mode]
        rep["system"] = self.system_info()
        tier, source = self.resolve_tier()
        self.say(f"tier: {tier} ({source})")
        spec = TIERS[tier]
        rows = list(spec["rows"])
        if a.plus_option and spec.get("plus_option"):
            rows.append(spec["plus_option"])
        backends = a.backend or spec["backends"]
        start_power = power_source(self.root)
        uptime = (self.root.read("proc", "uptime") or "0").split()[0]
        rep["run"] = {"date": date, "mode": a.mode, "tier": tier, "tier_source": source,
                      "backends": backends, "trials": self.trials, "first_use": a.first_use,
                      "uptime_min": round(float(uptime) / 60, 1),
                      "sustained_min": a.sustained, "no_browser": a.no_browser,
                      "started_power": start_power, "interrupted": False}
        caps = []
        if a.no_browser:
            caps.append("--no-browser runs are diagnostic")
        if a.trials or a.embed_chunks:
            caps.append("custom trial or chunk counts")
        if a.llama_dir or a.model_file:
            caps.append("unpinned llama.cpp or model files")
        if a.root != "/":
            caps.append("fake system root")
        if rep["system"].get("session") != "wayland" or "KDE" not in (rep["system"].get("desktop") or ""):
            caps.append("not a Plasma Wayland session")
        if a.first_use and float(uptime) > 15 * 60:
            caps.append("--first-use run more than 15 minutes after boot")
        for item, why in UNMEASURED:
            rep["unmeasured"].append({"item": item, "reason": why})
        if tier == "plus":
            rep["unmeasured"].append({"item": "qwen4-35b-a3b", "reason": "needs its lookup table "
                                      "from SSD, not measured in version 1"})
        if tier == "performance" and not a.plus_option:
            rep["unmeasured"].append({"item": "qwen3.6-35b-a3b experts-in-ram",
                                      "reason": "run with --plus-option to measure (22 GB download)"})

        files = self.plan_files(pins, rows, backends, embedding=not a.skip_embedding)
        if a.llama_dir:
            files = [p for p in files if p.kind != "llama"]
        files = [p for p in files if not (p.kind == "model" and p.key in dict(a.model_file or []))]
        self.confirm_downloads(files)

        self.out = os.path.join(a.out, run_dir_name(a.out, date))
        self.raw = os.path.join(self.out, "raw")       # local only, never packed
        os.makedirs(self.raw, mode=0o700)
        self.say(f"Writing to {self.out}")
        self.sampler = Sampler(self.root, nvidia_smi=self.nvidia_smi)
        self.sampler.start()
        start_temp = cpu_temp(read_temps(self.root))
        try:
            # Builds and devices; CUDA first so its preflight runs before large downloads.
            builds = {}
            if "cuda" in backends:
                ok, why, err = self.cuda_preflight(pins, builds)
                rep["cuda"] = {"state": "supported" if ok else "unsupported", "reason": why}
                if err:
                    rep["cuda"].update(error_code=err.code, detail=str(err))
                if not ok:
                    self.say(f"CUDA unsupported: {why}")
                    backends = [b for b in backends if b != "cuda"]
            for b in backends:
                if b not in builds:
                    build = self.get_build(pins, b)
                    builds[b] = (self.list_devices(build) if b != "cpu" else [], build)
            rep["devices"] = [{**dataclasses.asdict(d), "backend_build": b}
                              for b, (devs, _) in builds.items() for d in devs]
            chosen = {}
            for b in backends:
                dev, err = select_device(builds[b][0], b, a.device.get(b))
                if err:
                    rep["results"].append({"config": "-", "backend": b, "state": "skipped", "reason": err})
                    self.say(f"skipping {b}: {err}")
                    continue
                tel = telemetry_for(dev, amd_cards(self.root), self.root, self.nvidia_gpus())
                chosen[b] = (dev, builds[b][1], tel)
            backends = [b for b in backends if b in chosen]

            self.start_browser()
            if rep["baseline"]["browser"] != "measured" and not a.no_browser:
                caps.append("no browser load (" + rep["baseline"].get("reason", "") + ")")
            # AI-off baseline: the desktop and Brave with no model loaded.
            mark = self.sampler.mark()
            time.sleep(10 if a.mode == "screen" else 30)
            rep["baseline"]["memory"] = summarize_samples(self.sampler.since(mark))

            for key, placement in rows:
                passes = plan_passes(backends, self.trials) if not a.first_use else \
                    [(backends[0], 1)] if backends else []
                done = {}
                for b, n in passes:
                    if placement == "experts-in-ram" and b == "cpu":
                        continue
                    cooling = self.wait_cool(start_temp)
                    dev, build, tel = chosen[b]
                    self.say(f"{key} on {b} ({dev.name if dev else 'CPU'}): {n} trials")
                    pin = pins[("model", key)]
                    self.sampler.telemetry = tel
                    r = self.new_result(pin, placement, b, dev, tel)
                    if b not in done:
                        rep["results"].append(r)
                    r["cooling"].append(cooling)
                    r["desktop_load"].append(self.browser_check())
                    try:
                        self.run_block(r, pin, placement, b, dev, build, n, tel)
                    finally:
                        r["desktop_load"].append(self.browser_check())
                        if b in done:          # second pass: merge into the first
                            _merge_pass(done[b], r)
                            self._metrics(done[b])
                        else:
                            done[b] = r

            if not a.skip_embedding and backends and not a.first_use:
                b = backends[0]
                dev, build, tel = chosen[b]
                self.sampler.telemetry = tel
                self.say(f"embedding on {b}")
                load = [self.browser_check()]
                try:
                    rep["embedding"] = self.embedding(pins, b, dev, build)
                except BenchError as e:
                    rep["embedding"] = {"state": "error", "reason": e.msg, "error_code": e.code,
                                        "detail": str(e), "backend": b}
                rep["embedding"]["desktop_load"] = load + [self.browser_check()]
            if not a.skip_quality and backends and not a.first_use:
                # Only configurations measured valid, each on its first valid backend.
                configs = []
                for key, placement in rows:
                    for b in backends:
                        if any(r.get("config") == key and r.get("placement") == placement and
                               r.get("backend") == b and r.get("state") == "valid"
                               for r in rep["results"]):
                            configs.append((key, placement, b))
                            break
                self.say("quality tasks")
                try:
                    rep["quality"] = self.quality(pins, configs, chosen)
                except BenchError as e:
                    rep["quality"] = {"state": "unmeasured", "reason": f"error: {e.msg}",
                                      "error_code": e.code, "detail": str(e)}
        except BenchError as e:
            rep["run"].update(error=e.msg, error_code=e.code, error_detail=str(e))
        except (KeyboardInterrupt, SystemExit) as e:
            # Stop everything first, write what was measured, then let the exit go on.
            rep["run"].update(interrupted=True, error="interrupted", error_code="interrupted")
            self.stop_browser()
            self.reg.stop_all()
            self.sampler.stop()
            self.finish(caps, spec, started)
            raise e
        finally:
            self.stop_browser()
            self.reg.stop_all()
            self.sampler.stop()
        self.finish(caps, spec, started)
        return 1 if rep["run"].get("error") else 0

    def finish(self, caps, spec, started):
        """Gates, results.json, summary.md and the archive, from what was measured."""
        rep = self.report
        powers = summarize_samples(self.sampler.since(0))["power_sources"]
        rep["run"]["power_changes"] = powers
        if len(powers) > 1:
            caps.append("power source changed during the run")
        rep["run"]["duration_min"] = round((time.monotonic() - started) / 60, 1)
        rep["gates"] = self.gates(caps, spec["gen_min"])
        rep["run"]["caps"] = ([SCREEN_CAP] if self.args.mode != "qualify" else []) + caps
        clean = filter_report(rep, secret_words=self.secrets)
        with open(os.path.join(self.raw, "full-report.json"), "w") as f:
            json.dump(rep, f, indent=1, default=str)
        with open(os.path.join(self.out, "results.json"), "w") as f:
            json.dump(clean, f, indent=1, sort_keys=True)
        with open(os.path.join(self.out, "summary.md"), "w") as f:
            f.write(build_summary(clean))
        top = os.path.basename(self.out)
        archive = os.path.join(self.out, top + ".tar.gz")
        make_archive(self.out, ["results.json", "summary.md"], archive, int(time.time()), top=top)
        self.say("\nGates:")
        if clean["run"].get("caps"):
            self.say("  (no gate can pass in this run: " + "; ".join(clean["run"]["caps"]) + ")")
        for g in clean["gates"]:
            self.say(f"  {g.get('gate')} {g.get('config') or ''} {g.get('backend') or ''}: "
                     f"{g.get('state')}" + (f" ({g['reason']})" if g.get("reason") else ""))
        self.say(f"\nTo share: {archive}\nIt holds exactly these files (owner and group 0, no names):")
        for m in list_archive(archive):
            self.say(f"  {m['name']}  {m['size']} bytes")
        self.say("Read summary.md before sharing it: hardware and driver details together can "
                 "still identify a machine. Nothing has been uploaded.")


def _require(gate, why, state):
    """A gate whose prerequisite failed: keep its measurement, set state, add the reason."""
    if not why:
        return gate
    return {**gate, "state": state,
            "reason": "; ".join(x for x in (why, gate.get("reason")) if x)}


def _merge_pass(prev, r):
    """Merge a configuration's second pass into its first. Every record of both passes is
    kept (trials, near-full-context runs, thinking checks, sustained logs, cooling and
    browser checks), so gates are derived from both: a failure in either counts."""
    for k in ("resident", "unloaded", "first_use", "full_context", "thinking_checks",
              "sustained", "cooling", "desktop_load"):
        prev[k] += r[k]
    prev["thinking"] = combine_thinking(prev["thinking_checks"])
    if r["state"] != "valid" and prev["state"] == "valid":
        prev.update(state=r["state"], reason=r["reason"])
        for k in ("error_code", "error_detail"):
            if k in r:
                prev[k] = r[k]
    prev["memory"] = _merge_memory(prev.get("memory"), r.get("memory"))
    prev["metrics"] = {}


def _merge_memory(a, b):
    """Combine two memory summaries of the same model and backend (two passes)."""
    if not a or not b:
        return a or b
    out = {}
    for k in set(a) | set(b):
        x, y = a.get(k), b.get(k)
        if x is None or y is None:
            out[k] = x if y is None else y
        elif k == "power_sources":
            out[k] = x + [p for p in y if p not in x]
        elif k.endswith(("_min", "_min_mib")):
            out[k] = min(x, y)
        elif k in ("samples", "swap_in_pages", "swap_out_pages", "psi_some_us", "psi_full_us"):
            out[k] = x + y
        else:
            out[k] = max(x, y)
    return out


# ------------------------------------------------------------------------- CLI

def cache_dir():
    base = os.environ.get("XDG_CACHE_HOME") or os.path.join(os.path.expanduser("~"), ".cache")
    return os.path.join(base, "vesper-ai-bench")


def lock_path(cache):
    """The lock file: next to the cache, not in it, so --clean can hold it while it
    deletes the cache."""
    return os.path.join(os.path.dirname(os.path.abspath(cache)), "vesper-ai-bench.lock")


def lock_cache(cache):
    """Hold an exclusive lock on the cache for this run (fcntl, released when closed or at
    exit). The lock file is never followed through a symlink and never truncated."""
    import fcntl
    path = lock_path(cache)
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    try:
        fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    except OSError as e:
        raise BenchError(f"can't open the lock file {path}: {e.strerror}", "lock") from None
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        raise BenchError("another ai-bench run is using the cache", "lock") from None
    return os.fdopen(fd, "r+b", buffering=0)


def clean_cache(path):
    """--clean: delete the cache folder, and only it, holding the lock throughout."""
    if os.path.basename(path.rstrip("/")) != "vesper-ai-bench" or os.path.islink(path):
        raise BenchError("refusing to delete an unexpected cache path")
    lock = lock_cache(path)
    try:
        if not os.path.exists(path):
            print("Nothing to clean.")
            return 0
        shutil.rmtree(path)
    finally:
        lock.close()
    print(f"Deleted {path}")
    return 0


def _kv(s):
    k, sep, v = s.partition("=")
    if not sep or not k or not v:
        raise argparse.ArgumentTypeError("expected KEY=VALUE")
    return k, v


def parse_args(argv=None):
    p = argparse.ArgumentParser(
        prog="ai-bench.py", description="Measure Vesper's AI tiers on this machine "
        "(docs/plans/M4-ai.md). Nothing is uploaded.")
    mode = p.add_mutually_exclusive_group()
    mode.add_argument("--screen", dest="mode", action="store_const", const="screen",
                      help="first look: 5 trials per case, at best inconclusive (default)")
    mode.add_argument("--qualify", dest="mode", action="store_const", const="qualify",
                      help="tier decision: 20 trials per case, the full embedding run")
    p.set_defaults(mode="screen")
    p.add_argument("--tier", choices=sorted(TIERS),
                   help="models to measure (default: vesper-ai-tier's recommendation, or basic)")
    p.add_argument("--backend", type=lambda s: s.split(","),
                   help="comma-separated: cpu, vulkan, cuda (default: the tier's routes)")
    p.add_argument("--device", type=_kv, action="append", default=[],
                   help="BACKEND=DEVICE, e.g. vulkan=Vulkan1, when a backend lists several")
    p.add_argument("--first-use", action="store_true",
                   help="run right after a reboot: one unloaded request per model")
    p.add_argument("--sustained", type=int, metavar="MINUTES", default=0,
                   help="also generate for MINUTES, logging speed, clocks and temperatures")
    p.add_argument("--plus-option", action="store_true",
                   help="performance tier: also the Plus model with experts in RAM (22 GB)")
    p.add_argument("--no-browser", action="store_true", help="skip Brave (diagnostic run)")
    p.add_argument("--brave", metavar="PATH", help="Brave binary (default: found on PATH)")
    p.add_argument("--skip-embedding", action="store_true")
    p.add_argument("--skip-quality", action="store_true")
    p.add_argument("--llama-bench", action="store_true",
                   help="also run llama-bench (diagnostics only)")
    p.add_argument("--yes", action="store_true", help="accept the downloads without asking")
    p.add_argument("--out", default=".", help="where ai-bench-<date>/ goes (default: here)")
    p.add_argument("--start-timeout", type=float, default=600, metavar="S")
    p.add_argument("--request-timeout", type=float, default=600, metavar="S")
    p.add_argument("--check-pins", action="store_true",
                   help="validate tools/bench/ai-bench.pins and print the URLs, then exit")
    p.add_argument("--clean", action="store_true",
                   help="delete ~/.cache/vesper-ai-bench and exit")
    # For tests and development; any of these marks the run diagnostic.
    p.add_argument("--root", default="/", help=argparse.SUPPRESS)
    p.add_argument("--llama-dir", help=argparse.SUPPRESS)
    p.add_argument("--model-file", type=_kv, action="append", help=argparse.SUPPRESS)
    p.add_argument("--trials", type=int, help=argparse.SUPPRESS)
    p.add_argument("--embed-chunks", type=int, help=argparse.SUPPRESS)
    p.add_argument("--cache", help=argparse.SUPPRESS)
    args = p.parse_args(argv)
    args.device = dict(args.device)
    if args.backend:
        bad = [b for b in args.backend if b not in ("cpu", "vulkan", "cuda")]
        if bad:
            p.error(f"unknown backend {', '.join(bad)}")
    if args.sustained < 0:
        p.error("--sustained must be positive")
    return args


def main(argv=None):
    args = parse_args(argv)
    cache = args.cache or cache_dir()
    try:
        if args.check_pins:
            with open(PINS_PATH, encoding="utf-8") as f:
                pins = parse_pins(f.read())
            for p in pins.values():
                print(f"{p.kind} {p.key}: {p.url} ({p.size} bytes, {p.license}"
                      f"{', optional' if p.optional else ''})")
            return 0
        if os.geteuid() == 0:
            raise BenchError("refusing to run as root; run as your normal user")
        if args.clean:
            return clean_cache(cache)
        with open(PINS_PATH, encoding="utf-8") as f:
            parse_pins(f.read())
        if args.root == "/" and (platform.system() != "Linux" or platform.machine() != "x86_64"):
            raise BenchError("this script runs on Linux x86_64 only")
        os.makedirs(cache, mode=0o700, exist_ok=True)
        lock = lock_cache(cache)
        bench = Bench(args)
        bench.cache = cache
        install_signal_handlers(bench.reg)
        try:
            return bench.execute()
        finally:
            bench.reg.stop_all()
            lock.close()
    except PinError as e:
        print(f"ai-bench: bad pins file: {e}", file=sys.stderr)
        return 2
    except BenchError as e:
        print(f"ai-bench: {e}", file=sys.stderr)
        return 2
    except KeyboardInterrupt:
        print("ai-bench: interrupted; every process it started has been stopped", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
