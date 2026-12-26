#!/usr/bin/env python3
# llama-server.py
"""Loopback-only llama-server fixture. Each server publishes its own process record."""
# Author: Kayyleb
# Created: 2026-12-17
# License: GPL-3.0-or-later
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer


def option(name):
    return sys.argv[sys.argv.index(name) + 1]


def prompt(messages):
    return "<|im_start|>user\n" + messages[0]["content"] + "<|im_end|>\n<|im_start|>assistant\n"


class Handler(BaseHTTPRequestHandler):
    def reply(self, data, status=200, mime="application/json"):
        body = data if isinstance(data, bytes) else json.dumps(data).encode()
        self.send_response(status)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def authorized(self):
        if self.headers.get("Authorization") == "Bearer " + key:
            return True
        self.reply({"error": {"message": "authorization required"}}, 401)
        return False

    def do_GET(self):
        if self.path == "/health":
            self.reply({"status": "ok"})
        elif self.authorized():
            if self.path == "/props":
                self.reply({"default_generation_settings": {"n_ctx": int(option("-c"))},
                            "total_slots": int(option("-np"))})
            else:
                self.reply({}, 404)

    def do_POST(self):
        if not self.authorized():
            return
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if self.path == "/tokenize":
            self.reply({"tokens": list(map(ord, body["content"]))})
        elif self.path == "/detokenize":
            tokens = body["tokens"]
            if scenario == "lost" and len(tokens) > 6000:
                # Calibration and evaluation agree, but neither can reach the target.
                tokens = tokens[:6000]
            self.reply({"content": "".join(map(chr, tokens))})
        elif self.path == "/apply-template":
            self.reply({"prompt": prompt(body["messages"])})
        elif self.path == "/v1/embeddings":
            if scenario == "fallback":
                self.reply({"error": {"message":
                           "fixture failure opening /home/zzsentineluser/models/m.gguf"}}, 500)
            else:
                self.reply({"data": [{"embedding": [0.25, 0.75]} for _ in body["input"]]})
        elif self.path == "/v1/chat/completions":
            cache_n = 0 if body.get("cache_prompt") is False else 1
            if cache_n:
                self.reply({"error": {"message": "cache_prompt must be false"},
                            "timings": {"cache_n": cache_n}}, 400)
                return
            assert body.get("stream") is True
            n = body["max_tokens"] if body["ignore_eos"] else 1
            deltas = [{"role": "assistant"}]
            if body["chat_template_kwargs"]["enable_thinking"]:
                deltas.append({"reasoning_content": "considering"})
            deltas.extend({"content": " blue"} for _ in range(n))
            events = [{"choices": [{"delta": d}]} for d in deltas]
            events.append({"timings": {"cache_n": cache_n, "prompt_n": len(prompt(body["messages"])),
                                       "predicted_n": n, "prompt_per_second": 50,
                                       "predicted_per_second": 20}})
            stream = "".join("data: " + json.dumps(e) + "\n\n" for e in events)
            self.reply((stream + "data: [DONE]\n\n").encode(), mime="text/event-stream")
        else:
            self.reply({}, 404)


state = Path(os.environ["BENCH_STATE"])
scenario = os.environ["BENCH_SCENARIO"]
record = {"pid": os.getpid(), "argv": sys.argv, "key": os.environ.get("LLAMA_API_KEY")}
if "--list-devices" in sys.argv:
    (state / f"list-{os.getpid()}.json").write_text(json.dumps(record))
    print("Available devices:\n  Vulkan0: AMD GPU-12345678-1234-1234-1234-123456789abc"
          " (8192 MiB, 7934 MiB free)")
    sys.exit(0)

key = os.environ["LLAMA_API_KEY"]
assert key and option("--host") == "127.0.0.1", "missing key or non-loopback server"
device = option("--device")
if device == "none":
    print("offloaded 0/29 layers to GPU\nCPU_Mapped model buffer size = 32 MiB", flush=True)
else:
    if scenario == "fallback" and "--embedding" not in sys.argv:
        device = "Vulkan1"
    print(f"using device {device} (fixture)\noffloaded 29/29 layers to GPU\n"
          f"{device} model buffer size = 32 MiB", flush=True)

if scenario == "startup-error":
    (state / f"server-{os.getpid()}.json").write_text(json.dumps(record))
    print("fixture startup error with private detail", flush=True)
    sys.exit(1)

with HTTPServer(("127.0.0.1", int(option("--port"))), Handler) as server:
    print(f"srv  server_on_li: listening on http://127.0.0.1:{server.server_port}", flush=True)
    if scenario == "lost":
        (state / "end-browser").touch()
    if scenario == "interrupt":
        # Only the benchmark signals the child. Reap it so kill(0) is meaningful
        # even when PID 1 in a CI container doesn't collect orphaned zombies.
        child = subprocess.Popen([sys.executable, "-I", "-c", "import time; time.sleep(300)"])
        record["child"] = child.pid

        def terminated(*_):
            child.wait()
            sys.exit(0)

        signal.signal(signal.SIGTERM, terminated)
    target = state / f"server-{os.getpid()}.json"
    pending = target.with_suffix(".tmp")
    pending.write_text(json.dumps(record))
    pending.rename(target)
    server.serve_forever()
