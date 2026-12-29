# service.py
"""A private Search1 service and its out-of-band test controls."""
# Author: Kayyleb
# Created: 2026-12-18
# License: GPL-3.0-or-later
import json
import os
from pathlib import Path
import re
import time

import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

SEARCH = "org.vesper.Search"
IFACE = SEARCH + "1"
CONTROL = "org.vesper.SettingsTest"
WORK = Path(os.environ["SETTINGS_TEST_DIR"])
EVENTS = WORK / "events"
# While this file exists, the fake helper's no-argument read waits (see vesper-file-search).
HELPER_HOLD = WORK / "helper-hold"


def record(**fields):
    with EVENTS.open("a") as log:
        print(json.dumps(dict(time=time.monotonic(), **fields)), file=log)


def variant(value):
    if isinstance(value, bool):
        return dbus.Boolean(value)
    if isinstance(value, int):
        return dbus.UInt64(value)
    if isinstance(value, list):
        return dbus.Array(value, signature="s")
    return dbus.String(value)


def search_method(member, inputs="", output=""):
    # dbus-python uses the Python parameter list for introspection.
    def no_arg(self, success, failure, message):
        self.respond(message, success, failure)

    def one_arg(self, value, success, failure, message):
        self.respond(message, success, failure)

    fn = one_arg if inputs else no_arg
    fn.__name__ = member
    return dbus.service.method(IFACE, in_signature=inputs, out_signature=output,
                               message_keyword="message", async_callbacks=("success", "failure"))(fn)


class Search(dbus.service.Object):
    # The activation test re-exports this fixture on a new connection.
    SUPPORTS_MULTIPLE_CONNECTIONS = True

    Status = search_method("Status", output="a{sv}")
    Policy = search_method("Policy", output="a{sv}")
    UnwatchedFolders = search_method("UnwatchedFolders", output="as")
    UnreadDocuments = search_method("UnreadDocuments", output="a{sv}")
    SetEnabled = search_method("SetEnabled", "b")
    SetHidden = search_method("SetHidden", "b")
    SetRememberOpens = search_method("SetRememberOpens", "b")
    ForgetOpens = search_method("ForgetOpens")
    AddRoot = search_method("AddRoot", "s")
    AddExclude = search_method("AddExclude", "s")
    RemoveRoot = search_method("RemoveRoot", "s")
    RemoveExclude = search_method("RemoveExclude", "s")
    ResetPolicy = search_method("ResetPolicy")
    SetContent = search_method("SetContent", "b")
    SetContentSnippets = search_method("SetContentSnippets", "b")
    SetContentTypes = search_method("SetContentTypes", "as")
    AddContentExclude = search_method("AddContentExclude", "s")
    RemoveContentExclude = search_method("RemoveContentExclude", "s")
    ReadContentNow = search_method("ReadContentNow")
    Pause = search_method("Pause")
    Resume = search_method("Resume")
    Reindex = search_method("Reindex")

    def reset(self):
        self.policy = dict(enabled=True, hidden=True, remember_opens=False, roots=[], excludes=[],
                           content=False, content_types=["text", "office", "ebook", "html", "pdf"], content_snippets=True,
                           content_excludes=[], content_max_mb=1024)
        self.status = dict(state="current", entries=0, folders=0, unwatched=0, on_ac=False, idle=False,
                           content="off")
        self.unwatched = ["/unwatched"]
        self.unread = dict(paths=["/home/x/a.pdf", "/home/x/b.odt"], reasons=["locked", "no-text"], more=0, unnamed=0)
        self.errors = {}
        self.hold = ""
        self.pending = []

    def respond(self, message, success, failure):
        member = message.get_member()
        args = [bool(x) if isinstance(x, dbus.Boolean) else list(x) if isinstance(x, dbus.Array) else x
                for x in message.get_args_list()]
        record(member=member, args=args, signature=str(message.get_signature()),
               interface=message.get_interface(), path=message.get_path(),
               destination=message.get_destination())
        if member in self.errors:
            name, reason = self.errors[member]
            error = dbus.exceptions.DBusException(reason, name=name)
            reply = lambda: failure(error)
        else:
            result = []
            if member in ("Policy", "Status"):
                data = self.policy if member == "Policy" else self.status
                result = [{k: variant(v) for k, v in data.items()}]
            elif member == "UnwatchedFolders":
                result = [dbus.Array(self.unwatched, signature="s")]
            elif member == "UnreadDocuments":
                result = [{k: variant(v) for k, v in self.unread.items()}]
            elif member in ("SetEnabled", "SetHidden", "SetRememberOpens"):
                key = {"SetEnabled": "enabled", "SetHidden": "hidden", "SetRememberOpens": "remember_opens"}[member]
                self.policy[key] = args[0]
            elif member == "SetContent":
                self.policy["content"] = args[0]
                self.status["content"] = "waiting" if args[0] else "off"
            elif member == "SetContentSnippets":
                self.policy["content_snippets"] = args[0]
            elif member == "SetContentTypes":
                self.policy["content_types"] = args[0]
            elif member in ("Pause", "Resume"):
                self.status["state"] = "paused" if member == "Pause" else "current"
            reply = lambda: success(*result)
        # Capture the reply at call time. The test can release it at precisely
        # the point where the page has left or the helper has switched runners.
        if member == self.hold:
            self.pending.append(reply)
        else:
            reply()

    def release(self):
        self.hold = ""
        while self.pending:
            self.pending.pop(0)()


class Plasma(dbus.service.Object):
    """Plasma's desktop, as far as Settings asks it (tst_Appearance.qml, tst_Dock.qml). $SETTINGS_TEST_DIR/plasma
    has a line for each screen Plasma knows: the kind of wallpaper, a space, the picture. While there is a file
    plasma-stuck, it takes a picture and doesn't show it. Each change is a line in plasma-asked."""

    def screens(self):
        return [line.split(" ", 1) for line in (WORK / "plasma").read_text().splitlines()]

    @dbus.service.method("org.kde.PlasmaShell", in_signature="u", out_signature="a{sv}")
    def wallpaper(self, screen):
        if screen >= len(self.screens()):
            return dbus.Dictionary({}, signature="sv")  # as Plasma 6.3 does
        kind, picture = self.screens()[screen]
        return {"wallpaperPlugin": kind, "Image": picture, "FillMode": 2}

    @dbus.service.method("org.kde.PlasmaShell", in_signature="sa{sv}u", out_signature="")
    def setWallpaper(self, kind, values, screen):
        with (WORK / "plasma-asked").open("a") as asked:
            asked.write(f"{screen} {kind} {values['Image']}\n")
        now = self.screens()
        if screen >= len(now):
            return
        now[screen] = [kind, values["Image"]]
        if not (WORK / "plasma-stuck").exists():
            (WORK / "plasma").write_text("".join(f"{a} {b}\n" for a, b in now))


    @dbus.service.method("org.kde.PlasmaShell", in_signature="s", out_signature="s")
    def evaluateScript(self, script):
        """The Dock page's script (tst_Dock.qml runs it for real): $SETTINGS_TEST_DIR/docks is what it prints.
        While there is a file docks-stuck, nothing changes. Each change is a line in docks-asked."""
        docks = json.loads((WORK / "docks").read_text())
        for key, value in re.findall(r"docks\.forEach\(dock => dock\.(location|height) = (.*?)\);", script):
            with (WORK / "docks-asked").open("a") as asked:
                asked.write(f"{key} {value}\n")
            if not (WORK / "docks-stuck").exists():
                docks = [{**dock, key: json.loads(value)} for dock in docks]
            # As Plasma with Vesper's style: no panel is thinner than its edges.
            docks = [{**dock, "height": max(dock["height"], 48 if dock["location"] == "bottom" else 28)} for dock in docks]
        (WORK / "docks").write_text(json.dumps(docks))
        return json.dumps(docks)

    @dbus.service.method("org.freedesktop.DBus.Properties", in_signature="ssv", out_signature="",
                         message_keyword="message")
    def Set(self, interface, name, value, message):
        if message.get_signature() != "ssv":
            raise dbus.DBusException("no such method", name="org.freedesktop.DBus.Error.UnknownMethod")
        with (WORK / "docks-asked").open("a") as asked:
            asked.write(f"{interface} {name} {bool(value)}\n")


class Fixture(dbus.service.Object):
    # Use a separate connection so dropping the daemon really invalidates its
    # unique address. The out-of-band test controls stay available throughout.
    daemon = None

    def start_daemon(self):
        if self.daemon is None:
            self.daemon = dbus.SessionBus(private=True)
            # libdbus ends the process when a private bus connection is closed unless told
            # not to, and "drop" closes this one.
            self.daemon.set_exit_on_disconnect(False)
            search.add_to_connection(self.daemon, "/org/vesper/Search")
            self.daemon.request_name(SEARCH)

    @dbus.service.method(CONTROL, in_signature="", out_signature="")
    def Own(self):
        record(member="activate", args=[])
        self.start_daemon()

    @dbus.service.method(CONTROL, in_signature="s", out_signature="s")
    def Request(self, request):
        cmd = json.loads(request)
        if cmd.get("reset"):
            owner_queries.clear()
            HELPER_HOLD.unlink(missing_ok=True)
            search.release()
            self.start_daemon()
            EVENTS.write_text("")
            search.reset()
            (WORK / "helper.json").write_text("{}")
            (WORK / "choice").write_text("baloo")
        if "helper" in cmd:
            (WORK / "helper.json").write_text(json.dumps(cmd["helper"]))
        if "choice" in cmd:
            (WORK / "choice").write_text(cmd["choice"])
        search.policy.update(cmd.get("policy", {}))
        search.status.update(cmd.get("status", {}))
        # An older daemon: it doesn't have these keys.
        for key in cmd.get("without", []):
            search.policy.pop(key, None)
            search.status.pop(key, None)
        if "errors" in cmd:
            search.errors = cmd["errors"]
        if "unread" in cmd:
            search.unread = dict(cmd["unread"])
        if "unwatched" in cmd:
            search.unwatched = list(cmd["unwatched"])
        if "hold" in cmd:
            search.hold = cmd["hold"]
        if cmd.get("holdHelper"):
            HELPER_HOLD.touch()
        if cmd.get("release"):
            HELPER_HOLD.unlink(missing_ok=True)
            search.release()
        if cmd.get("drop"):
            search.remove_from_connection(self.daemon, "/org/vesper/Search")
            self.daemon.close()
            self.daemon = None
        return json.dumps(dict(owner=self.daemon.get_unique_name() if self.daemon else "", home=os.environ["HOME"],
                               ownerQueries=owner_queries, events=[json.loads(line) for line in EVENTS.read_text().splitlines()]))


DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
# A dedicated observer can see the request addressed to the bus daemon. The
# Search object itself sees only calls sent to one of its own two addresses.
owner_queries = []
observer = dbus.SessionBus(private=True)
observer.add_match_string("type='method_call',eavesdrop='true',destination='org.freedesktop.DBus',"
                          "interface='org.freedesktop.DBus',member='GetNameOwner',arg0='org.vesper.Search'")


def observe(connection, message):
    if message.get_member() == "GetNameOwner" and message.get_args_list() == [SEARCH]:
        owner_queries.append(time.monotonic())


observer.add_message_filter(observe)
search = Search()
search.reset()
fixture = Fixture(bus, "/fixture")
bus.request_name(CONTROL)
(WORK / "plasma").write_text("org.kde.image \n")
plasma = Plasma(bus, "/PlasmaShell")
bus.request_name("org.kde.plasmashell")
fixture.Request('{"reset": true}')
(WORK / "ready").touch()
GLib.MainLoop().run()
