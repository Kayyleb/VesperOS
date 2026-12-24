#!/usr/bin/env python3
"""Send keys and commands to a QEMU's monitor (HMP). The install test uses it.

Usage: hmp.py SOCKET PID <<END    PID is QEMU's; without it there is nobody to wait for.
One request per line, in order:
  keys alt-n tab spc    QEMU's own key names
  text Some text        typed on a US keyboard, a key at a time
  do screendump x.png -f png
The requests come on standard input, so typed secrets are never in a command line, and no
message here repeats one, nor what the monitor says about it. The monitor answers these
commands only when something is wrong.
"""
import os
import socket
import sys
import time

NAMES = {" ": "spc", "-": "minus", ".": "dot", "/": "slash", "_": "shift-minus", "=": "equal"}


def key(char):
    if char.isascii() and (char.islower() or char.isdigit()):
        return char
    if char.isascii() and char.isupper():
        return "shift-" + char.lower()
    if char in NAMES:
        return NAMES[char]
    raise ValueError("a character it has no key for")


def commands(line):
    """The monitor's commands for one request, each with the seconds to wait after it."""
    kind, _, rest = line.partition(" ")
    if kind == "keys":
        return [("sendkey " + name, 0.15) for name in rest.split()]
    if kind == "text":  # Each key goes up before the next, Shift included.
        return [(f"sendkey {key(char)} 20", 0.05) for char in rest]
    if kind == "do":
        return [(rest, 0)]
    raise ValueError("a request it doesn't know")


def prompt(sock, seconds):
    """What it says until its next prompt, which must come in time however much it says."""
    deadline, said = time.monotonic() + seconds, b""
    while not said.endswith(b"\n(qemu) "):
        try:
            sock.settimeout(max(0.001, deadline - time.monotonic()))
            chunk = sock.recv(4096)
        except TimeoutError:
            chunk = b" "
        if time.monotonic() >= deadline:
            raise TimeoutError("no prompt from the monitor in time")
        if not chunk:
            raise ConnectionError("the monitor closed")
        said += chunk
    return said


def main():
    path, pid = sys.argv[1], int(sys.argv[2])
    todo = [command for line in sys.stdin.read().splitlines() for command in commands(line)]
    deadline = time.monotonic() + 10
    with socket.socket(socket.AF_UNIX) as sock:
        while True:
            try:
                sock.connect(path)
                break
            except (FileNotFoundError, ConnectionRefusedError):
                os.kill(pid, 0)
                if time.monotonic() >= deadline:
                    raise TimeoutError("no monitor") from None
                time.sleep(0.1)
        prompt(sock, 10)
        for command, pause in todo:
            sock.sendall(command.encode("ascii") + b"\n")
            # The first line repeats the command. A screenshot is written by the next prompt.
            _, _, answer = prompt(sock, 10).partition(b"\n")
            if answer.removesuffix(b"(qemu) ").strip():
                raise ValueError("the monitor refused a command")
            time.sleep(pause)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(f"hmp: {error}")
