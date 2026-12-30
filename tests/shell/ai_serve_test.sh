#!/bin/sh
# ai_serve_test.sh
#
# vesper-ai-serve with a stand-in for llama.cpp's server and made-up memory: when a model is loaded and
# unloaded, what an app is told when there is none, and that nothing is left running. Also what its
# systemd units have to say. Whether systemd really shuts it in is tried on Debian
# (tests/packages/vesper-ai.sh checks the units there).
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

# llama-server's stand-in. It answers with its own process id, and does what the request's path says.
cat >"$work/server" <<'PY'
#!/usr/bin/env python3
import json, os, socket, sys, threading, time
work = os.path.dirname(os.path.abspath(__file__))
if "--list-devices" in sys.argv:
    print(open(work + "/devices").read())
    sys.exit()
with open(work + "/started", "a") as log:
    log.write(json.dumps({"pid": os.getpid(), "args": sys.argv[1:], "env": [n for n in os.environ if "LLAMA" in n]}) + "\n")
mode = open(work + "/mode").read()
if mode == "broken":
    sys.exit(1)
here = socket.socket(socket.AF_UNIX)
here.bind(sys.argv[sys.argv.index("--host") + 1])
here.listen()
parent = os.getppid()


def end_with_the_test():
    while os.getppid() == parent:
        time.sleep(0.5)
    os._exit(1)


threading.Thread(target=end_with_the_test, daemon=True).start()


def serve(link):
    while request := link.recv(65536):
        path = request.split(b" ")[1]
        if path == b"/health":
            ready = mode != "slow" or os.path.exists(work + "/ready")
            link.sendall(b"HTTP/1.1 200 OK\r\n\r\n" if ready else b"HTTP/1.1 503 Loading\r\n\r\n")
            break
        if path == b"/think":
            open(work + "/thinking", "w").close()
            while not os.path.exists(work + "/thought"):
                time.sleep(0.01)
        link.sendall(b"HTTP/1.1 200 OK\r\n\r\n%d" % os.getpid())
    open(work + "/hung-up", "w").close()
    link.close()


while True:
    threading.Thread(target=serve, args=(here.accept()[0],), daemon=True).start()
PY
chmod 755 "$work/server"

WORK=$work python3 - <<'PY' || fail 'vesper-ai-serve'
import importlib.machinery, importlib.util, json, os, shutil, socket, sys, tempfile, threading, time, unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
work = Path(os.environ["WORK"])
loader = importlib.machinery.SourceFileLoader("tool", "src/vesper-ai/usr/libexec/vesper-ai-serve")
tool = importlib.util.module_from_spec(importlib.util.spec_from_loader("tool", loader))
loader.exec_module(tool)
GIB = tool.GIB
tool.SERVER = str(work / "server")


def until(what, seconds=10):
    end = time.monotonic() + seconds
    while not what():
        if time.monotonic() > end:
            raise AssertionError("it never happened")
        time.sleep(0.005)


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False


class Serve(unittest.TestCase):
    def setUp(self):
        for name in ("started", "thinking", "thought", "ready", "hung-up"):
            (work / name).unlink(missing_ok=True)
        (work / "mode").write_text("quick")
        (work / "devices").write_text("Available devices:\n  (none)")
        self.folder = Path(tempfile.mkdtemp(dir=work))
        self.free = 100 * GIB
        for target, value in (("available", lambda: self.free), ("card_free", lambda: 0)):
            patch = mock.patch.object(tool, target, value)
            patch.start()
            self.addCleanup(patch.stop)
        self.use(language=2 * GIB, embedding=GIB)
        self.models = [tool.Model(job, self.folder, self.folder) for job in ("language", "embedding")]
        self.language, self.embedding = self.models
        self.addCleanup(lambda: [model.stop() for model in self.models])

    def use(self, **sizes):
        """What current.json says: a file of SIZE for each job, which takes no room."""
        files = {}
        for job, size in sizes.items():
            file = self.folder / f"{size % 10**12:012d}-{job}.gguf"
            with open(file, "wb") as made:
                made.truncate(size)
            files[job] = {"file": file.name, "size": size}
        (self.folder / "current.json").write_text(json.dumps({"tier": "basic", "files": files}))

    def connect(self, model):
        app, end = socket.socketpair()
        app.settimeout(20)
        self.addCleanup(app.close)
        link = tool.Link(end)
        threading.Thread(target=link.run, args=(model, [m for m in self.models if m is not model]), daemon=True).start()
        return app

    def ask(self, model, path="/x", app=None):
        """The answer: a process id, or the error's type. Hangs up afterwards, unless it is given a connection."""
        if not app:
            with self.connect(model) as app:
                return self.ask(model, path, app)
        app.sendall(f"POST {path} HTTP/1.1\r\n\r\n".encode())
        answer = app.recv(65536)
        while answer and b"\r\n\r\n" not in answer:
            answer += app.recv(65536)
        head, _, body = answer.partition(b"\r\n\r\n")
        while b"Content-Length" in head and len(body) < int(head.split(b"Content-Length: ")[1].split(b"\r")[0]):
            body += app.recv(65536)
        if b" 503 " in head:
            error = json.loads(body)["error"]
            self.assertEqual(error["code"], 503)
            self.assertTrue(error["message"].endswith("."), error)
            return error["type"]
        return int(body) if body else None

    def started(self):
        return [json.loads(line) for line in (work / "started").read_text().splitlines()] if (work / "started").exists() else []

    def look(self, later=0.0):
        return tool.look_after(self.models, time.monotonic() + later)

    def test_loaded_once_and_unloaded_after_a_minute(self):
        self.assertFalse(self.look())
        self.assertEqual(self.started(), [])
        pid = self.ask(self.language)
        self.assertEqual(self.ask(self.language), pid)
        self.assertEqual(len(self.started()), 1)
        until(lambda: not self.language.links)
        self.assertTrue(self.look(later=59))
        self.assertTrue(alive(pid))
        self.look(later=61)
        self.assertFalse(alive(pid))
        self.assertFalse(self.look())
        self.assertFalse(self.language.socket.exists())
        self.assertNotEqual(self.ask(self.language), pid)

    def test_how_it_is_started(self):
        with mock.patch.dict(os.environ, {"LLAMA_ARG_HOST": "0.0.0.0", "LLAMA_ARG_TOOLS": "all"}):
            self.ask(self.language), self.ask(self.embedding)
        for call, job in zip(self.started(), ("language", "embedding")):
            args = call["args"]
            self.assertEqual(call["env"], [])
            self.assertEqual(args[args.index("--host") + 1], str(self.folder / f"{job}-model.sock"))
            self.assertIn(f"-{job}.gguf", args[args.index("--model") + 1])
            self.assertLessEqual({"--offline", "--no-ui", "--no-slots"}, set(args))
            self.assertEqual(args[args.index("--alias") + 1], job)
            self.assertEqual(args[args.index("--load-mode") + 1], "none")
            self.assertEqual(args[args.index("--cache-ram") + 1], "0")
            self.assertEqual("--embeddings" in args, job == "embedding")
        self.assertIn("off", self.started()[0]["args"][-1:])

    def test_a_long_answer_is_waited_for(self):
        app = self.connect(self.language)
        app.sendall(b"POST /think HTTP/1.1\r\n\r\n")
        until((work / "thinking").exists)
        self.look(later=1000)
        self.use(language=3 * GIB, embedding=GIB)  # Nor does a changed tier cut it off.
        with mock.patch.object(tool, "PAUSE", 0):  # A question without an answer is no pause.
            self.look(later=1000)
            # Another app's question goes to the same model.
            self.assertEqual(self.ask(self.language), self.started()[0]["pid"])
        (work / "thought").touch()
        self.assertIn(b"200 OK", app.recv(65536))
        self.assertEqual(len(self.started()), 1)

    def test_an_open_connection_alone_keeps_nothing(self):
        app = self.connect(self.language)
        pid = self.ask(self.language, app=app)
        with mock.patch.object(tool, "PAUSE", 0):
            self.look(later=59)
            self.assertTrue(alive(pid))
            self.look(later=61)
        self.assertFalse(alive(pid))
        self.assertEqual(app.recv(10), b"")
        until(lambda: not self.language.links)
        self.assertFalse(self.look())

    def test_an_app_that_hangs_up_is_noticed(self):
        app = self.connect(self.language)
        app.sendall(b"POST /x HTTP/1.1\r\n\r\n")
        app.recv(100)
        app.close()
        until((work / "hung-up").exists)
        until(lambda: not self.language.links)

    def test_memory(self):
        # 2 GiB of model, 1 GiB beside it, 4 GiB for everything else.
        self.free = 7 * GIB - 1
        self.assertEqual(self.ask(self.language), "low_memory")
        self.assertEqual(self.started(), [])
        self.free = 7 * GIB
        pid = self.ask(self.language)
        self.free = 4 * GIB
        self.look()
        self.assertTrue(alive(pid))
        self.free -= 1
        self.look()
        self.assertFalse(alive(pid))
        self.assertEqual(self.ask(self.language), "low_memory")

    def test_memory_gets_short_in_the_middle(self):
        app = self.connect(self.language)
        app.sendall(b"POST /think HTTP/1.1\r\n\r\n")
        until((work / "thinking").exists)
        self.free = GIB
        self.look()
        self.assertEqual(app.recv(10), b"")
        self.assertFalse(alive(self.started()[0]["pid"]))

    def test_memory_gets_short_while_loading(self):
        (work / "mode").write_text("slow")
        app = self.connect(self.language)
        until(self.started)
        self.look(later=1000)  # Looks away: it is being loaded.
        self.free = GIB
        self.assertEqual(self.ask(self.language, app=app), "low_memory")
        self.assertFalse(alive(self.started()[0]["pid"]))

    def test_a_card_that_holds_the_model(self):
        self.free = 5 * GIB
        for free, answer in ((4 * GIB - 1, "low_memory"), (4 * GIB, None)):
            with mock.patch.object(tool, "card_free", lambda: free):
                said = self.ask(self.language)
                self.assertEqual(said if answer else isinstance(said, int), answer or True)

    def test_a_small_computer_has_one_model_at_a_time(self):
        first = self.ask(self.embedding)
        with mock.patch.object(tool, "available", lambda: 7 * GIB if not self.embedding.process else 6 * GIB):
            # Its app has just had an answer, and may go on.
            app = self.connect(self.embedding)
            self.ask(self.embedding, app=app)
            self.assertEqual(self.ask(self.language), "low_memory")
            self.assertTrue(alive(first))
            app.close()
            until(lambda: not self.embedding.links)
            self.assertIsInstance(self.ask(self.language), int)
            self.assertFalse(alive(first))

    def test_a_big_one_has_both(self):
        first, second = self.ask(self.embedding), self.ask(self.language)
        self.assertTrue(alive(first) and alive(second))

    def test_two_models_are_not_loaded_together(self):
        (work / "mode").write_text("slow")
        one, two = self.connect(self.language), self.connect(self.embedding)
        until(self.started)
        time.sleep(0.3)
        self.assertEqual(len(self.started()), 1)
        (work / "ready").touch()
        for app in (one, two):
            self.assertIsInstance(self.ask(None, app=app), int)

    def test_many_at_once_load_it_once(self):
        (work / "mode").write_text("slow")
        apps = [self.connect(self.language) for _ in range(8)]
        until(self.started)
        (work / "ready").touch()
        self.assertEqual(len({self.ask(None, app=app) for app in apps}), 1)
        self.assertEqual(len(self.started()), 1)

    def test_models_changed_or_removed(self):
        pid = self.ask(self.language)
        until(lambda: not self.language.links)
        self.use(language=3 * GIB, embedding=GIB)
        new = self.ask(self.language)  # Also before anybody looked after it.
        self.assertFalse(alive(pid))
        self.assertIn("-language.gguf", " ".join(self.started()[1]["args"]))
        app = self.connect(self.language)
        app.sendall(b"POST /think HTTP/1.1\r\n\r\n")
        until((work / "thinking").exists)
        (self.folder / "current.json").unlink()
        self.look()
        self.assertFalse(alive(new))
        self.assertEqual(self.ask(self.language), "no_model")

    def test_a_changed_tier_frees_the_old_model(self):
        pid = self.ask(self.language)
        until(lambda: not self.language.links)
        self.use(language=3 * GIB, embedding=GIB)
        self.look()
        self.assertFalse(alive(pid))

    def test_removed_while_loading(self):
        (work / "mode").write_text("slow")
        app = self.connect(self.language)
        until(self.started)
        (self.folder / "current.json").unlink()
        self.assertEqual(self.ask(None, app=app), "no_model")
        self.assertFalse(alive(self.started()[0]["pid"]))

    def test_only_a_whole_file_of_ours(self):
        for entry in ({"file": "../000000000001-x.gguf", "size": 1}, {"file": "/etc/passwd", "size": 1}, {"file": "x.gguf", "size": 1},
                      {"file": "000000000001-language.gguf", "size": 2}, {"file": 5, "size": 1}, [], None):
            for name in ("x.gguf", "000000000001-language.gguf", "../000000000001-x.gguf"):
                (self.folder / name).write_bytes(b"x")
            (self.folder / "current.json").write_text(json.dumps({"files": {"language": entry}}))
            self.assertEqual(self.ask(self.language), "no_model", entry)
        for text in ("", "[]", "{", "\x00"):
            (self.folder / "current.json").write_text(text)
            self.assertEqual(self.ask(self.language), "no_model", text)

    def test_a_server_that_does_not_start(self):
        (work / "mode").write_text("broken")
        self.assertEqual(self.ask(self.language), "failed")
        (work / "mode").write_text("slow")
        with mock.patch.object(tool, "LOADING", 0.5):
            self.assertEqual(self.ask(self.language), "failed")
        self.assertFalse(any(alive(call["pid"]) for call in self.started()))
        with mock.patch.object(tool, "SERVER", "/no/such/server"):
            self.assertEqual(self.ask(self.language), "failed")
        (work / "mode").write_text("quick")
        self.assertIsInstance(self.ask(self.language), int)

    def test_a_server_that_died(self):
        pid = self.ask(self.language)
        os.kill(pid, 9)
        self.language.process.wait()
        new = self.ask(self.language)
        self.assertIsInstance(new, int)
        self.assertNotEqual(new, pid)

    def test_an_app_that_sends_a_lot_reads_the_reason(self):
        (self.folder / "current.json").unlink()
        app = self.connect(self.language)
        app.sendall(b"POST /x HTTP/1.1\r\n\r\n" + b"x" * 5_000_000)  # No "broken pipe" here.
        self.assertTrue(self.look())  # It isn't over yet.
        app.settimeout(1)
        answer = b""
        while more := app.recv(65536):  # And the end is said at once.
            answer += more
        self.assertIn(b"no_model", answer)


class Card(unittest.TestCase):
    def free(self, tier, devices):
        with mock.patch.object(tool, "said_by", lambda command: devices if "--list-devices" in command else tier):
            return tool.card_free()

    def test_card_free(self):
        """Only the card itself: graphics in the processor use the computer's memory."""
        both = "Available devices:\n  Vulkan0: AMD (24560 MiB, 20000 MiB free)\n  Vulkan1: Radeon 680M (15000 MiB, 14000 MiB free)\n"
        self.assertEqual(self.free("found: memory 5, card 25753026560, graphics x", both), 20000 << 20)
        self.assertEqual(self.free("found: memory 5, card 25753026560, graphics x", both.replace("20000 MiB free", "5000 MiB free")), 5000 << 20)
        with mock.patch.object(tool, "said_by", return_value="found: memory 5, card 0, graphics x") as said_by:
            self.assertEqual(tool.card_free(), 0)
            self.assertEqual(said_by.call_count, 1)  # llama.cpp isn't started for nothing.
        self.assertEqual(self.free("", both), 0)
        self.assertEqual(self.free("found: card 25753026560,", "Available devices:\n  (none)\n"), 0)

    def test_a_program_that_is_missing(self):
        self.assertEqual(tool.said_by(["/no/such/program"]), "")


result = unittest.main(argv=["ai_serve"], exit=False, verbosity=0).result
sys.exit(not result.wasSuccessful())
PY

code=0
VESPER_AI_MODELS=/ python3 -I src/vesper-ai/usr/libexec/vesper-ai-serve 2>/dev/null || code=$?
[ "$code" = 2 ] || fail "without systemd: $code"

# The units. Each of these lines is what keeps something out.
units=src/vesper-ai/usr/lib/systemd/user
for line in SocketMode=0600 DirectoryMode=0700 'ListenStream=%t/vesper-ai/language.sock' 'ListenStream=%t/vesper-ai/embedding.sock'; do
	grep -qxF "$line" "$units/vesper-ai.socket" || fail "vesper-ai.socket has no $line"
done
[ "$(grep -c '^Listen' "$units/vesper-ai.socket")" = 2 ] || fail 'vesper-ai.socket listens to something else as well'
for line in PrivateNetwork=yes RestrictAddressFamilies=AF_UNIX ProtectHome=tmpfs ProtectSystem=strict 'TemporaryFileSystem=/run:mode=0755' \
	NoNewPrivileges=yes 'BindReadOnlyPaths=-%D/vesper/ai-models' Requires=vesper-ai.socket; do
	grep -qxF "$line" "$units/vesper-ai.service" || fail "vesper-ai.service has no $line"
done
grep -qx 'override_dh_installsystemduser:' src/vesper-ai/debian/rules || fail 'the package would switch AI on'
echo 'ai_serve_test: ok'
