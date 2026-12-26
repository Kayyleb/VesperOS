# process_records.py
"""Track long-lived fixture processes independently of the benchmark registry."""
# Author: Kayyleb
# Created: 2026-12-17
# License: GPL-3.0-or-later
import json
import os
from pathlib import Path
import subprocess
import sys


def identity(pid):
    if sys.platform.startswith("linux"):
        try:
            # comm may contain spaces and closing parentheses. starttime is field 22.
            return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[19]
        except FileNotFoundError:
            return None
    # Darwin's sys/proc_info.h ends struct proc_bsdinfo with the two uint64_t
    # start-time fields (seconds and microseconds). No process-list parsing.
    import ctypes
    import struct
    buf = ctypes.create_string_buffer(1024)
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
    size = libproc.proc_pidinfo(pid, 3, ctypes.c_uint64(0), buf, len(buf))  # PROC_PIDTBSDINFO
    if size >= 16:
        return list(struct.unpack_from("=QQ", buf, size - 16))
    return None


def observe_children(state):
    original = subprocess.Popen

    class Observed(original):
        record = None

        def __init__(self, argv, *args, **kwargs):
            super().__init__(argv, *args, **kwargs)
            if not isinstance(argv, (tuple, list)):
                return
            if "http.server" in argv:
                kind = "pages"
            elif any(str(a).startswith("--user-data-dir=") for a in argv):
                kind = "browser"
            elif "--port" in argv:
                kind = "llama"
            elif Path(sys.argv[0]).name == "llama-server":
                kind = "helper"
            else:
                return
            # Popen owns this child and it has not been reaped, so its PID is still reserved.
            data = {"kind": kind, "pid": self.pid, "identity": identity(self.pid)}
            self.record = Path(state) / f"{kind}-{self.pid}.live"
            tmp = self.record.with_suffix(".tmp-record")
            tmp.write_text(json.dumps(data))
            tmp.replace(self.record)

        def retire(self):
            if self.record is not None and self.returncode is not None:
                self.record.replace(self.record.with_suffix(".exited"))
                self.record = None

        def wait(self, *args, **kwargs):
            status = super().wait(*args, **kwargs)
            self.retire()
            return status

        def poll(self):
            status = super().poll()
            self.retire()
            return status

    subprocess.Popen = Observed
