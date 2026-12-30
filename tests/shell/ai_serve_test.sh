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
print("what somebody wrote", flush=True)  # Some of the real one's errors quote the request.
print("what somebody wrote", file=sys.stderr, flush=True)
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


def next_request(link):
    try:
        request = link.recv(65536)
    except TimeoutError:
        return b""  # As the real one does after 5 seconds.
    link.settimeout(0.3)
    return request


def serve(link):
    while request := next_request(link):
        path = request.split(b" ")[1]
        if path == b"/health":
            ready = mode != "slow" or os.path.exists(work + "/ready")
            link.sendall(b"HTTP/1.1 200 OK\r\n\r\n" if ready else b"HTTP/1.1 503 Loading\r\n\r\n")
            break
        if path == b"/stream":  # The real one says this before it has read the prompt.
            link.sendall(b"HTTP/1.1 200 OK\r\n\r\n")
        if path in (b"/think", b"/stream"):
            open(work + "/thinking", "w").close()
            open(work + f"/thinking-{id(link)}", "w").close()
            while not os.path.exists(work + "/thought"):
                time.sleep(0.01)
        if not request.startswith(b"POST "):
            link.sendall(b"HTTP/1.1 400 Bad Request\r\n\r\n")  # Something of it is missing.
            break
        if path == b"/long":
            link.settimeout(30)
            link.sendall(b"HTTP/1.1 200 OK\r\n\r\n" + b"x" * 5_000_000)
        link.sendall(b"HTTP/1.1 200 OK\r\n\r\n%d" % os.getpid())
    open(work + "/hung-up", "w").close()
    link.close()


while True:
    threading.Thread(target=serve, args=(here.accept()[0],), daemon=True).start()
PY
chmod 755 "$work/server"

WORK=$work python3 - <<'PY' || fail 'vesper-ai-serve'
import importlib.machinery, importlib.util, json, os, socket, subprocess, sys, tempfile, threading, time, unittest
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


class Made(unittest.TestCase):
    """Two models that take no room, and what an app does."""

    def setUp(self):
        for name in ("started", "thinking", "thought", "ready", "hung-up"):
            (work / name).unlink(missing_ok=True)
        for file in work.glob("thinking-*"):
            file.unlink()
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

    def connect(self, model, path=None):
        """An app's connection, on which it has asked for PATH."""
        app, end = socket.socketpair()
        app.settimeout(20)
        self.addCleanup(app.close)
        link = tool.Link(end)
        model.links.add(link)
        if path:
            app.sendall(f"POST {path} HTTP/1.1\r\n\r\n".encode())
        threading.Thread(target=link.run, args=(model, [m for m in self.models if m is not model]), daemon=True).start()
        return app

    def ask(self, model, path="/x", app=None):
        """The answer: a process id, or the error's type. Hangs up afterwards, unless it is given a connection."""
        if not app:
            with self.connect(model) as app:
                return self.ask(model, path, app)
        app.sendall(f"POST {path} HTTP/1.1\r\n\r\n".encode())
        return self.answer(app)

    def answer(self, app):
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


class Serve(Made):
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
            self.assertEqual(args[args.index("--ctx-size") + 1], "8192" if job == "language" else "2048")
            self.assertEqual(args[args.index("--timeout") + 1], "600")
        self.assertIn("off", self.started()[0]["args"][-1:])

    def test_a_long_answer_is_waited_for(self):
        for path in ("/think", "/stream"):
            with self.subTest(path):
                self.setUp()
                app = self.connect(self.language, path)
                until((work / "thinking").exists)
                if path == "/stream":
                    self.assertIn(b"200 OK", app.recv(65536))
                time.sleep(0.5)  # Longer than the server leaves an idle connection open.
                self.look(later=1000)
                self.use(language=3 * GIB, embedding=GIB)  # Nor does a changed tier cut it off.
                self.look(later=1000)
                # Another app's question goes to the same model, and one for the other model doesn't end it.
                self.assertEqual(self.ask(self.language), self.started()[0]["pid"])
                self.free = 5 * GIB
                self.assertEqual(self.ask(self.embedding), "low_memory")
                self.free = 100 * GIB
                (work / "thought").touch()
                self.assertTrue(app.recv(65536).endswith(b"%d" % self.started()[0]["pid"]))
                self.assertEqual(len(self.started()), 1)

    def test_an_open_connection_alone_keeps_nothing(self):
        app = self.connect(self.language)
        pid = self.ask(self.language, app=app)
        self.assertEqual(self.ask(self.language, app=app), pid)  # It can be used again.
        self.assertEqual(app.recv(10), b"")
        until(lambda: not self.language.links)
        self.look(later=59)
        self.assertTrue(alive(pid))
        self.look(later=61)
        self.assertFalse(alive(pid))
        self.assertFalse(self.look())

    def test_a_connection_without_a_question_loads_nothing(self):
        with mock.patch.object(tool, "SILENT", 0.2):
            app = self.connect(self.language)
            self.assertEqual(app.recv(10), b"")
            self.connect(self.language).close()
            until(lambda: not self.language.links)
        self.assertEqual(self.started(), [])
        with mock.patch.object(tool, "SILENT", 0.2):  # Nor is one that asks cut off after that time.
            app = self.connect(self.language, "/think")
            until((work / "thinking").exists)
            time.sleep(0.4)
            (work / "thought").touch()
            self.assertIsInstance(self.answer(app), int)

    def test_an_app_that_stops_reading_keeps_nothing(self):
        with mock.patch.object(tool, "STUCK", 1):
            app = self.connect(self.language, "/long")
            app.recv(100)
            until(lambda: not self.language.links)
            self.look(later=61)
            self.assertFalse(alive(self.started()[0]["pid"]))
            # One that waits for its answer isn't cut off, however long that takes.
            app = self.connect(self.language, "/think")
            until((work / "thinking").exists)
            time.sleep(1.5)
            (work / "thought").touch()
            self.assertIsInstance(self.answer(app), int)
        self.assertEqual(tool.STUCK, 60)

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

    def test_the_small_model_needs_less(self):
        # 1 GiB of model, 400 MiB beside it.
        need = 5 * GIB + (400 << 20)
        self.free = need - 1
        self.assertEqual(self.ask(self.embedding), "low_memory")
        self.free = need
        self.assertIsInstance(self.ask(self.embedding), int)

    def test_memory_gets_short_in_the_middle(self):
        app = self.connect(self.language, "/think")
        until((work / "thinking").exists)
        self.free = GIB
        self.look()
        self.assertEqual(app.recv(10), b"")
        self.assertFalse(alive(self.started()[0]["pid"]))

    def test_memory_gets_short_while_loading(self):
        (work / "mode").write_text("slow")
        app = self.connect(self.language, "/x")
        until(self.started)
        self.look(later=1000)  # Looks away: it is being loaded.
        self.free = GIB
        self.assertEqual(self.answer(app), "low_memory")
        self.assertFalse(alive(self.started()[0]["pid"]))

    def test_a_card_that_holds_the_model(self):
        self.free = 5 * GIB
        for free, answer in ((4 * GIB - 1, "low_memory"), (4 * GIB, None)):
            with mock.patch.object(tool, "card_free", lambda: free):
                said = self.ask(self.language)
                self.assertEqual(said if answer else isinstance(said, int), answer or True)

    def test_a_card_that_holds_the_small_model(self):
        # 1 GiB of model, 400 MiB beside it, and 1 GiB that stays free on the card.
        beside = 400 << 20
        for card, memory, fits in ((2 * GIB + beside - 1, 4 * GIB + beside, False),
                                   (2 * GIB + beside, 4 * GIB + beside - 1, False),
                                   (2 * GIB + beside, 4 * GIB + beside, True)):
            self.free = memory
            with mock.patch.object(tool, "card_free", lambda: card):
                said = self.ask(self.embedding)
                self.assertTrue(isinstance(said, int) if fits else said == "low_memory", (card, memory, said))

    def test_a_small_computer_has_one_model_at_a_time(self):
        first = self.ask(self.embedding)
        with mock.patch.object(tool, "available", lambda: 7 * GIB if not self.embedding.process else 6 * GIB):
            # Its app has just had an answer, and may go on.
            until(lambda: not self.embedding.links)
            app = self.connect(self.embedding)
            self.ask(self.embedding, app=app)
            self.assertEqual(self.ask(self.language), "low_memory")
            self.assertTrue(alive(first))
            app.close()
            until(lambda: not self.embedding.links)
            self.assertIsInstance(self.ask(self.language), int)
            self.assertFalse(alive(first))

    def test_the_other_model_does_not_go_for_nothing(self):
        first = self.ask(self.embedding)
        until(lambda: not self.embedding.links)
        self.free = 7 * GIB - (GIB + (400 << 20)) - 1  # 7 are needed, and this is what it holds.
        self.assertEqual(self.ask(self.language), "low_memory")
        self.assertTrue(alive(first))
        self.free += 1
        self.ask(self.language)
        self.assertFalse(alive(first))

    def test_a_big_one_has_both(self):
        first, second = self.ask(self.embedding), self.ask(self.language)
        self.assertTrue(alive(first) and alive(second))

    def test_two_models_are_not_loaded_together(self):
        (work / "mode").write_text("slow")
        one, two = self.connect(self.language, "/x"), self.connect(self.embedding, "/x")
        until(self.started)
        time.sleep(0.3)
        self.assertEqual(len(self.started()), 1)
        (work / "ready").touch()
        for app in (one, two):
            self.assertIsInstance(self.answer(app), int)

    def test_many_at_once_load_it_once(self):
        (work / "mode").write_text("slow")
        apps = [self.connect(self.language, "/x") for _ in range(8)]
        until(self.started)
        (work / "ready").touch()
        self.assertEqual(len({self.answer(app) for app in apps}), 1)
        self.assertEqual(len(self.started()), 1)

    def test_models_changed_or_removed(self):
        pid = self.ask(self.language)
        until(lambda: not self.language.links)
        self.use(language=3 * GIB, embedding=GIB)
        new = self.ask(self.language)  # Also before anybody looked after it.
        self.assertFalse(alive(pid))
        self.assertIn("-language.gguf", " ".join(self.started()[1]["args"]))
        self.connect(self.language, "/think")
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
        app = self.connect(self.language, "/x")
        until(self.started)
        (self.folder / "current.json").unlink()
        self.assertEqual(self.answer(app), "no_model")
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


# The program as systemd starts it: with its two sockets as files 3 and 4. Times are shorter, and the memory made up.
STARTER = '''
import importlib.machinery, importlib.util, os, resource, sys
sys.dont_write_bytecode = True
work, folder, seconds, links, files, *sockets = sys.argv[1:]
resource.setrlimit(resource.RLIMIT_NOFILE, (int(files), int(files)))
for number, one in enumerate(sockets, 13):
    os.dup2(int(one), number)
for number in range(len(sockets)):
    os.dup2(13 + number, 3 + number)
loader = importlib.machinery.SourceFileLoader("tool", "src/vesper-ai/usr/libexec/vesper-ai-serve")
tool = importlib.util.module_from_spec(importlib.util.spec_from_loader("tool", loader))
loader.exec_module(tool)
assert tool.LINKS == 64 and tool.ENDS == 5
tool.SERVER, tool.card_free, tool.IDLE, tool.ENDS, tool.LINKS = work + "/server", lambda: 0, float(seconds), float(seconds), int(links)
place = os.path.dirname(tool.socket.socket(fileno=os.dup(3)).getsockname())
# A model that is loaded has a socket, and takes 2 GiB.
tool.available = lambda: int(open(work + "/free").read()) - sum(2 << 30 for name in os.listdir(place) if name.endswith("-model.sock"))
os.environ.update(LISTEN_PID=str(os.getpid()), LISTEN_FDS=str(len(sockets)), LISTEN_FDNAMES="a:b", VESPER_AI_MODELS=folder)
sys.exit(tool.main())
'''


class Program(Made):
    """The same questions through its real sockets."""

    def setUp(self):
        super().setUp()
        self.place = Path(tempfile.mkdtemp(dir=work))
        (work / "free").write_text(str(100 * GIB))
        self.log = open(self.place / "log", "w+")
        self.addCleanup(self.log.close)
        self.sockets = {}
        for job in ("language", "embedding"):
            self.sockets[job] = socket.socket(socket.AF_UNIX)
            self.sockets[job].bind(str(self.place / f"{job}.sock"))
            self.sockets[job].listen(128)
            self.addCleanup(self.sockets[job].close)

    def begin(self, seconds=30, links=64, files=256):
        numbers = [one.fileno() for one in self.sockets.values()]
        self.program = subprocess.Popen([sys.executable, "-c", STARTER, str(work), str(self.folder), str(seconds), str(links), str(files),
                                         *map(str, numbers)], pass_fds=numbers, stdout=self.log, stderr=self.log)
        self.addCleanup(lambda: (self.program.kill(), self.program.wait()))

    def connect(self, model, path=None):
        app = socket.socket(socket.AF_UNIX)
        app.settimeout(20)
        self.addCleanup(app.close)
        app.connect(str(self.place / f"{model.job}.sock"))
        if path:
            app.sendall(f"POST {path} HTTP/1.1\r\n\r\n".encode())
        return app

    def test_each_socket_has_its_model(self):
        self.begin()
        language, embedding = self.ask(self.language), self.ask(self.embedding)
        self.assertNotEqual(language, embedding)
        for call, job in zip(self.started(), ("language", "embedding")):
            self.assertEqual(call["args"][call["args"].index("--alias") + 1], job)
            self.assertEqual(call["env"], [])
            self.assertEqual(call["args"][call["args"].index("--host") + 1], str(self.place / f"{job}-model.sock"))

    def test_the_other_model_makes_room(self):
        (work / "free").write_text(str(8 * GIB))
        self.begin()
        first = self.ask(self.embedding)
        time.sleep(1)  # Until the server has closed that connection.
        self.assertTrue(alive(first))
        self.assertIsInstance(self.ask(self.language), int)
        self.assertFalse(alive(first))

    def test_it_ends_by_itself_and_loses_nothing(self):
        self.begin(seconds=1)
        pid = self.ask(self.language)
        self.assertEqual(self.program.wait(20), 0)
        self.assertFalse(alive(pid))
        app = self.connect(self.language, "/x")  # systemd starts it again for this one.
        self.begin(seconds=1)
        self.assertIsInstance(self.answer(app), int)

    def test_it_stays_a_while_for_the_next_question(self):
        self.begin(seconds=2)
        (self.folder / "current.json").unlink()
        self.assertEqual(self.ask(self.language), "no_model")
        time.sleep(1.5)
        self.assertIsNone(self.program.poll())
        self.assertEqual(self.program.wait(10), 0)

    def test_it_stays_while_it_is_used(self):
        self.begin(seconds=1)
        app = self.connect(self.language, "/think")
        time.sleep(4)
        self.assertIsNone(self.program.poll())
        (work / "thought").touch()
        self.assertIsInstance(self.answer(app), int)

    def test_short_memory_is_noticed(self):
        self.begin()
        pid = self.ask(self.language)
        (work / "free").write_text(str(GIB))
        until(lambda: not alive(pid))

    def test_off_is_at_once(self):
        self.begin()
        app = self.connect(self.language, "/think")
        until((work / "thinking").exists)
        self.program.terminate()
        self.assertEqual(self.program.wait(2), 0)
        self.assertEqual(app.recv(10), b"")

    def test_too_many_connections_wait(self):
        self.begin(links=3)
        apps = [self.connect(self.language, "/think") for _ in range(9)]
        until((work / "thinking").exists)
        self.assertIsInstance(self.ask(self.embedding), int)  # The other model has its own.
        time.sleep(1)
        self.assertEqual(len(list(work.glob("thinking-*"))), 3)
        (work / "thought").touch()
        self.assertEqual(len({self.answer(app) for app in apps}), 1)

    def test_too_many_open_files(self):
        self.begin(files=24)
        self.assertIsInstance(self.ask(self.language), int)
        many = [self.connect(self.language) for _ in range(40)]
        time.sleep(1)
        self.assertIsNone(self.program.poll())
        for app in many:
            app.close()
        self.assertIsInstance(self.ask(self.language), int)

    def test_nothing_written_is_logged(self):
        self.begin()
        self.ask(self.language)
        (work / "mode").write_text("broken")
        self.assertEqual(self.ask(self.embedding), "failed")
        self.log.seek(0)
        said = self.log.read()
        self.assertIn("ended with 1", said)
        self.assertNotIn("somebody wrote", said)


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
	'InaccessiblePaths=-/media -/mnt -/srv -/var' PrivateDevices=yes \
	'BindPaths=-/dev/dri -/dev/nvidia0 -/dev/nvidia1 -/dev/nvidia2 -/dev/nvidia3 -/dev/nvidiactl -/dev/nvidia-modeset -/dev/nvidia-uvm' LimitCORE=0 KillMode=mixed \
	NoNewPrivileges=yes 'BindReadOnlyPaths=-%D/vesper/ai-models' Requires=vesper-ai.socket; do
	grep -qxF "$line" "$units/vesper-ai.service" || fail "vesper-ai.service has no $line"
done
grep -qx 'override_dh_installsystemduser:' src/vesper-ai/debian/rules || fail 'the package would switch AI on'
echo 'ai_serve_test: ok'
