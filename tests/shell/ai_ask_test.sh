#!/bin/sh
# ai_ask_test.sh
#
# vesper-ai-ask with a stand-in for the model's service: what the model gets, how the answer comes back
# piece by piece, how a question ends, and that nobody reads another app's answer. The bus itself and
# its systemd unit are tried on Debian (tests/packages/vesper-ai.sh).
#
# Author: Kayyleb
# Created: 2026-12-30
# License: GPL-3.0-or-later
set -eu
cd "$(dirname "$0")/../.."
fail() { echo "FAIL: $*" >&2; exit 1; }
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

WORK=$work python3 - <<'PY' || fail 'vesper-ai-ask'
import datetime, importlib.machinery, importlib.util, json, os, re, socket, sys, threading, time, unittest
from pathlib import Path
from unittest import mock

sys.dont_write_bytecode = True
loader = importlib.machinery.SourceFileLoader("tool", "src/vesper-ai/usr/libexec/vesper-ai-ask")
tool = importlib.util.module_from_spec(importlib.util.spec_from_loader("tool", loader))
loader.exec_module(tool)
UNITS = Path("src/vesper-ai/usr/lib/systemd/user")


def until(what, seconds=10):
    end = time.monotonic() + seconds
    while not (found := what()):
        if time.monotonic() > end:
            raise AssertionError("it never happened")
        time.sleep(0.005)
    return found


def piece(text=None, why=None):
    return b"data: " + json.dumps({"choices": [{"delta": {"content": text}, "finish_reason": why}]}).encode() + b"\n\n"


class Service:
    """The model's service. Each connection is one question; the test says what it sends when."""

    def __init__(self, place):
        self.here = socket.socket(socket.AF_UNIX)
        self.here.bind(str(place))
        self.here.listen()
        self.here.settimeout(10)
        self.links = []

    def close(self):
        for link in (self.here, *self.links):
            link.close()

    def take(self):
        link, _ = self.here.accept()
        self.links.append(link)
        link.settimeout(10)

        def more():
            got = link.recv(65536)
            assert got, "the question ended in the middle"
            return got
        request = b""
        while b"\r\n\r\n" not in request:
            request += more()
        head, body = request.split(b"\r\n\r\n", 1)
        length = int(re.search(rb"(?i)content-length: (\d+)", head)[1])
        while len(body) < length:
            body += more()
        return link, head.decode(), json.loads(body)

    def stream(self):
        link, head, body = self.take()
        link.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n")
        return link


def send(link, *pieces):
    for one in pieces:
        link.sendall(b"%x\r\n%s\r\n" % (len(one), one))


class Ask(unittest.TestCase):
    def setUp(self):
        # One for each test: a question stopped before it was connected would reach the next one's.
        self.place = Path(os.environ["WORK"]) / self.id().split(".test_")[1][:20]
        self.service = Service(self.place)
        self.addCleanup(self.service.close)
        self.desk = tool.Desk(self.place)
        self.addCleanup(lambda: [self.desk.leave(app) for app, _ in list(self.desk.questions)])

    def read(self, start=0, app=":1.5", name="a"):
        """Ask for what is new, and look as the timer does until it is there."""
        got = []
        self.desk.read(app, name, start, lambda *found: got.append(found))

        def there():
            if not got:
                self.desk.look()
            return got
        return until(there)[0]

    def test_what_the_model_gets(self):
        self.desk.ask(":1.5", "a", "  Why is the sky blue?\n")
        link, head, body = self.service.take()
        self.assertEqual(head.split("\r\n")[0], "POST /v1/chat/completions HTTP/1.1")
        self.assertEqual(set(body), {"stream", "max_tokens", "temperature", "top_p", "messages"})
        self.assertIs(body["stream"], True)
        self.assertEqual(body["max_tokens"], 700)
        self.assertIn("connection: close", head.lower())
        self.assertGreater(self.desk.questions[":1.5", "a"].link.gettimeout(), 300)  # longer than loading may take
        said, question = body["messages"]
        self.assertEqual(question, {"role": "user", "content": "Why is the sky blue?"})
        self.assertEqual((said["role"], said["content"]),
                         ("system", tool.INSTRUCTION.format(date=datetime.date.today().strftime("%A, %Y-%m-%d"))))
        # Nothing about the person or the computer.
        for private in (os.environ.get("USER") or "?!", os.path.expanduser("~"), socket.gethostname()):
            self.assertNotIn(private, json.dumps(body))

    def test_the_answer_comes_piece_by_piece(self):
        self.desk.ask(":1.5", "a", "Hello?")
        link = self.service.stream()
        send(link, b": ping\n\n", piece("\n Good "), piece(None))
        self.assertEqual(self.read(), ("Good ", 5, "answering", ""))
        send(link, piece("morn"), piece("ing. \U0001f305"))
        text, at = "Good ", 5
        while len(text) < 14:
            new, at, state, _ = self.read(at)
            self.assertEqual(state, "answering")
            text += new
        self.assertEqual((text, at), ("Good morning. \U0001f305", 15))
        send(link, piece("", "stop"), b"data: [DONE]\n\n")
        self.assertEqual(self.read(at), ("", 15, "done", ""))
        self.assertEqual(self.read(), (text, 15, "done", ""))  # again, from the start

    def test_a_piece_cut_anywhere_and_several_at_once(self):
        self.desk.ask(":1.5", "a", "?")
        link = self.service.stream()
        whole = piece("één ") + piece("twee") + b'data: {"choices": [], "usage": {}}\n\n' + piece(None, "length")
        for at in range(0, len(whole), 7):
            send(link, whole[at:at + 7])
        until(lambda: self.desk.questions[":1.5", "a"].state == "cut")
        self.assertEqual(self.read(), ("één twee", 8, "cut", ""))

    def test_nothing_new_for_ten_seconds(self):
        self.desk.ask(":1.5", "a", "?")
        got = []
        self.desk.read(":1.5", "a", 0, lambda *found: got.append(found))
        now = time.monotonic()
        with mock.patch.object(tool.time, "monotonic", lambda: now + 9.5):
            self.desk.look()
            self.assertEqual(got, [])
        with mock.patch.object(tool.time, "monotonic", lambda: now + 10.5):
            self.desk.look()
        self.assertEqual(got, [("", 0, "waiting", "")])
        self.assertLess(tool.WAIT, 25)

    def test_an_app_that_no_longer_reads(self):
        self.desk.ask(":1.5", "a", "?")
        link = self.service.stream()
        send(link, piece("Hm"))
        self.read()
        now = time.monotonic()
        with mock.patch.object(tool.time, "monotonic", lambda: now + 14):
            self.assertTrue(self.desk.look())
        with mock.patch.object(tool.time, "monotonic", lambda: now + 16):
            self.assertFalse(self.desk.look())
        self.assertEqual(link.recv(9), b"")  # The model hears that nobody wants the rest.

    def test_stop(self):
        self.desk.ask(":1.5", "a", "?")
        link = self.service.stream()
        got = []
        self.desk.read(":1.5", "a", 0, lambda *found: got.append(found))
        self.desk.stop(":1.5", "a")
        self.assertEqual(link.recv(9), b"")
        self.assertEqual(got, [("", 0, "failed", "gone")])
        self.assertEqual(self.read(3), ("", 3, "failed", "gone"))
        self.assertFalse(self.desk.look())
        self.desk.stop(":1.5", "a")  # Twice is no mistake.

    def test_stop_before_there_is_a_connection(self):
        question = tool.Question("?", self.place)
        question.stop()
        question.run()
        link, _ = self.service.here.accept()
        link.settimeout(5)
        self.assertEqual(link.recv(9), b"")

    def test_a_new_question_ends_the_earlier_one(self):
        self.desk.ask(":1.5", "a", "first")
        self.desk.ask(":1.9", "a", "another app's")
        links = {}
        for _ in range(2):
            link, _, body = self.service.take()
            links[body["messages"][1]["content"]] = link
        self.desk.ask(":1.5", "b", "second")
        self.assertEqual(links["first"].recv(9), b"")
        self.assertEqual(set(self.desk.questions), {(":1.9", "a"), (":1.5", "b")})
        self.desk.leave(":1.9")
        self.assertEqual(links["another app's"].recv(9), b"")
        self.assertEqual(set(self.desk.questions), {(":1.5", "b")})

    def test_another_app_can_neither_read_nor_stop(self):
        self.desk.ask(":1.5", "a", "?")
        self.assertEqual(self.read(app=":1.6"), ("", 0, "failed", "gone"))
        self.desk.stop(":1.6", "a")
        self.assertIn((":1.5", "a"), self.desk.questions)

    def test_two_reads_at_once(self):
        self.desk.ask(":1.5", "a", "?")
        link = self.service.stream()
        first = []
        self.desk.read(":1.5", "a", 0, lambda *found: first.append(found))
        send(link, piece("Yes"))
        self.assertEqual(self.read(), ("Yes", 3, "answering", ""))
        self.assertEqual([f[1:2] + f[3:] for f in first], [(0, "")])

    def test_failures(self):
        def refused(body, status=b"503 Service Unavailable"):
            link = self.service.take()[0]
            link.sendall(b"HTTP/1.1 " + status + b"\r\nContent-Length: %d\r\n\r\n" % len(body) + body)
            link.close()

        def broken(link, *pieces):
            send(link, *pieces)
            link.close()

        for reason, what in {
            "low_memory": lambda: refused(b'{"error": {"code": 503, "type": "low_memory", "message": "Private"}}'),
            "no_model": lambda: refused(b'{"error": {"code": 503, "type": "no_model", "message": ""}}'),
            "failed": lambda: refused(b'{"error": {"code": 500, "type": "strange", "message": ""}}', b"500 Oh"),
            "failed ": lambda: refused(b"<html>"),
            "failed  ": lambda: broken(self.service.stream()),
            "failed   ": lambda: broken(self.service.stream(), b'data: {"error": {"message": "x"}}\n\n'),
            "failed    ": lambda: broken(self.service.stream(), b"data: {nonsense\n\n"),
        }.items():
            with self.subTest(reason):
                self.desk.ask(":1.5", "a", "?")
                what()
                until(lambda: self.desk.questions[":1.5", "a"].state == "failed")
                self.assertEqual(self.read(), ("", 0, "failed", reason.strip()))
                self.assertEqual(self.desk.questions, {})  # Told once, and forgotten.
        self.desk.ask(":1.5", "a", "?")
        broken(self.service.stream(), piece("Half an ans"))
        until(lambda: self.desk.questions[":1.5", "a"].state == "failed")
        self.assertEqual(self.read(), ("Half an ans", 11, "failed", "broken"))

    def test_it_always_comes_to_an_end(self):
        for what in ({"socket.socket": OSError("too many open files")}, {"http.client.HTTPConnection": RecursionError()}):
            [(name, error)] = what.items()
            with self.subTest(name), mock.patch.object(getattr(tool, name.split(".")[0]) if "http" not in name else
                                                       tool.http.client, name.split(".")[-1], side_effect=error):
                self.desk.ask(":1.5", "a", "?")
                self.assertEqual(self.read()[2], "failed")

    def test_an_answer_without_end(self):
        self.desk.ask(":1.5", "a", "?")
        link = self.service.stream()
        for _ in range(21):
            send(link, piece("x" * 1000))
        until(lambda: self.desk.questions[":1.5", "a"].state == "cut")
        self.assertEqual(self.read()[1], 21000)
        self.desk.ask(":1.5", "a", "?")  # and a line without one
        link = self.service.stream()
        with mock.patch.object(tool, "LONGEST", 5000):
            send(link, b"data: {" + b"x" * 6000)
            until(lambda: self.desk.questions[":1.5", "a"].state == "failed")

    def test_a_long_answer_is_not_given_up(self):
        self.desk.ask(":1.5", "a", "?")
        now = time.monotonic()
        with mock.patch.object(tool.time, "monotonic", lambda: now + 14):
            got = []
            self.desk.read(":1.5", "a", 0, lambda *found: got.append(found))
            self.desk.questions[":1.5", "a"].text = "Yes"
            self.desk.look()
            self.assertEqual(got, [("Yes", 3, "answering", "")])
        with mock.patch.object(tool.time, "monotonic", lambda: now + 28):
            self.assertTrue(self.desk.look())
            self.desk.read(":1.5", "a", 9, lambda *found: got.append(found))  # beyond the end: nothing new
            self.assertTrue(self.desk.look())
            self.assertEqual(len(got), 1)
            self.desk.questions[":1.5", "a"].state = "done"
            self.desk.look()
            self.assertEqual(got[1], ("", 9, "done", ""))

    def test_ai_is_off(self):
        self.service.close()
        self.place.unlink()
        self.desk.ask(":1.5", "a", "?")
        self.assertEqual(self.read(), ("", 0, "failed", "off"))

    def test_a_question_that_is_too_long(self):
        self.desk.ask(":1.5", "a", "x" * 2001)
        self.assertEqual(self.read(), ("", 0, "failed", "too_long"))
        self.service.here.settimeout(0.2)
        self.assertRaises(TimeoutError, self.service.here.accept)
        self.service.here.settimeout(5)
        self.desk.ask(":1.5", "a", " " + "x" * 2000 + " ")
        self.assertEqual(self.service.take()[2]["messages"][1]["content"], "x" * 2000)

    def test_only_text_the_bus_and_the_screen_can_take(self):
        self.desk.ask(":1.5", "a", "?")
        link = self.service.stream()
        send(link, b'data: {"choices": [{"delta": {"content": "a\\u0000b\\u001b[1m\\ud83d c\\u00a0d\\n\\te\\u3000f"}, "finish_reason": "stop"}]}\n\n')
        until(lambda: self.desk.questions[":1.5", "a"].state == "done")
        self.assertEqual(self.read()[0], "ab[1m? c\u00a0d\n\te\u3000f")

    def test_nothing_is_printed(self):
        source = Path("src/vesper-ai/usr/libexec/vesper-ai-ask").read_text()
        self.assertEqual(re.findall(r"print\((.*)", source), ['f"vesper-ai-ask: somebody else has the name {NAME}", file=sys.stderr)'])

    def test_the_units(self):
        def unit(path):
            return [line for line in path.read_text().splitlines() if line and not line.startswith("#")]
        ask = unit(UNITS / "vesper-ai-ask.service")
        for line in ("BindReadOnlyPaths=%t/bus -%t/vesper-ai", "PartOf=vesper-ai.socket", "After=vesper-ai.socket", "BusName=" + tool.NAME,
                     "ExecStart=/usr/libexec/vesper-ai-ask", "PrivateNetwork=yes", "RestrictAddressFamilies=AF_UNIX",
                     "ProtectHome=tmpfs", "MemoryMax=256M", "LimitCORE=0", "NoNewPrivileges=yes"):
            self.assertIn(line, ask)
        self.assertNotIn("[Install]", ask)  # Only the bus starts it.
        self.assertFalse([line for line in ask if line.startswith(("Requisite", "Condition"))])  # The app would wait 25 s.
        self.assertEqual(unit(Path(f"src/vesper-ai/usr/share/dbus-1/services/{tool.NAME}.service")),
                         ["[D-BUS Service]", "Name=" + tool.NAME, "Exec=/bin/false", "SystemdService=vesper-ai-ask.service"])


unittest.main(verbosity=0)
PY
echo "ai_ask_test: ok"
