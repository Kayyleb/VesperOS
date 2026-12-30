#!/bin/sh
# ai_models_test.sh
#
# vesper-ai-models with a made-up list, small files and a server that misbehaves in every way we
# could think of: what is used, what stays when something goes wrong, and what is left on the disk.
# Nothing is downloaded. Also: the real list and the benchmark's (tools/bench/ai-bench.pins) name the
# same files.
#
# Author: Kayyleb
# Created: 2026-12-29
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
WORK=$work python3 - <<'PY'
import contextlib, errno, hashlib, importlib.machinery, importlib.util, io, json, os, sys, unittest, urllib.error
from collections import namedtuple
from http.client import IncompleteRead
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
work = Path(os.environ["WORK"])
loader = importlib.machinery.SourceFileLoader("tool", "src/vesper-ai/usr/bin/vesper-ai-models")
tool = importlib.util.module_from_spec(importlib.util.spec_from_loader("tool", loader))
loader.exec_module(tool)
REAL_LIST = Path("src/vesper-ai/usr/share/vesper/ai/models.list").read_text()

CONTENT = {name: (name.encode() * 2000)[:size] for name, size in
           (("embed", 3000), ("small", 4001), ("medium", 5000), ("large", 6000), ("huge", 7000), ("medium2", 5000))}


def line(name, job, tiers, content=None, **changed):
    data = CONTENT[content or name]
    fields = dict(name=name, job=job, tiers=tiers, repository="who/" + name, revision="a" * 40, file=name + ".gguf",
                  size=len(data), sha256=hashlib.sha256(data).hexdigest(), license="apache-2.0")
    return " ".join(str(value) for value in {**fields, **changed}.values())


LINES = [line("embed", "embedding", "basic,standard,performance,plus"), line("small", "language", "basic"),
         line("medium", "language", "standard"), line("large", "language", "performance"), line("huge", "language", "plus")]


class Server:
    """Answers like Hugging Face; FAULTS are used up, one a request."""

    def __init__(self, faults=()):
        self.faults, self.asked = list(faults), []

    def __call__(self, address, start):
        name = address.rpartition("/")[2][:-5]
        assert address == f"https://huggingface.co/who/{name}/resolve/{'a' * 40}/{name}.gguf", address
        self.asked.append((name, start))
        fault = self.faults.pop(0) if self.faults else None
        if callable(fault):
            return fault(CONTENT.get(name), start)
        if isinstance(fault, Exception):
            raise fault
        return answer(CONTENT[name], start)


def answer(data, start, cut=None, status=None, span=None, error=None):
    """The rest of DATA from START; after CUT bytes the connection ends, or ERROR happens."""
    rest = io.BytesIO(data[start:][:cut])

    def read(count):
        block = rest.read(min(count, 512))
        if not block and error:
            raise error
        return block
    reply = mock.MagicMock()
    reply.__enter__.return_value = reply
    reply.__exit__.return_value = False
    reply.status = status or (206 if start else 200)
    reply.headers = {"Content-Range": span or f"bytes {start}-{len(data) - 1}/{len(data)}"} if reply.status == 206 else {}
    reply.read = read
    return reply


class Models(unittest.TestCase):
    def setUp(self):
        self.home = work / self.id()
        self.home.mkdir()
        self.list = self.home / "models.list"
        self.list.write_text("\n".join(LINES))
        self.waited = []
        for patch in (mock.patch.object(tool, "LIST", self.list), mock.patch.object(tool, "KEEP_FREE", 1),
                      mock.patch.dict(os.environ, {"XDG_DATA_HOME": str(self.home / "data")}),
                      mock.patch.object(tool.time, "sleep", self.waited.append)):
            patch.start()
            self.addCleanup(patch.stop)
        self.folder = self.home / "data/vesper/ai-models"

    def run_tool(self, *arguments, server=None):
        said = io.StringIO()
        with mock.patch.object(tool, "ask", server or Server()), contextlib.redirect_stdout(said), \
                contextlib.redirect_stderr(said):
            code = tool.main(list(arguments))
        return code, said.getvalue()

    def refused(self, *arguments, server=None, words):
        with self.assertRaises(tool.Problem) as caught:
            self.run_tool(*arguments, server=server)
        self.assertIn(words, str(caught.exception))

    def files(self):
        return sorted(f.name.partition("-")[2] or f.name for f in self.folder.iterdir() if f.name != "lock")

    def in_use(self, tier, *names):
        now = tool.current()
        self.assertEqual(now["tier"], tier)
        for job, name in zip(("embedding", "language"), names):
            self.assertEqual((self.folder / now["files"][job]["file"]).read_bytes(), CONTENT[name])

    def test_first_download_and_change_of_tier(self):
        server = Server()
        self.assertEqual(self.run_tool("get", "basic", server=server)[0], 0)
        self.assertEqual(server.asked, [("embed", 0), ("small", 0)])
        self.in_use("basic", "embed", "small")
        self.assertEqual(self.folder.stat().st_mode & 0o777, 0o700)
        # The model for every tier isn't downloaded again, and the old one's space is free.
        server = Server()
        self.run_tool("get", "standard", server=server)
        self.assertEqual(server.asked, [("medium", 0)])
        self.in_use("standard", "embed", "medium")
        self.assertEqual(self.files(), ["current.json", "embed.gguf", "medium.gguf"])
        server = Server()
        self.assertEqual(self.run_tool("get", "standard", server=server)[0], 0)
        self.assertEqual(server.asked, [])

    def test_a_new_version_replaces_the_old_one_at_the_end(self):
        self.run_tool("get", "standard")
        self.list.write_text("\n".join([LINES[0], LINES[1], line("medium", "language", "standard", "medium2"), *LINES[3:]]))
        rows = json.loads(self.run_tool("list", "--json")[1])
        self.assertEqual((rows[1]["in_use"], rows[1]["newest"], rows[1]["download"]), (True, False, 5000))
        self.assertIn("in use, an update is there", self.run_tool("list")[1])
        broken = Server([lambda data, start: answer(CONTENT["medium2"], start, cut=2000)] + [urllib.error.URLError("gone")] * 9)
        self.refused("get", "standard", server=broken, words="there is no connection")
        self.in_use("standard", "embed", "medium")
        self.run_tool("get", "standard", server=Server([lambda data, start: answer(CONTENT["medium2"], start)]))
        self.in_use("standard", "embed", "medium2")
        self.assertEqual(self.files(), ["current.json", "embed.gguf", "medium.gguf"])

    def test_the_old_tier_stays_until_all_is_checked(self):
        self.run_tool("get", "basic")
        bad = Server([lambda data, start: answer(b"x" * len(data), start)])
        self.refused("get", "standard", server=bad, words="isn't the medium on our list")
        self.in_use("basic", "embed", "small")
        self.assertEqual(self.files(), ["current.json", "embed.gguf", "small.gguf"])
        # A stop at the worst moment: all is there, but nothing says yet that it is used.
        with mock.patch.object(tool, "use", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            self.run_tool("get", "standard")
        self.in_use("basic", "embed", "small")
        server = Server()
        self.run_tool("get", "standard", server=server)
        self.assertEqual(server.asked, [])
        self.in_use("standard", "embed", "medium")

    def test_goes_on_where_the_connection_broke(self):
        def cut(count, error=None):
            return lambda data, start: answer(data, start, cut=count, error=error)
        server = Server([cut(1000), cut(1000, ConnectionResetError()), cut(500, IncompleteRead(b"")), TimeoutError()])
        self.run_tool("get", "basic", server=server)
        self.assertEqual(server.asked, [("embed", 0), ("embed", 1000), ("embed", 2000), ("embed", 2500), ("embed", 2500), ("small", 0)])
        self.in_use("basic", "embed", "small")
        self.assertEqual(self.waited, [2])  # Only after a try that brought nothing.

    def test_stopped_and_started_again(self):
        def stop(data, start):
            return answer(data, start, cut=1500, error=KeyboardInterrupt())
        with self.assertRaises(KeyboardInterrupt):
            self.run_tool("get", "basic", server=Server([None, stop]))
        self.assertIsNone(tool.current())
        self.assertEqual(json.loads(self.run_tool("list", "--json")[1])[0]["download"], 4001 - 1500)
        server = Server()
        self.run_tool("get", "basic", server=server)
        self.assertEqual(server.asked, [("small", 1500)])
        self.in_use("basic", "embed", "small")

    def test_servers_that_do_not_go_on(self):
        for name, fault in (("sends all", lambda data, start: answer(data, 0, status=200)),
                            ("sends another part", lambda data, start: answer(data, 0, status=206)),
                            ("knows no such part", urllib.error.HTTPError("", 416, "", {}, None))):
            with self.subTest(name):
                self.run_tool("remove")
                piece = lambda data, start: answer(data, start, cut=1000)
                self.run_tool("get", "basic", server=Server([piece, fault]))
                self.in_use("basic", "embed", "small")

    def test_servers_that_never_go_on(self):
        """The same, each time they are asked for a part: then it has to begin again."""
        def other_part(data, start):
            return answer(data, 0, status=206) if start else answer(data, 0, cut=1000 if len(server.asked) == 1 else None)

        def refuses(data, start):
            if start:
                raise urllib.error.HTTPError("", 416, "", {}, None)
            return answer(data, 0, cut=1000 if len(server.asked) == 1 else None)
        for fault in (other_part, refuses):
            with self.subTest(fault.__name__):
                self.run_tool("remove")
                server = Server([fault] * 3)
                self.run_tool("get", "basic", server=server)
                self.assertEqual(server.asked, [("embed", 0), ("embed", 1000), ("embed", 0), ("small", 0)])

    def test_a_bad_piece_and_a_bad_server(self):
        self.folder.mkdir(parents=True)
        tool.part(tool.read_list(self.list.read_text())[0]).write_bytes(b"y" * 1000)
        server = Server([lambda data, start: answer(b"x" * len(data), start)] * 9)
        self.refused("get", "basic", server=server, words="isn't the embed on our list")
        self.assertEqual(server.asked, [("embed", 1000), ("embed", 0)])

    def test_a_damaged_model_is_brought_again(self):
        self.run_tool("get", "basic")
        for size in (0, 100, 9000):
            (self.folder / tool.current()["files"]["language"]["file"]).write_bytes(b"x" * size)
            server = Server()
            self.run_tool("get", "basic", server=server)
            self.assertEqual(server.asked, [("small", 0)])
            self.in_use("basic", "embed", "small")

    def test_a_power_cut_finds_nothing_half_done(self):
        """Each file is really on the disk before it gets the name that counts."""
        settled = []

        def settle(path):
            settled.append(path.name.partition("-")[2] or path.name)
            if path != self.folder:
                self.assertFalse(path.with_name(path.name.rpartition(".")[0]).exists(), path)
        with mock.patch.object(tool, "settle", settle):
            self.run_tool("get", "basic")
        self.assertEqual(settled, ["embed.gguf.part", "small.gguf.part", "current.json.new", "models"])
        # And while they are removed they don't count as in use any more.
        with mock.patch.object(tool, "clean", side_effect=KeyboardInterrupt), self.assertRaises(KeyboardInterrupt):
            self.run_tool("remove")
        self.assertFalse((self.folder / "current.json").exists())

    def test_a_bad_piece_from_earlier_is_thrown_away_once(self):
        self.folder.mkdir(parents=True)
        embed, small = (tool.read_list(self.list.read_text())[at] for at in (0, 1))
        for bad in (b"y" * 1000, b"y" * 3000, b"y" * 9000):
            with self.subTest(len(bad)):
                self.run_tool("remove")
                tool.part(embed).write_bytes(bad)
                server = Server()
                self.run_tool("get", "basic", server=server)
                self.assertEqual(server.asked[-2:], [("embed", 0), ("small", 0)])
                self.in_use("basic", "embed", "small")

    def test_what_ends_it(self):
        def error(code):
            return urllib.error.HTTPError("", code, "", {}, None)
        for faults, words, asked in (([error(404)], "doesn't give us embed (error 404)", 1),
                                     ([error(503)] * 9, "the server has a problem (error 503)", 5),
                                     ([urllib.error.URLError("no name")] * 9, "there is no connection", 5),
                                     ([OSError(errno.ENETUNREACH, "")] * 9, "there is no connection", 5),
                                     ([lambda data, start: answer(data, start, cut=0)] * 9, "ended too early", 5),
                                     ([lambda data, start: answer(data * 9, start)], "sent another file than embed", 1)):
            with self.subTest(words):
                server = Server(faults)
                self.refused("get", "basic", server=server, words=words)
                self.assertEqual(len(server.asked), asked)
                self.assertIsNone(tool.current())
                self.assertEqual(sum(f.stat().st_size for f in self.folder.iterdir()), 0)

    def test_a_full_disk(self):
        real = open

        class Full(io.FileIO):
            def write(self, data):
                raise OSError(errno.ENOSPC, "No space left on device")
        server = Server()
        with mock.patch.object(tool, "open", lambda path, mode="r", **more: Full(path, "w") if str(path).endswith(".part") and mode == "wb"
                               else real(path, mode, **more), create=True):
            self.refused("get", "basic", server=server, words="The disk doesn't take it: No space left")
        self.assertEqual(len(server.asked), 1)
        # And before that: what is to come and the reserve have to fit.
        Usage = namedtuple("Usage", "total used free")
        with mock.patch.object(tool, "KEEP_FREE", 500):
            for free, fits in ((7001 + 499, False), (7001 + 500, True)):
                self.run_tool("remove")
                server = Server()
                with mock.patch.object(tool.shutil, "disk_usage", return_value=Usage(0, 0, free)):
                    if fits:
                        self.run_tool("get", "basic", server=server)
                    else:
                        self.refused("get", "basic", server=server, words="isn't enough room")
                        self.assertEqual(server.asked, [])
            # With all of it here no room is needed.
            with mock.patch.object(tool.shutil, "disk_usage", return_value=Usage(0, 0, 0)):
                self.assertEqual(self.run_tool("get", "basic")[0], 0)

    def test_check(self):
        self.refused("check", words="no models here")
        self.run_tool("get", "basic")
        self.assertEqual(self.run_tool("check"), (0, "The models for basic are as they should be.\n"))
        file = self.folder / tool.current()["files"]["language"]["file"]
        file.write_bytes(b"z" * 4001)
        self.refused("check", words="Not as it should be: small")
        file.write_bytes(b"short")
        self.assertIsNone(tool.current())

    def test_remove_leaves_nothing_of_ours_and_all_else(self):
        self.assertEqual(self.run_tool("remove"), (0, ""))
        self.assertFalse(self.folder.exists())
        self.run_tool("get", "basic")
        tool.part(tool.read_list(self.list.read_text())[2]).write_bytes(b"1")
        (self.folder / "my-notes.gguf").write_text("mine")
        self.run_tool("remove")
        self.assertIsNone(tool.current())
        self.assertEqual(sorted(f.name for f in self.folder.iterdir()), ["lock", "my-notes.gguf"])

    def test_one_at_a_time(self):
        with tool.Alone():
            self.refused("get", "basic", words="already")
            self.refused("remove", words="already")

    def test_progress(self):
        said = [json.loads(row) for row in self.run_tool("get", "basic", "--progress")[1].splitlines()]
        self.assertEqual({row["total"] for row in said}, {7001})
        self.assertEqual([row["done"] for row in said], sorted(row["done"] for row in said))
        self.assertEqual(said[-1], {"done": 7001, "total": 7001, "checking": False})
        self.assertEqual([row["done"] for row in said if row["checking"]], [3000, 7001])

    def test_a_damaged_note_counts_as_nothing(self):
        self.run_tool("get", "basic")
        note = self.folder / "current.json"
        good = note.read_text()
        for bad in ("", "[]", "{", '{"tier": "basic"}', '{"tier": "basic", "files": {"embedding": 1, "language": 2}}'):
            note.write_text(bad)
            self.assertIsNone(tool.current(), bad)
            self.assertEqual(self.run_tool("list")[0], 0)
        self.run_tool("get", "basic", server=Server([AssertionError("nothing to download")]))
        self.assertEqual(note.read_text(), good)

    def test_the_list(self):
        for bad in (line("x", "language", "basic", "small", license="cc-by-4.0"), line("x", "poetry", "basic", "small"),
                    line("x", "language", "giant", "small"), line("x", "language", "basic", "small", file="../x.gguf"),
                    line("x", "language", "basic", "small", repository="a/../b"), line("x", "language", "basic", "small", size=0),
                    line("x", "language", "basic", "small", revision="main"), line("x", "language", "basic", "small", sha256="A" * 64),
                    line("x", "language", "basic", "small", repository="-/x"), LINES[1] + " more", "x"):
            with self.assertRaises(tool.Problem, msg=bad):
                tool.read_list("\n".join([LINES[0], bad, *LINES[2:]]))
        for lines in (LINES[1:], LINES[:-1], LINES + [line("y", "language", "plus", "small")],
                      LINES + [line("y", "language", "giant", "small")]):
            with self.assertRaises(tool.Problem):
                tool.read_list("\n".join(lines))

    def test_the_real_list(self):
        models = tool.read_list(REAL_LIST)
        pins = {}
        for row in Path("tools/bench/ai-bench.pins").read_text().splitlines():
            if row.startswith("model "):
                _, name, *rest = row.split()
                pins[name] = rest[:6]
        for m in models:
            self.assertEqual(pins[m.name], [m.repository, m.revision, m.file, str(m.size), m.sha256, m.license], m.name)

    def test_only_https(self):
        handler = tool.OnlyHttps()
        request = tool.urllib.request.Request("https://huggingface.co/x", headers={"Range": "bytes=5-"})
        with self.assertRaises(tool.Problem):
            handler.redirect_request(request, None, 302, "", {}, "http://elsewhere.invalid/x")
        self.assertEqual(handler.redirect_request(request, None, 302, "", {}, "https://elsewhere.invalid/x").headers["Range"], "bytes=5-")
        with mock.patch.object(tool.urllib.request, "build_opener") as build:
            tool.ask("https://huggingface.co/x", 7)
            build.assert_called_with(tool.OnlyHttps)
            self.assertEqual(build.return_value.open.call_args.args[0].headers["Range"], "bytes=7-")

    def test_command_line(self):
        for wrong in ([], ["get"], ["get", "giant"], ["get", "basic", "x"], ["remove", "basic"], ["list", "x"], ["x"]):
            self.assertEqual(self.run_tool(*wrong)[0], 2, wrong)
        code, said = self.run_tool("--help")
        self.assertEqual(code, 0)
        self.assertNotIn("Author", said)
        self.assertEqual(len(self.run_tool("list")[1].splitlines()), 4)


result = unittest.main(argv=["ai_models_test"], exit=False, verbosity=0).result
sys.exit(not result.wasSuccessful())
PY
echo 'ai_models_test: ok'
