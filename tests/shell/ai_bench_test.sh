#!/bin/sh
# ai_bench_test.sh
#
# tools/bench/ai-bench.py with stand-ins for the model server and the browser: what it measures,
# what it downloads, and that it leaves nothing behind.
#
# Author: Kayyleb
# Created: 2026-12-17
# License: GPL-3.0-or-later

set -eu

repo=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' 0
trap 'exit 1' HUP INT TERM
cd "$tmp"
export TMPDIR="$PWD" HOME="$PWD/zzsentinelhome" XDG_CACHE_HOME="$PWD/cache"
export USER=zzsentineluser LOGNAME=zzsentineluser

python3 -I -B - "$repo" <<'PY'
import argparse
import contextlib
import fcntl
import gzip
import hashlib
import importlib.util
import io
import itertools
import json
import math
import os
from pathlib import Path
import platform
import re
import shutil
import signal
import socket
import subprocess
import sys
import tarfile
import tempfile
import time
import unittest
from unittest.mock import patch

TMP = Path.cwd()
REPO = Path(sys.argv.pop())
TOOLS = REPO / "tools/bench"
FIXTURES = REPO / "tests/fixtures/ai_bench"
# Containers often run make test as root. Exercise the real normal-user CLI
# there too, including when the checkout itself is in a root-only directory.
if os.geteuid() == 0:
    import pwd
    nobody = pwd.getpwnam("nobody")
    subject = TMP / "subject"
    subject.mkdir()
    for name in ("ai-bench.py", "ai-bench.pins"):
        shutil.copyfile(TOOLS / name, subject / name)
    shutil.copytree(TOOLS / "ai-bench", subject / "ai-bench")
    shutil.copytree(FIXTURES, subject / "fixtures")
    TOOLS, FIXTURES = subject, subject / "fixtures"
    os.chown(TMP, nobody.pw_uid, nobody.pw_gid)
    os.setgroups([])
    os.setgid(nobody.pw_gid)
    os.setuid(nobody.pw_uid)

BENCH = TOOLS / "ai-bench.py"
CACHE = TMP / "cache/vesper-ai-bench"
OUT = TMP / "out"
BIN = TMP / "bin"
BIN.mkdir()
Path.home().mkdir()
CACHE.parent.mkdir()
(BIN / "python3").symlink_to(sys.executable)
ROOT = TMP / "root"
ROOT.mkdir()
MODELS = ("qwen3.5-2b", "qwen3.5-0.8b")
MODELS_ALL = (*MODELS, "qwen3-embedding-0.6b")
GPU_ID = "GPU-12345678-1234-1234-1234-123456789abc"
NVIDIA = "0, NVIDIA Example, 570.86.15, 8192, 5200, 2992, [N/A], [Not Supported]"
CPUINFO = "\n\n".join(
    f"processor : {i}\nphysical id : {i // 2}\ncore id : 0\n"
    "model name : Test CPU\nflags : sse avx2" for i in range(4))
LLAMA = TMP / "llama"
(LLAMA / "bin").mkdir(parents=True)
exe = LLAMA / "bin/llama-server"
shutil.copyfile(FIXTURES / "llama-server.py", exe)
exe.chmod(0o755)
MODEL = TMP / "m.gguf"
MODEL.write_bytes(b"fixture")

def write(base, name, value):
    path = base / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(str(value) + "\n")
    return path

write(ROOT, "proc/meminfo", "MemTotal: 24000000 kB\nMemAvailable: 20971520 kB\n"
      "SwapTotal: 1024 kB\nSwapFree: 1000 kB")
write(ROOT, "proc/cpuinfo", CPUINFO)
write(ROOT, "proc/uptime", "123.45 67.89")
write(ROOT, "etc/os-release", 'PRETTY_NAME="Test Linux"')
for name, value in {"plasmashell": "plasmashell 6.3.5 /home/zzsentineluser/x",
                    "kwin_wayland": "kwin 6.3.5", "kscreen-doctor": "1:1920x1080@60*",
                    "powerprofilesctl": "balanced"}.items():
    write(BIN, name, "#!/bin/sh\nprintf '%s\\n' '" + value + "'").chmod(0o755)
write(BIN, "vesper-ai-tier", '#!/bin/sh\necho "off: yes"; echo "plus: no, too small"; echo "recommended: ${BENCH_TIER:-basic}"').chmod(0o755)
brave = BIN / "brave"
shutil.copyfile(FIXTURES / "brave.py", brave)
brave.chmod(0o755)
write(BIN, "nvidia-smi", """#!/bin/sh
[ "$2" = --format=csv,noheader,nounits ] || exit 1
case "$1" in
    --query-gpu=index,name,driver_version,memory.total,memory.used,memory.free,temperature.gpu,clocks.sm)
        echo '""" + NVIDIA + """' ;;
    --query-compute-apps=pid,used_memory) printf '%s\\n' '4242, 5000' '99, 200' '4242, 10' ;;
    *) exit 1 ;;
esac""").chmod(0o755)

# The CLI executes as a separate interpreter. Install the offline guard there
# too, before the script starts, and record attempts even if it handles an error.
GUARD = '''
import os
import sys
def offline(event, args):
    if event == "socket.getaddrinfo":
        host = args[0]
    elif event in ("socket.connect", "socket.bind") and isinstance(args[1], tuple):
        host = args[1][0]
    elif event in ("socket.gethostbyname", "socket.gethostbyaddr"):
        host = args[0]
    else:
        return
    if host not in ("127.0.0.1", b"127.0.0.1", "::1"):
        with open(os.environ["BENCH_NETWORK_ATTEMPT"], "a") as log:
            print(event, host, file=log)
        raise AssertionError("unexpected network access")
sys.addaudithook(offline)
'''
guard = TMP / "guard"
guard.mkdir()
shutil.copyfile(FIXTURES / "process_records.py", guard / "process_records.py")
(guard / "sitecustomize.py").write_text(GUARD + """
if "BENCH_STATE" in os.environ:
    from process_records import observe_children
    observe_children(os.environ["BENCH_STATE"])
""")
sys.path.insert(0, str(guard))
from process_records import identity
os.environ["BENCH_NETWORK_ATTEMPT"] = str(TMP / "network-attempts")
exec(GUARD, {})
ENV = {k: os.environ[k] for k in ("TMPDIR", "HOME", "XDG_CACHE_HOME", "USER", "LOGNAME",
                                  "BENCH_NETWORK_ATTEMPT")}
ENV.update(PATH=str(BIN), PYTHONPATH=str(guard), PYTHONDONTWRITEBYTECODE="1",
           XDG_SESSION_TYPE="wayland", XDG_CURRENT_DESKTOP="KDE", LC_ALL="C")

# Reject side effects during import, including a process that starts and exits
# or a file that is created and deleted before a directory comparison.
importing = True
def check_import(event, args):
    if importing and (event in {"subprocess.Popen", "os.system", "os.posix_spawn", "os.fork",
                                "os.mkdir", "os.remove", "os.rename", "os.rmdir", "os.symlink",
                                "os.link", "os.truncate", "os.chmod", "socket.__new__"}
                      or (event == "open" and args[2] &
                          (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_TRUNC))):
        raise AssertionError(f"side effect on import: {event}")
sys.addaudithook(check_import)
spec = importlib.util.spec_from_file_location("aibench", BENCH)
m = importlib.util.module_from_spec(spec)
sys.modules[spec.name] = m
spec.loader.exec_module(m)
importing = False

def cli(*args, cache=CACHE):
    return [sys.executable, "-B", "-s", "-P", str(BENCH),
            "--cache", str(cache), "--out", str(OUT), *map(str, args)]

def run_cli(*args, cache=CACHE, env=ENV, timeout=30):
    return subprocess.run(cli(*args, cache=cache), env=env, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                          timeout=timeout)

class Case(unittest.TestCase):
    def setUp(self):
        self.dir = Path(tempfile.mkdtemp(dir=TMP))

    def tearDown(self):
        self.assertFalse(Path(ENV["BENCH_NETWORK_ATTEMPT"]).exists(), "external network attempted")


class Pins(Case):
    def test_committed_and_cli(self):
        pins = m.parse_pins((TOOLS / "ai-bench.pins").read_text())
        expected = {("llama", k) for k in ("cpu", "vulkan", "cuda", "cudart")}
        expected.update(("model", k) for k in (*MODELS_ALL, "qwen3.5-4b", "qwen3.5-9b",
                                               "qwen3.6-35b-a3b"))
        self.assertEqual(set(pins), expected)
        self.assertEqual(len({p.revision for p in pins.values() if p.kind == "llama"}), 1)
        output = run_cli("--check-pins")
        self.assertEqual(output.returncode, 0, output.stdout)
        lines = output.stdout.splitlines()
        self.assertEqual(len(lines), len(pins))
        for (kind, key), p in pins.items():
            with self.subTest(kind=kind, key=key):
                self.assertIn(p.license, ("apache-2.0", "mit"))
                self.assertEqual(p.optional, key == "qwen3.6-35b-a3b")
                base = (f"https://github.com/{p.repo}/releases/download/" if kind == "llama"
                        else f"https://huggingface.co/{p.repo}/resolve/")
                url = base + p.revision + "/" + p.file
                self.assertEqual(p.url, url)
                self.assertEqual(sum(url in line.split() for line in lines), 1)

    def test_invalid_lines(self):
        row = ["llama", "cpu", "a/b", "b123", "x.bin", "4", "ab" * 32, "mit"]
        valid = " ".join(row)
        cases = [valid.rsplit(" ", 1)[0], valid + " extra", valid + " optional extra"]
        for i, bad in [(0, "other"), (1, "metal"), (2, "owner"), (2, "a/b/c"),
                       (3, "b123x"), (4, "dir/x"), (4, "x..bin"), (4, ".hidden"),
                       (5, "0"), (5, "-1"), (5, "lots"), (6, "a" * 63), (6, "A" * 64),
                       (6, "g" * 64), (7, "gpl")]:
            cases.append(" ".join(row[:i] + [bad] + row[i+1:]))
        for rev in ("a" * 39, "A" * 40, "g" * 40):
            cases.append(f"model sample a/b {rev} " + " ".join(row[4:]))
        for bad in cases:
            with self.subTest(row=bad), self.assertRaisesRegex(m.PinError, r"line\s+3\b"):
                m.parse_pins("# comment\n\n" + bad)
        for second in (valid, valid.replace("cpu", "cuda").replace("b123", "b124")):
            with self.subTest(second=second), self.assertRaisesRegex(m.PinError, r"line\s+4\b"):
                m.parse_pins("# comment\n\n" + valid + "\n" + second)

    def setUp(self):
        super().setUp()
        self.data = b"0123456789"
        self.pin = m.Pin("model", "sample", "a/b", "a"*40, "model.bin", len(self.data),
                         hashlib.sha256(self.data).hexdigest(), "mit")

    def test_verify(self):
        path = self.dir / "file"
        for state, data in [("missing", None), ("partial", self.data[:3]),
                            ("oversize", self.data + b"x"), ("bad-hash", b"x"*10),
                            ("ok", self.data)]:
            if data is not None:
                path.write_bytes(data)
            actual, why = m.verify_file(path, self.pin)
            self.assertEqual(actual, state, why)
            if state == "bad-hash":
                self.assertEqual(m.verify_file(path, self.pin, check_hash=False)[0], "ok")

    def test_corrupt_file_in_download_plan(self):
        bench = m.Bench(m.parse_args(["--yes"]))
        bench.cache = self.dir
        dest = Path(m.pin_path(self.dir, self.pin))
        dest.parent.mkdir(parents=True)
        dest.write_bytes(b"x" * self.pin.size)
        # Scale the display unit so the ten-byte pin has a distinguishable printed total.
        with patch.object(m, "GiB", 10), patch.object(m, "sha256_file", wraps=m.sha256_file) as hashed, \
                contextlib.redirect_stdout(io.StringIO()) as log:
            bench.confirm_downloads([self.pin])
        hashed.assert_called_once_with(str(dest))
        self.assertFalse(dest.exists())
        self.assertEqual(bench.to_download, {("model", "sample")})
        self.assertIn("Download 1.00 GiB", log.getvalue())

    def test_long_response(self):
        dest = Path(m.pin_path(self.dir, self.pin))
        part = Path(str(dest) + ".part")
        class Response(io.BytesIO):
            def close(self):
                self.consumed = self.tell()
                super().close()
        response = Response(self.data + b"!" * 100)
        class Opener:
            def open(_, request, timeout):
                return response
        sizes = []
        unlink = os.remove
        def removing(path):
            sizes.append(Path(path).stat().st_size)
            unlink(path)
        with patch.object(os, "remove", side_effect=removing), self.assertRaises(m.BenchError) as error:
            m.download_pin(self.pin, self.dir, opener=Opener(), chunk=5, log=lambda _: None)
        self.assertEqual(error.exception.code, "download")
        self.assertEqual(sizes, [self.pin.size])
        self.assertEqual(response.consumed, self.pin.size + 5)
        self.assertFalse(part.exists())
        self.assertFalse(dest.exists())

    def test_download(self):
        for case, partial, status, body, start in [
                ("resume", b"012", 206, self.data[3:], 3),
                ("ignored-range", b"012", 200, self.data, 3),
                ("oversize", self.data + b"x", 200, self.data, None),
                ("bad-hash", b"", 200, b"x"*10, None),
                ("cached", b"", None, None, None)]:
            with self.subTest(case=case):
                cache = self.dir / case
                dest = Path(m.pin_path(cache, self.pin))
                dest.parent.mkdir(parents=True)
                part = Path(str(dest) + ".part")
                if partial:
                    part.write_bytes(partial)
                if case == "cached":
                    dest.write_bytes(self.data)

                requests = []
                class Opener:
                    def open(_, request, timeout):
                        requests.append(request)
                        response = io.BytesIO(body)
                        response.status = status
                        return response

                def download():
                    m.download_pin(self.pin, cache, opener=Opener(), log=lambda _: None)

                if case == "bad-hash":
                    with self.assertRaises(m.BenchError):
                        download()
                    self.assertFalse(dest.exists())
                else:
                    download()
                    self.assertEqual(dest.read_bytes(), self.data)
                self.assertFalse(part.exists())
                self.assertEqual(len(requests), 0 if case == "cached" else 1)
                for req in requests:
                    self.assertEqual(req.full_url, self.pin.url)
                    headers = {k.lower(): v for k, v in req.header_items()}
                    self.assertRegex(headers.pop("user-agent"), r"^vesper-ai-bench/\S+$")
                    self.assertEqual(headers, {} if start is None else {"range": f"bytes={start}-"})


class Extraction(Case):
    def archive(self, name, link=None):
        path = self.dir / "input.tar"
        with tarfile.open(path, "w") as tar:
            for member in ("first", name):
                info = tarfile.TarInfo(member)
                if member == name and link is not None:
                    info.type, info.linkname = tarfile.SYMTYPE, link
                    tar.addfile(info)
                else:
                    info.size = 3
                    tar.addfile(info, io.BytesIO(b"new"))
        return path

    def test_extract(self):
        dest = self.dir / "install"
        archive = self.archive("build/bin/llama-server")
        m.safe_extract(archive, dest)
        server = dest / "build/bin/llama-server"
        self.assertEqual(Path(m.find_file(dest, "llama-server")), server)
        self.assertEqual(server.read_bytes(), b"new")

    def test_replace_existing(self):
        dest = self.dir / "install"
        write(dest, "obsolete", "old")
        archive = self.archive("build/bin/llama-server")
        with self.assertRaisesRegex(m.BenchError, "already exists"):
            m.safe_extract(archive, dest)
        self.assertEqual(list(dest.iterdir()), [dest / "obsolete"])
        self.assertEqual((dest / "obsolete").read_text(), "old\n")
        self.assertCountEqual(self.dir.iterdir(), [archive, dest])

    def test_install_manifest(self):
        archive = self.archive("bin/llama-server")
        for damage in ("changed", "added", "missing"):
            with self.subTest(damage=damage):
                top = self.dir / damage
                m.install_build([(archive, "")], top, "pins")
                digest = hashlib.sha256(b"new").hexdigest()
                manifest = json.loads((top / m.MANIFEST).read_text())
                self.assertEqual(manifest, {"pins": "pins", "files": {
                    f: {"sha256": digest} for f in ("first", "bin/llama-server")}})
                self.assertTrue(m.check_install(top, "pins")[0])
                server = top / "bin/llama-server"
                if damage == "changed":
                    server.write_bytes(b"bad")
                elif damage == "missing":
                    server.unlink()
                else:
                    write(top, "bin/extra", "extra").chmod(0o755)
                self.assertFalse(m.check_install(top, "pins")[0])

    def test_cuda_install_and_repair(self):
        bench = m.Bench(m.parse_args([]))
        bench.cache = self.dir
        pins = {}
        def cache_archive(key, archive):
            data = archive.read_bytes()
            pin = m.Pin("llama", key, "a/b", "b123", key + ".tar", len(data),
                        hashlib.sha256(data).hexdigest(), "mit")
            dest = Path(m.pin_path(self.dir, pin))
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_bytes(data)
            pins["llama", key] = pin

        cache_archive("cuda", self.archive("bin/llama-server"))
        cache_archive("cudart", self.archive("bad-link", "../../../outside"))
        parent = self.dir / "llama/b123"
        with patch.object(os, "rename", wraps=os.rename) as rename:
            with self.assertRaisesRegex(m.BenchError, "unsafe archive"):
                bench.get_build(pins, "cuda")
            rename.assert_not_called()
        cached_files = {parent / (key + ".tar" + suffix)
                        for key in ("cuda", "cudart") for suffix in ("", ".verified")}
        self.assertEqual(set(parent.iterdir()), cached_files)

        cache_archive("cudart", self.archive("lib/libcudart.so"))
        real_rename = os.rename
        def publish(src, dst):
            self.assertFalse(Path(dst).exists())
            for f in ("bin/llama-server", "cudart/lib/libcudart.so", m.MANIFEST):
                self.assertTrue((Path(src) / f).is_file(), f)
            real_rename(src, dst)
        with patch.object(os, "rename", side_effect=publish) as rename:
            build = bench.get_build(pins, "cuda")
            rename.assert_called_once()
            self.assertEqual(Path(rename.call_args.args[1]), Path(build["top"]))
        server = Path(build["server"])
        server.write_bytes(b"damaged")
        self.assertEqual(bench.get_build(pins, "cuda"), build)
        self.assertEqual(server.read_bytes(), b"new")
        self.assertEqual(set(parent.iterdir()), cached_files | {Path(build["top"])})

    def test_unsafe_members_and_space(self):
        parent = self.dir / "installs"
        parent.mkdir()
        dest = parent / "target"
        for name, link, free in [("../escape", None, None), ("link", "/etc/passwd", None),
                                 ("link", "../../x", None), ("file", None, lambda _: 0)]:
            archive = self.archive(name, link)
            with self.subTest(name=name, link=link):
                with self.assertRaises(m.BenchError):
                    m.safe_extract(archive, dest, free_bytes=free)
                self.assertEqual(list(parent.iterdir()), [], "destination or staging left behind")
                self.assertCountEqual(self.dir.iterdir(), [archive, parent])

    def test_absolute_member(self):
        dest = self.dir / "install"
        # Fail before any attempted write to /abs, even on a privileged host.
        watching = True
        def guard(event, args):
            if watching and event in ("open", "os.mkdir", "os.chmod") and isinstance(args[0], str):
                if args[0] == "/abs" or args[0].startswith("/abs/"):
                    raise AssertionError(f"access outside destination: {args[0]}")
        sys.addaudithook(guard)
        try:
            m.safe_extract(self.archive("/abs/file"), dest)
        finally:
            watching = False
        self.assertEqual((dest / "abs/file").read_bytes(), b"new")


DEVICE_TEXT = """ggml_vulkan: Found 2 Vulkan devices:
ggml_vulkan: 0 = AMD Radeon Graphics (RADV REMBRANDT) (radv) | uma: 1 | fp16: 1
Available devices:
  Vulkan0: AMD Radeon Graphics (RADV REMBRANDT) (8192 MiB, 7934 MiB free)
  CUDA0: NVIDIA GeForce RTX 3060 Ti (7971 MiB, 7800 MiB free)
"""

class Devices(Case):
    def test_parse_and_select(self):
        vk, cu = devices = m.parse_list_devices(DEVICE_TEXT)
        self.assertEqual(vk, m.Device("Vulkan0", "Vulkan", 0, "AMD Radeon Graphics (RADV REMBRANDT)",
                                      8192, 7934))
        self.assertEqual(cu, m.Device("CUDA0", "CUDA", 0, "NVIDIA GeForce RTX 3060 Ti", 7971, 7800))
        self.assertEqual(m.select_device(devices, "cpu"), (None, None))
        self.assertEqual(m.select_device(devices, "vulkan"), (vk, None))
        device, why = m.select_device([vk], "cuda")
        self.assertIsNone(device)
        self.assertTrue(why)
        vk1, = m.parse_list_devices("  Vulkan1: Another AMD (4096 MiB, 4000 MiB free)")
        self.assertEqual(vk1.index, 1)
        devices.append(vk1)
        self.assertEqual(m.select_device(devices, "vulkan", "Vulkan1"), (vk1, None))
        for wanted in (None, "Vulkan3"):
            device, why = m.select_device(devices, "vulkan", wanted)
            self.assertIsNone(device)
            self.assertTrue(why)
            if wanted is None:
                for word in ("Vulkan0", "Vulkan1", "--device"):
                    self.assertIn(word, why)

    def test_offload(self):
        ram = "\n".join(f"{name} model buffer size = 64 MiB"
                        for name in ("CPU_Mapped", "CPU", "CUDA_Host", "Vulkan_Host"))
        using = "using device Vulkan0 (AMD)"
        full = using + "\noffloaded 33/33 layers to GPU\nVulkan0 model buffer size = 128 MiB"
        for backend, log, placement, expected in [
                ("cpu", ram, "full", True),
                ("cpu", ram + "\noffloaded 0/33 layers to GPU", "full", True),
                ("cpu", using, "full", False),
                ("cpu", "offloaded 3/33 layers to GPU", "full", False),
                ("cpu", "CUDA1 KV buffer size = 1 MiB", "full", False),
                ("vulkan", full + "\n" + ram, "full", True),
                ("vulkan", using, "full", False),
                ("vulkan", full.replace("33/33", "20/33"), "full", False),
                ("vulkan", full + "\nusing device Vulkan1 (AMD)", "full", False),
                ("vulkan", full + "\nCUDA1 KV buffer size = 16 MiB", "full", False),
                ("vulkan", full.replace("Vulkan0", "Vulkan1"), "full", False),
                ("vulkan", full + "\n" + ram + "\nVulkan0 KV buffer size = 16 MiB",
                 "experts-in-ram", True),
                ("vulkan", full, "experts-in-ram", False)]:
            with self.subTest(backend=backend, log=log, placement=placement):
                ok, reason, info = m.check_offload(log, backend, None if backend == "cpu"
                                                   else "Vulkan0", placement)
                self.assertEqual(ok, expected, reason)
                if not expected:
                    self.assertTrue(reason)
                if backend == "vulkan" and "Vulkan0" not in log:
                    self.assertIn("fell back", reason)

        experts = full + "\nCPU model buffer size = 64 MiB"
        for kv, reason in [("\nCPU KV buffer size = 16 MiB", "KV cache went to CPU instead of Vulkan0"),
                           ("", "no KV buffer on Vulkan0")]:
            ok, why, _ = m.check_offload(experts + kv, "vulkan", "Vulkan0", "experts-in-ram")
            self.assertFalse(ok)
            self.assertIn(reason, why)

    def test_cuda_index_mapping(self):
        for visible, index, expected in [(None, 1, 1), ("1", 0, 1), ("2,0", 0, 2),
                                         ("2,0", 1, 0), (GPU_ID + "," + GPU_ID, 0, None)]:
            env = {} if visible is None else {"CUDA_VISIBLE_DEVICES": visible}
            actual, why = m.cuda_smi_index(index, env)
            self.assertEqual(actual, expected, (visible, index))
            if expected is None:
                self.assertIn("UUID", why)


def event(delta=None, **more):
    if delta is not None:
        more["choices"] = [{"delta": delta}]
    return ("data: " + json.dumps(more, ensure_ascii=False) + "\r\n\r\n").encode()

class Streams(Case):
    def test_framing(self):
        parser = m.SSEParser()
        data = ": heartbeat\r\ndata: café\r\ndata: two\r\n\r\ndata: last".encode()
        events = [e for i in range(len(data)) for e in parser.feed(data[i:i+1])]
        self.assertEqual(events + parser.close(), ["café\ntwo", "last"])

    def test_first_visible_event(self):
        events = [event({"role": "assistant"}), event({"content": "\n  "}),
                  event({"reasoning_content": "one "}), event({"reasoning_content": "two"}),
                  event({"content": "<think>hidden"}), event({"content": "</think> "}),
                  event({"content": "café"}, timings={"n": 1}),
                  event({"content": "!"}, timings={"n": 2}, usage={"tokens": 8}), b"data: [DONE]"]
        # Tie the clock to the event being delivered. A counter alone would say
        # 'first call' even if the parser started timing on the role-only delta.
        ticks = itertools.count()
        def clock():
            return now + next(ticks) / 1000
        def chunks():
            nonlocal now
            for now, packet in enumerate(events, 101):
                for i in range(len(packet)):
                    yield packet[i:i+1]
        now = 100
        result = m.scan_stream(chunks(), 100, clock)
        self.assertEqual(math.floor(result["first_visible"]), 7)
        self.assertEqual(result["content"], "\n  <think>hidden</think> café!")
        self.assertEqual(result["reasoning"], "one two")
        self.assertEqual(result["timings"], {"n": 2})
        self.assertEqual(result["usage"], {"tokens": 8})
        self.assertTrue(result["done"])

    def test_hidden(self):
        for content, visible in [("\n  ", False), ("  <think>unclosed", False),
                                 ("<think>x</think> ", False), ("<think>x</think>y", True)]:
            self.assertEqual(m.visible_content(content), visible, content)
        chunks = [event({"reasoning_content": "thinking"}), event({"content": "<think>x"})]
        result = m.scan_stream(chunks, 0, lambda: 5)
        self.assertIsNone(result["first_visible"])
        self.assertFalse(result["done"])

    def test_think_tag_across_content_deltas(self):
        chunks = [event({"content": "<thi"}), event({"content": "nk>private reasoning"})]
        self.assertIsNone(m.scan_stream(chunks, 0, lambda: 5)["first_visible"])

    def test_errors(self):
        for data in (event(error={"message": "fixture message"}), b"data: not json\n\n"):
            with self.subTest(data=data), self.assertRaises(m.BenchError):
                m.scan_stream([data], 0, lambda: 1)

    def test_counts_props_and_thinking(self):
        good = dict(cache_n=0, prompt_n=512, predicted_n=128)
        for n in (510, 512, 514):
            self.assertEqual(m.check_counts(good, n, 128), [])
        for bad in (None, {**good, "cache_n": 1}, {**good, "prompt_n": 509},
                    {**good, "predicted_n": 127}):
            self.assertTrue(m.check_counts(bad, 512, 128), bad)
        self.assertIn("unknown", " ".join(m.check_counts(good, None, 128)).lower())
        for ctx in ({"n_ctx": 8192}, {"default_generation_settings": {"n_ctx": 8192}}):
            self.assertEqual(m.check_props({**ctx, "total_slots": 1}), [])
            self.assertTrue(m.check_props({**ctx, "total_slots": 2}))
        self.assertTrue(m.check_props({"n_ctx": 4096, "total_slots": 1}))
        clean = {"content": "blue", "reasoning": ""}
        on = {**clean, "reasoning": "consider"}
        self.assertEqual(m.thinking_verdict(clean, on, clean)[0], "pass")
        self.assertEqual(m.thinking_verdict(clean, clean, clean)[0], "inconclusive")
        for leak in (on, {**clean, "content": "<think>hmm</think>blue"}):
            self.assertEqual(m.thinking_verdict(leak, on, clean)[0], "fail")
            self.assertEqual(m.thinking_verdict(clean, on, leak)[0], "fail")


class Sampling(Case):
    def setUp(self):
        super().setUp()
        self.root = m.Root(self.dir)

    def test_proc_parsers(self):
        self.assertEqual(m.parse_meminfo("MemAvailable: 100 kB\nHugePages_Total: 2"),
                         {"MemAvailable": 102400, "HugePages_Total": 2})
        self.assertEqual(m.parse_vmstat("pswpin 7\npswpout 20"), {"pswpin": 7, "pswpout": 20})
        pressure = m.parse_psi("some avg10=1.25 total=34\nfull avg10=0.50 total=9")
        self.assertEqual(pressure, {"some": {"avg10": 1.25, "total": 34},
                                    "full": {"avg10": 0.5, "total": 9}})
        for row in pressure.values():
            self.assertIsInstance(row["total"], int)
            self.assertIsInstance(row["avg10"], float)
        status = "VmRSS:  30 kB\nVmHWM:  42 kB"
        self.assertEqual(m.parse_status_kb(status, "VmHWM"), 42*1024)
        self.assertIsNone(m.parse_status_kb("VmRSS: 30 kB", "VmHWM"))
        self.assertEqual(m.physical_cores(CPUINFO), 2)
        self.assertEqual(m.cpu_flags(CPUINFO), {"sse", "avx2"})
        self.assertEqual(m.cpu_model(CPUINFO), "Test CPU")

    def test_cards_and_telemetry(self):
        vk, cu = m.parse_list_devices(DEVICE_TEXT)
        gpus = m.parse_nvidia_gpus(NVIDIA)
        def card(name, vendor, total=None):
            path = self.dir / "sys/class/drm" / name / "device"
            write(path, "vendor", vendor)
            if total is not None:
                write(path, "mem_info_vram_total", total)
            return path
        dev = card("card0", "0x1002", 4096 * 2**20)
        card("card1", "0x10de", 8192 * 2**20)
        card("card2", "0x1002")
        card("card0-eDP-1", "0x1002", 10)
        cards = m.amd_cards(self.root)
        self.assertEqual(cards, ["card0"])
        write(dev, "mem_info_vram_used", 1234)
        write(dev, "mem_info_gtt_used", "unavailable")
        mem = m.read_amdgpu_mem(self.root, "card0")
        self.assertEqual(mem, dict(vram_used=1234, vram_total=4096 * 2**20,
                                   gtt_used=None, gtt_total=None))
        write(dev, "mem_info_gtt_used", 333)
        write(dev, "mem_info_gtt_total", 999)
        self.assertEqual(m.read_amdgpu_mem(self.root, "card0"), {**mem, "gtt_used": 333,
                                                                 "gtt_total": 999})
        self.assertEqual(m.parse_pp_dpm("0: 200Mhz\n1: 2200Mhz *\n"), 2200)
        self.assertEqual(m.telemetry_for(cu, cards, self.root, gpus, env={}), ("nvidia", 0))
        self.assertEqual(m.telemetry_for(vk, cards, self.root, gpus), ("amdgpu", "card0"))
        card("card3", "0x1002", 7500 * 2**20)
        cards = m.amd_cards(self.root)
        self.assertCountEqual(cards, ["card0", "card3"])
        self.assertEqual(m.telemetry_for(vk, cards, self.root, gpus), ("amdgpu", "card3"))
        for mib in (7100, 8192):  # no match, then two matches
            card("card3", "0x1002", mib * 2**20)
            if mib == 8192:
                card("card0", "0x1002", mib * 2**20)
            kind, reason = m.telemetry_for(vk, cards, self.root, gpus)
            self.assertIsNone(kind)
            self.assertTrue(reason)

    def test_nvidia(self):
        rows = m.parse_nvidia_gpus("broken\n" + NVIDIA + "\n" + NVIDIA.replace("0,", "bad,", 1))
        self.assertEqual(rows, [{"index": 0, "name": "NVIDIA Example", "driver_version": "570.86.15",
                                 "memory.total": 8192, "memory.used": 5200, "memory.free": 2992,
                                 "temperature.gpu": None, "clocks.sm": None}])
        self.assertEqual(m.parse_nvidia_apps("4242, 5000\n99, 200\n4242, 10\n"),
                         {4242: 5010, 99: 200})
        for version, want in [("570.86.15", True), ("565.57.01", False), ("", False),
                              ("570.26", True)]:
            self.assertEqual(m.driver_meets(version), want, version)

    def test_temperatures_and_power(self):
        sensors = [("coretemp", "Package id 0", 38.5), ("zenpower", "Tdie", 40.25),
                   ("k10temp", "Tctl", 42.0), ("amdgpu", "edge", 52.75)]
        for i, (chip, label, degrees) in enumerate(sensors):
            path = self.dir / f"sys/class/hwmon/hwmon{i}"
            write(path, "name", chip)
            write(path, "temp2_input", int(degrees * 1000))
            write(path, "temp2_label", label)
            temps = m.read_temps(self.root)
            self.assertCountEqual(temps, sensors[:i+1])
            self.assertEqual(m.cpu_temp(temps), sensors[min(i, 2)][2])
        self.assertEqual(m.gpu_temp(temps), 52.75)
        supplies = self.dir / "sys/class/power_supply"
        self.assertEqual(m.power_source(self.root), "desktop")
        supplies.mkdir()
        self.assertEqual(m.power_source(self.root), "desktop")
        write(supplies, "mouse/type", "Battery")
        write(supplies, "mouse/scope", "Device")
        self.assertNotEqual(m.power_source(self.root), "battery")
        write(supplies, "BAT0/type", "Battery")
        write(supplies, "BAT0/scope", "System")
        for kind in ("Mains", "USB"):
            write(supplies, "AC/type", kind)
            for online, expected in [(1, "ac"), (0, "battery")]:
                write(supplies, "AC/online", online)
                self.assertEqual(m.power_source(self.root), expected)

    def test_samples(self):
        sampler = m.Sampler(self.root)
        sampler.pid = 4242
        write(self.dir, "proc/4242/status", "VmRSS: 12 kB\nVmHWM: 137 kB")
        self.assertEqual(sampler.sample_once()["vmhwm"], 137 * 1024)
        # Exercise both nvidia-smi query shapes against the fake executable.
        bench = m.Bench(m.parse_args(["--root", str(self.dir), "--cache", str(CACHE),
                                      "--out", str(OUT)]))
        with patch.dict(os.environ, PATH=str(BIN)):
            nv = m.Sampler(self.root, telemetry=("nvidia", 0), nvidia_smi=bench.nvidia_smi)
            nv.pid = sampler.pid
            sample = nv.sample_once()
        self.assertEqual((sample["nv_free_mib"], sample["nv_used_mib"], sample["nv_server_mib"]),
                         (2992, 5200, 5010))
        first = dict(mem_available=700, pswpin=5, pswpout=20, psi_some_total=50,
                     psi_full_total=30, vmhwm=12, vram_used=41, vram_total=100,
                     nv_free_mib=70, nv_used_mib=30, nv_server_mib=21, power="ac")
        last = dict(mem_available=400, pswpin=7, pswpout=26, psi_some_total=68,
                    psi_full_total=33, vmhwm=32, vram_used=75, vram_total=100,
                    nv_free_mib=50, nv_used_mib=50, nv_server_mib=32, power="battery")
        summary = m.summarize_samples([first, {**first, "vmhwm": 42}, last, last])
        expected = dict(mem_available_min=400, swap_in_pages=2, swap_out_pages=6,
                        psi_some_us=18, psi_full_us=3, server_vmhwm=42, vram_free_min=25,
                        nv_free_min_mib=50, nv_others_mib=18, power_sources=["ac", "battery"])
        self.assertEqual({k: summary[k] for k in expected}, expected)


class Statistics(Case):
    def test_statistics_and_passes(self):
        self.assertIsNone(m.p95_nearest_rank([]))
        self.assertEqual(m.p95_nearest_rank([9, 2, 7, None, 1, 5]), 9)
        self.assertEqual(m.p95_nearest_rank([None, *range(20, 0, -1), None]), 19)
        self.assertEqual(m.median_spread([10, 12, 14]),
                         {"median": 12, "min": 10, "max": 14, "spread": 1/3})
        for trials, first, last in [(20, 10, 10), (5, 3, 2)]:
            self.assertEqual(m.plan_passes(["vulkan", "cpu"], trials),
                             [("vulkan", first), ("cpu", first), ("cpu", last), ("vulkan", last)])
        self.assertEqual(m.plan_passes(["cpu"], 5), [("cpu", 5)])

    def test_configuration_gate_prerequisites(self):
        bench = m.Bench(m.parse_args(["--qualify"]))
        bench.trials = 1
        trials = [{"state": "ok", "prompt": n, "first_content_s": 0.1, "gen_tok_s": 100}
                  for n in (512, 2048)]
        good = {"config": "control", "backend": "cuda", "state": "valid",
                "resident": trials, "unloaded": trials, "thinking": {"state": "pass"},
                "memory": {"mem_available_min": 10 * m.GiB, "nv_free_min_mib": 4096},
                "full_context": [{"state": "ok", "memory_samples": 2}]}
        latency = {f"first_content_{n}_{state}" for n in (512, 2048) for state in
                   ("resident", "unloaded")}
        speed = latency | {"generation_speed"}
        memory = {"mem_available_floor", "vram_reserve"}
        for change, gates, state, reason in [
                ({"thinking": {"state": "fail"}}, speed, "fail", "thinking"),
                ({"full_context": good["full_context"] + [{"state": "invalid", "memory_samples": 2}]},
                 memory, "unmeasured", "near-full-context"),
                ({"cooling": [{"state": "ok"}, {"state": "timeout"}]},
                 speed, "inconclusive", "cooling timed out")]:
            with self.subTest(change=change):
                bench.report["results"] = [good, {**good, **change, "config": "affected"}]
                measured = [g for g in bench.gates([], 15) if g.get("config")]
                self.assertEqual(len(measured), 2 * len(speed | memory))
                for gate in measured:
                    if gate["config"] == "affected" and gate["gate"] in gates:
                        self.assertEqual(gate["state"], state, gate)
                        self.assertIn(reason, gate["reason"])
                    else:
                        self.assertEqual(gate["state"], "pass", gate)

    def test_gates(self):
        options = dict(stat="p95", higher_is_better=False, mode="qualify",
                       unmeasured_reason="fixture unavailable")
        for values in ([], [None, float("nan")]):
            self.assertEqual(m.evaluate_gate(values, 2, **options),
                             dict(state="unmeasured", value=None, median=None, n=0,
                                  reason="fixture unavailable"))
        slow_tail = [3, 3] + [1]*18
        for values, opts, state, value, median, n in [
                ([1, None, 3, float("nan"), 1], {"stat": "median"}, "pass", 1, 1, 3),
                ([2], {}, "fail", 2, 2, 1),
                ([2, 3], {"stat": "min", "higher_is_better": True}, "pass", 2, 2.5, 2),
                ([1], {"mode": "screen"}, "inconclusive", 1, 1, 1),
                ([3], {"mode": "screen"}, "fail", 3, 3, 1),
                ([1], {"caps": ["diagnostic"]}, "inconclusive", 1, 1, 1),
                ([1, None], {"expected_n": 2}, "inconclusive", 1, 1, 1),
                ([3]+[1]*19, {"expected_n": 20}, "pass", 1, 1, 20),
                (slow_tail, {}, "fail", 3, 1, 20),
                (slow_tail, {"mode": "screen"}, "inconclusive", 3, 1, 20),
                (slow_tail, {"caps": ["diagnostic"]}, "inconclusive", 3, 1, 20),
                ([3]*20, {"caps": ["diagnostic"]}, "fail", 3, 3, 20)]:
            with self.subTest(values=values, opts=opts):
                g = m.evaluate_gate(values, 2, **{**options, **opts})
                self.assertEqual((g["state"], g["value"], g["median"], g["n"]),
                                 (state, value, median, n))
                self.assertIsInstance(g["reason"], str)
                if state == "inconclusive":
                    self.assertTrue(g["reason"])


def check_archive(test, archive, source, top):
    names = ["results.json", "summary.md"]
    members = [f"{top}/{n}" for n in names]
    test.assertFalse(archive.read_bytes()[3] & 0x08, "gzip FNAME leaks the filename")
    with tarfile.open(archive, "r:gz") as tar:
        test.assertCountEqual(tar.getnames(), members)
        for entry in tar:
            test.assertTrue(entry.isfile(), entry.name)
            test.assertEqual((entry.uid, entry.gid, entry.uname, entry.gname, entry.mode),
                             (0, 0, "", "", 0o644), entry.name)
            test.assertEqual(tar.extractfile(entry).read(), (source / Path(entry.name).name).read_bytes())
    test.assertCountEqual([e["name"] for e in m.list_archive(archive)], members)

class Reports(Case):
    def test_path_containing_user(self):
        report = m.filter_report({"system": {"plasma": "plasmashell 6.3.5 /home/zzsentineluser/x"}},
                                 secret_words=["zzsentineluser"])
        self.assertIn("6.3.5", report["system"]["plasma"])
        self.assertNotIn("/home/", report["system"]["plasma"])

    def test_clean(self):
        safe = "N/A tok/s 20/33 layers v6.3.5"
        secrets = ["zzsentinel", "/opt/models/private", "~/cache/models", GPU_ID, GPU_ID[4:],
                   "abcdef"*4, "a@example.test", "0000:01:00.0"]
        for private in secrets:
            with self.subTest(private=private):
                cleaned = m.clean_text(f"{safe} {private}", ["zzsentinel"])
                self.assertIn(safe, cleaned)
                self.assertNotIn(private, cleaned)
                if private.startswith(("/", "~")):
                    self.assertNotIn("models", cleaned)
        self.assertLessEqual(len(m.clean_text("Z"*301, [])), 300)

    def test_filtered_report_summary(self):
        secret = "zzsentinel"
        sha = "ab"*32
        raw = {"hostname": secret, "script": {"sha256": sha, "pins_sha256": sha.upper(),
                                              "tasks_sha256": sha[:-1]},
               "system": {"serial": secret, "mem_total": float("nan"), "physical_cores": True,
                          "cpu": "Test " + secret, "screens": ["screen " + secret]},
               "devices": [{"description": "AMD " + secret, "uuid": GPU_ID, "total_mib": 8192}],
               "gates": [{"state": s, "reason": "note " + secret} for s in
                         ("pass", "fail", "inconclusive", "unmeasured", "unknown")]}
        report = m.filter_report(raw, secret_words=[secret])
        self.assertEqual(set(report), {"script", "system", "devices", "gates"})
        self.assertEqual(report["script"], {"sha256": sha})
        self.assertEqual(set(report["system"]), {"cpu", "screens"})
        self.assertEqual(set(report["devices"][0]), {"description", "total_mib"})
        self.assertEqual(report["devices"][0]["total_mib"], 8192)
        self.assertEqual([g.get("state") for g in report["gates"]],
                         ["pass", "fail", "inconclusive", "unmeasured", None])
        self.assertNotIn(secret, json.dumps(report))
        summary = m.build_summary(report)
        self.assertNotIn(secret, summary)
        self.assertIn(report["system"]["cpu"], summary)
        self.assertRegex(summary.rstrip().splitlines()[-1], r"hardware.*identify a machine")

    def test_privacy_in_finished_archive(self):
        # Use a hostname which is also an allowlisted buffer key so the secret
        # check, not just the buffer-name pattern, has to remove it.
        host = "Vulkan7"
        private_path = "/mnt/Team Files/Acquisition Q4"
        detail = "upstream server returned a confidential diagnostic"
        bench = m.Bench(m.parse_args([]))
        bench.out, bench.raw = str(self.dir), str(self.dir / "raw")
        Path(bench.raw).mkdir()
        bench.sampler = m.Sampler(bench.root)
        bench.trials = 1
        bench.secrets = [host]
        bench.report.update(
            run={"error": "failed to read " + private_path, "error_code": "server_http",
                 "error_detail": detail},
            system={"cpu": "Example preVULKAN7post SN X9T", "plasma": "Plasma 6.3.5-preVulkan7"},
            results=[{"config": "sample", "backend": "cpu", "state": "error", "reason": "request failed",
                      "offload": {"buffers": {host: 32, "CPU": 64}}}])
        with contextlib.redirect_stdout(io.StringIO()):
            bench.finish([], {"gen_min": 15}, time.monotonic())
        archive = self.dir / (self.dir.name + ".tar.gz")
        with tarfile.open(archive, "r:gz") as tar:
            def member(name):
                return tar.extractfile(f"{self.dir.name}/{name}").read().decode()
            results, summary = member("results.json"), member("summary.md")
        for payload in (results, summary):
            for secret in (host, "/mnt/", "Team", "Files", "Acquisition", "Q4", "X9T", detail):
                self.assertNotIn(secret.lower(), payload.lower())
            self.assertIn("failed to read [path]", payload)
            self.assertIn("Example", payload)
            self.assertIn("6.3.5", payload)
        clean = json.loads(results)
        self.assertEqual(clean["system"], {"cpu": "Example", "plasma": "6.3.5"})
        self.assertEqual(clean["results"][0]["offload"]["buffers"], {"CPU": 64})
        self.assertEqual(clean["run"]["error_code"], "server_http")

    def test_archive_and_personal_words(self):
        for name in ("results.json", "summary.md", "raw.log"):
            write(self.dir, name, "contents of " + name)
        archive = self.dir / "private-name.tar.gz"
        m.make_archive(self.dir, ["results.json", "summary.md"], archive, 123, top="run")
        check_archive(self, archive, self.dir, "run")
        for user, home in [("zzsentinel", "/home/zzhome"), ("root", "/")]:
            words = m.personal_words(env={"USER": user, "LOGNAME": user}, home=home)
            if user != "root":
                self.assertIn(user, words)
                self.assertIn(home, words)
            self.assertTrue({"/", "root"}.isdisjoint(words))


class Quality(Case):
    def test_tasks(self):
        tasks = json.loads((TOOLS / "ai-bench/tasks.json").read_text())["tasks"]
        # Independent answers: don't derive a passing answer from the rubric under test.
        answers = {
            "tags-invoice": "invoice, plumbing", "tags-recipe": "lentils, soup",
            "tags-trip": "train, hotel", "tags-meeting": "minutes, design",
            "summary-lease": "Pereira rents for one year at 950 a month. The deposit is 1900. "
                             "After six months either side can give 2 months of notice.",
            "summary-incident": "Kestrel ran out of space. Nothing was lost. Odile owns the "
                                "85 percent disk alert.",
            "summary-letter": "You were accepted to pottery. Classes run for 10 weeks from "
                              "7 January at 19:00. Pay 180 by 20 December.",
            "launcher-open-app": '{"intent":"OPEN_APP","args":{"app":"MARKNOTE"}}',
            "launcher-find-files": '{"intent":"find_files","args":{"type":"PDF","folder":"DOWNLOADS",'
                                   '"modified":"last_week"}}',
            "launcher-dark-mode": '{"intent":"set_setting","args":{"setting":"color_scheme",'
                                  '"value":"DARK"}}',
            "launcher-timer": '{"intent":"set_timer","args":{"minutes":25}}',
        }
        self.assertCountEqual([t["id"] for t in tasks], list(answers))
        for task in tasks:
            with self.subTest(task=task["id"]):
                self.assertTrue({"kind", "input", "rule", "rubric"} <= task.keys())
                good = answers[task["id"]]
                rubric = task["rubric"]
                self.assertTrue(m.auto_check(task, good)["ok"])
                if task["kind"] == "tags":
                    bad = [good.split(",")[0], good + ", " + rubric["forbidden"][0]]
                elif task["kind"] == "summary":
                    bad = [good + " filler"*rubric["max_words"]]
                    for fact in rubric["facts"]:
                        missing = good
                        for phrase in sorted(fact, key=len, reverse=True):
                            missing = re.sub(re.escape(phrase), "", missing, flags=re.I)
                        bad.append(missing)
                else:
                    bad = ["no JSON", '{"intent":"other","args":{}}',
                           json.dumps({**json.loads(good), "args": {"wrong": 1}}),
                           json.dumps({**json.loads(good), "intent": "other"})]
                for output in bad:
                    self.assertFalse(m.auto_check(task, output)["ok"], output)
        with self.assertRaises(ValueError):
            m.auto_check({"kind": "other", "rubric": {}}, "")

    def test_first_launcher_object(self):
        task = {"kind": "launcher", "rubric": {"intent": "open_app", "args": {"app": "notes"}}}
        right = '{"intent":"OPEN_APP","args":{"app":"NOTES"}}'
        wrong = '{"intent":"other","args":{}}'
        self.assertFalse(m.auto_check(task, wrong + "\n" + right)["ok"])
        self.assertTrue(m.auto_check(task, right + "\n" + wrong)["ok"])

    def test_text_and_pages(self):
        for n in (0, 1, 53):
            a = m.synthetic_text(n, seed=17)
            self.assertEqual(len(a.split()), n)
            self.assertEqual(a, m.synthetic_text(n, seed=17))
        self.assertNotEqual(m.synthetic_text(53, seed=17), m.synthetic_text(53, seed=22))
        pages = TOOLS / "ai-bench/pages"
        self.assertCountEqual([p.name for p in pages.glob("*.html")],
                              [f"page{i:02}.html" for i in range(1, 11)])
        for p in pages.glob("*.html"):
            with self.subTest(page=p.name):
                html = p.read_text()
                self.assertNotRegex(html, r"(?i)https?://|//(?:[a-z0-9-]|\[)")
                self.assertRegex(html, r"""fetch\(\s*["']/loaded\?p=""" + p.stem[-2:] + r"""["']""")


class Registry(Case):
    def setUp(self):
        super().setUp()
        self.reg = m.Registry()
        self.addCleanup(self.reg.stop_all)
        self.sleeper = [sys.executable, "-I", "-c", "import time; time.sleep(30)"]

    def test_run_reaps_group(self):
        # In Linux containers PID 1 need not reap orphans. Adopt this helper
        # so the test can reap it, but only after run() itself has killed it.
        linux = sys.platform.startswith("linux")
        if linux:
            import ctypes
            libc = ctypes.CDLL(None, use_errno=True)
            old = ctypes.c_int()
            self.assertEqual(libc.prctl(37, ctypes.byref(old), 0, 0, 0), 0)  # GET_CHILD_SUBREAPER
            self.assertEqual(libc.prctl(36, 1, 0, 0, 0), 0)                 # SET_CHILD_SUBREAPER
            self.addCleanup(libc.prctl, 36, old.value, 0, 0, 0)

        # The leader reports the forked helper and exits. The helper stays
        # alive until killed (or the fallback removes its sentinel).
        sentinel = write(self.dir, "running", "hold")
        leader = """import os, sys, time
pid = os.fork()
if pid:
    print(pid, flush=True)
    os._exit(0)
os.close(1)
os.close(2)
while os.path.exists(sys.argv[1]):
    time.sleep(0.05)
"""
        pid = None
        try:
            rc, output = self.reg.run([sys.executable, "-I", "-c", leader, str(sentinel)], timeout=5)
            self.assertEqual(rc, 0, output)
            pid = int(output.strip())
            end = time.monotonic() + 3
            while time.monotonic() < end:
                if linux:
                    got, status = os.waitpid(pid, os.WNOHANG)
                    if got:
                        self.assertTrue(os.WIFSIGNALED(status))
                        break
                else:
                    try:
                        os.kill(pid, 0)
                    except ProcessLookupError:
                        break
                time.sleep(0.02)
            with self.assertRaises(ProcessLookupError, msg="helper survived run()"):
                os.kill(pid, 0)
        finally:
            sentinel.unlink()
            if linux and pid is not None:
                with contextlib.suppress(ChildProcessError):
                    os.waitpid(pid, 0)

    @unittest.skipUnless(sys.platform.startswith("linux"), "SigBlk is Linux-specific")
    def test_spawn_unblocks_stop_signals(self):
        old = signal.pthread_sigmask(signal.SIG_BLOCK, m.STOP_SIGNALS)
        try:
            proc = self.reg.spawn(self.sleeper)
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, old)
        status = Path(f"/proc/{proc.pid}/status").read_text()
        mask = int(re.search(r"^SigBlk:\s*([0-9a-f]+)$", status, re.M)[1], 16)
        for sig in m.STOP_SIGNALS:
            self.assertFalse(mask & (1 << (sig - 1)), sig)

    def test_spawn_after_stop(self):
        self.reg.stop_all()
        children = []
        popen = subprocess.Popen
        def capture(*args, **kw):
            proc = popen(*args, **kw)
            children.append(proc)
            return proc
        try:
            with patch.object(subprocess, "Popen", side_effect=capture), self.assertRaises(m.BenchError):
                self.reg.spawn(self.sleeper)
            proc, = children
            self.assertIsNotNone(proc.poll())
            self.assertLess(proc.returncode, 0)
        finally:
            for proc in children:
                if proc.poll() is None:
                    proc.kill()
                    proc.wait()


class Commands(Case):
    def setUp(self):
        super().setUp()
        shutil.rmtree(CACHE, ignore_errors=True)
        shutil.rmtree(OUT, ignore_errors=True)

    def test_help(self):
        result = run_cli("--help")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertFalse(CACHE.exists())

    def test_detector_tiers(self):
        args = m.parse_args(["--root", str(ROOT), "--backend", "cpu", "--first-use"])
        for word, tier in [("off", "basic"), ("basic", "basic"), ("standard", "standard"),
                           ("performance", "performance"), ("plus", "plus")]:
            with self.subTest(word=word), patch.dict(os.environ, PATH=str(BIN), BENCH_TIER=word):
                bench = m.Bench(args)
                bench.cache = self.dir
                with contextlib.redirect_stdout(io.StringIO()), self.assertRaisesRegex(
                        m.BenchError, "doesn't download"):
                    bench.execute()
                run = bench.report["run"]
                self.assertEqual(run["tier"], tier)
                self.assertIn("vesper-ai-tier said " + word, run["tier_source"])

    def test_detector_missing_or_failing(self):
        # A bench that only decides: nothing is downloaded or measured.
        bench = argparse.Namespace(args=argparse.Namespace(tier=None))
        for answer, tier, said in [((0, "off: yes\nrecommended: plus\n"), "plus", "said plus"),
                                   ((0, "low\n"), "basic", "gave no tier"), ((0, "recommended: huge\n"), "basic", "gave no tier"),
                                   ((1, "recommended: plus\n"), "basic", "gave no tier"), ((0, None), "basic", "gave no tier")]:
            with self.subTest(answer=answer), patch.dict(os.environ, PATH=str(BIN)):
                bench.reg = argparse.Namespace(run=lambda *a, **k: answer)
                got, source = m.Bench.resolve_tier(bench)
                self.assertEqual(got, tier)
                self.assertIn(said, source)
        with patch.dict(os.environ, PATH=str(self.dir)):
            self.assertEqual(m.Bench.resolve_tier(bench)[0], "basic")

    def test_clean(self):
        sibling = write(CACHE.parent, "keep", "sibling")
        write(CACHE, "remove", "cache")
        result = run_cli("--clean")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertFalse(CACHE.exists())
        self.assertEqual(sibling.read_text(), "sibling\n")
        elsewhere = TMP / "elsewhere"
        keep = write(elsewhere, "keep", "untouched")
        result = run_cli("--clean", cache=elsewhere)
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertEqual(keep.read_text(), "untouched\n")
        self.assertEqual(sibling.read_text(), "sibling\n")

    def test_lock(self):
        keep = write(CACHE, "keep", "locked")
        path = CACHE.parent / "vesper-ai-bench.lock"
        self.assertEqual(Path(m.lock_path(CACHE)), path)
        path.write_bytes(b"existing contents")
        with path.open("rb+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            for args in [("--clean",), ("--root", ROOT, "--yes", "--no-browser")]:
                with self.subTest(args=args):
                    result = run_cli(*args)
                    self.assertEqual(result.returncode, 2, result.stdout)
                    self.assertIn("another ai-bench run", result.stdout)
                    self.assertEqual(keep.read_text(), "locked\n")

        with m.lock_cache(CACHE):
            self.assertEqual(path.read_bytes(), b"existing contents")
        path.unlink()
        path.symlink_to(keep)
        self.addCleanup(path.unlink)
        result = run_cli("--root", ROOT, "--yes", "--no-browser")
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn("lock file", result.stdout)
        self.assertTrue(path.is_symlink())
        self.assertEqual(keep.read_text(), "locked\n")

    def test_clean_holds_lock_during_removal(self):
        write(CACHE, "remove", "cache")
        remove = shutil.rmtree
        def while_locked(path):
            self.assertEqual(Path(path), CACHE)
            remove(path)
            with open(m.lock_path(CACHE), "rb+") as f:
                with self.assertRaises(BlockingIOError):
                    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with patch.object(shutil, "rmtree", side_effect=while_locked) as rmtree:
            self.assertEqual(m.main(["--cache", str(CACHE), "--clean"]), 0)
            rmtree.assert_called_once()

    def test_clean_refuses_root(self):
        keep = write(CACHE, "keep", "cache")
        with patch.object(os, "geteuid", return_value=0), contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(m.main(["--cache", str(CACHE), "--clean"]), 2)
        self.assertIn("refusing to run as root", err.getvalue())
        self.assertTrue(keep.is_file())

    @unittest.skipIf((platform.system(), platform.machine()) == ("Linux", "x86_64"),
                     "host supports native benchmark runs")
    def test_unsupported_platform(self):
        result = run_cli("--yes", "--no-browser")
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn("Linux x86_64 only", result.stdout)

    def test_first_use(self):
        result = run_cli("--first-use", "--root", ROOT, "--no-browser", "--yes")
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn("doesn't download", result.stdout)
        self.assertEqual(list(OUT.glob("*")), [])


class Integration(Case):
    def setUp(self):
        super().setUp()
        self.before = set(OUT.glob("ai-bench-*"))
        self.env = {**ENV, "BENCH_STATE": str(self.dir)}

    def command(self, backend, trials):
        args = ["--root", ROOT, "--llama-dir", LLAMA, "--backend", backend,
                "--trials", trials, "--embed-chunks", 8, "--yes", "--brave", brave,
                "--start-timeout", 8, "--request-timeout", 8]
        for key in MODELS_ALL:
            args.extend(["--model-file", f"{key}={MODEL}"])
        return cli(*args)

    def records(self):
        # Request and argv history is never used to choose a cleanup target.
        return [json.loads(p.read_text()) for pattern in ("server-*.json", "list-*.json")
                for p in self.dir.glob(pattern)]

    def output(self):
        paths = set(OUT.glob("ai-bench-*")) - self.before
        self.assertEqual(len(paths), 1, paths)
        folder = paths.pop()
        self.assertRegex(folder.name, r"^ai-bench-\d{4}-\d{2}-\d{2}(-\d+)?$")
        return folder, json.loads((folder / "results.json").read_text())

    def start(self, backend, trials, scenario):
        self.env["BENCH_SCENARIO"] = scenario
        self.log = self.dir / "cli.log"
        with self.log.open("w") as log:
            proc = subprocess.Popen(self.command(backend, trials), env=self.env,
                                    stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT)
        self.addCleanup(self.cleanup_processes, proc)
        return proc

    @staticmethod
    def alive(pid):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False
        return True

    def cleanup_processes(self, proc):
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(5)
        for path in self.dir.glob("*.live"):
            try:
                record = json.loads(path.read_text())
            except FileNotFoundError:  # a surviving fixture reaped its child
                continue
            pid = record["pid"]
            if record["identity"] and identity(pid) == record["identity"]:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            path.unlink(missing_ok=True)

    def startup_logs(self):
        logs = [self.log.read_text()]
        for folder in set(OUT.glob("ai-bench-*")) - self.before:
            for name in ("pages.log", "brave.log"):
                path = folder / "raw" / name
                if path.exists():
                    logs.append(path.read_text())
        return "\n".join(logs)

    def assert_browser_stopped(self):
        # Called after the benchmark exits and before unittest runs cleanup_processes.
        browser_file = self.dir / "browser.json"
        if not browser_file.exists():
            self.fail("fake browser did not finish loading its pages\n" + self.startup_logs())
        browser = json.loads(browser_file.read_text())
        profile = Path(browser["profile"])
        self.assertEqual(profile.parent.resolve(), TMP)
        self.assertFalse(profile.exists(), "temporary profile survived")
        for kind in ("browser", "pages"):
            records = [p for p in self.dir.glob(kind + "-*") if p.suffix in (".live", ".exited")]
            self.assertEqual(len(records), 1, records)
            pid = json.loads(records[0].read_text())["pid"]
            if kind == "browser":
                self.assertEqual(pid, browser["pid"])
            self.assertFalse(self.alive(pid), f"{kind} survived benchmark exit")
        with self.assertRaises(ConnectionRefusedError):
            socket.create_connection(("127.0.0.1", browser["port"]), timeout=1).close()

    def completed(self, backend, scenario):
        proc = self.start(backend, 1, scenario)
        self.assertEqual(proc.wait(timeout=90), 0, self.log.read_text())
        self.assert_browser_stopped()
        folder, report = self.output()
        self.assertTrue((folder / "raw").is_dir())
        self.assertTrue((folder / "review-sheet.md").is_file())
        archive = folder / (folder.name + ".tar.gz")
        check_archive(self, archive, folder, folder.name)
        records = self.records()
        servers = [r for r in records if "--list-devices" not in r["argv"]]
        self.assertTrue(servers, "no fake servers executed")
        keys = []
        for server in servers:
            args = server["argv"]
            self.assertEqual(args[args.index("--port") + 1], "0")
            self.assertTrue(server["key"], "server started without LLAMA_API_KEY")
            keys.append(server["key"])
        argv = json.dumps([r["argv"] for r in records])
        for key in keys:
            self.assertFalse(key in argv, "API key in a recorded command line")
        self.assertIn("6.3.5", report["system"]["plasma"])
        forbidden = ["fixture failure opening", "fixture startup error", "zzsentinel", "/home/",
                     "GPU-12345678", str(TMP), *keys]
        # Check member headers and payloads together. Inspect every public file
        # for keys, including the local review sheet and any future artifacts.
        for p in folder.rglob("*"):
            if not p.is_file() or "raw" in p.relative_to(folder).parts:
                continue
            data = gzip.decompress(p.read_bytes()) if p == archive else p.read_bytes()
            with self.subTest(public_file=p.name):
                self.assertFalse(any(word.encode() in data for word in forbidden),
                                 f"private data in {p.name}")
        self.assertCountEqual([r["config"] for r in report["results"]], MODELS)
        self.assertEqual(report["run"]["tier"], "basic")
        self.assertIn("said basic", report["run"]["tier_source"])
        self.assertEqual(report["baseline"]["pages_loaded"], 10)
        self.assertEqual(report["baseline"]["browser"], "lost" if scenario == "lost" else "measured")
        self.assertTrue(report["run"]["caps"])
        self.assertTrue(report["gates"])
        self.assertNotIn("pass", [g["state"] for g in report["gates"]])
        self.assertEqual([g["state"] for g in report["gates"]
                          if g["gate"] == "compositor_missed_frames"], ["unmeasured"])
        self.assertTrue({"vision_files", "photo_tagger", "qwen4_lookup_table"} <=
                        {item["item"] for item in report["unmeasured"]})
        return report

    def test_cpu(self):
        report = self.completed("cpu", "normal")
        self.assertEqual(report["embedding"]["state"], "measured")
        self.assertEqual(report["embedding"]["chunks"], 8)
        for res in report["results"]:
            self.assertEqual(res["backend"], "cpu")
            self.assertEqual(res["state"], "valid", res.get("reason"))
            self.assertEqual(res["thinking"]["state"], "pass")
            self.assertEqual(res["desktop_load"], ["valid", "valid"])
            for kind, targets in (("resident", [512, 2048]), ("unloaded", [512, 2048]),
                                  ("full_context", [7900])):
                self.assertCountEqual([t["prompt"] for t in res[kind]], targets)
                for trial in res[kind]:
                    self.assertEqual(trial["state"], "ok", trial.get("problems"))
                    self.assertEqual(trial["prompt_tokens"], trial["prompt"])
                    self.assertEqual(trial["prompt_tokens"], trial["expected_prompt_tokens"])

    def test_gpu_fallback_and_private_error(self):
        report = self.completed("vulkan", "fallback")
        self.assertEqual([d["name"] for d in report["devices"]], ["Vulkan0"])
        self.assertIn("AMD", report["devices"][0]["description"])
        for res in report["results"]:
            self.assertEqual(res["device"], "Vulkan0")
            self.assertEqual(res["state"], "invalid")
            self.assertIn("fell back", res["reason"].lower())
            gates = [g for g in report["gates"] if g.get("config") == res["config"]]
            self.assertTrue(gates)
            self.assertTrue(all(g["state"] == "unmeasured" for g in gates))
        self.assertEqual(report["embedding"]["state"], "error")
        self.assertEqual(report["embedding"]["error_code"], "server_http")
        folder, _ = self.output()
        self.assertIn("fixture failure opening", (folder / "raw/full-report.json").read_text())

    def test_browser_cleanup_on_startup_error(self):
        report = self.completed("cpu", "startup-error")
        for result in report["results"]:
            self.assertEqual((result["state"], result["error_code"]), ("error", "server_start"))

    def test_lost_browser_and_off_target_prompt(self):
        report = self.completed("cpu", "lost")
        self.assertEqual(report["results"][0]["desktop_load"], ["valid", "invalid"])
        for res in report["results"]:
            self.assertIn("invalid", res["desktop_load"])
            trial, = res["full_context"]
            self.assertEqual(trial["state"], "invalid")
            self.assertEqual(trial["prompt_tokens"], trial["expected_prompt_tokens"])
            self.assertGreater(trial["prompt"] - trial["prompt_tokens"], m.PROMPT_TOLERANCE)
            self.assertIn("target", " ".join(trial["problems"]))
            speed, = [g for g in report["gates"] if g.get("config") == res["config"] and
                      g["gate"] == "generation_speed"]
            self.assertIn("browser load was lost", speed["reason"])

    def interrupt(self, sig, status):
        # Match a non-interactive shell's background SIGINT disposition.
        old = signal.signal(signal.SIGINT, signal.SIG_IGN)
        try:
            proc = self.start("cpu", 50, "interrupt")
        finally:
            signal.signal(signal.SIGINT, old)
        deadline = time.monotonic() + 30
        while not list(self.dir.glob("server-*.json")):
            if proc.poll() is not None or time.monotonic() >= deadline:
                self.fail("server did not publish its PID\n" + self.startup_logs())
            time.sleep(0.05)
        first = self.records()
        self.assertTrue(any(r.get("child") for r in first))
        proc.send_signal(sig)
        self.assertEqual(proc.wait(timeout=20), status, self.log.read_text())
        for record in self.records():
            for field in ("pid", "child"):
                if field in record:
                    self.assertFalse(self.alive(record[field]), f"{field} survived {sig.name}")
        self.assert_browser_stopped()
        _, report = self.output()
        self.assertIs(report["run"]["interrupted"], True)

    def test_sigint(self):
        self.interrupt(signal.SIGINT, 130)

    def test_sigterm(self):
        self.interrupt(signal.SIGTERM, 143)


unittest.main(verbosity=2)
PY
