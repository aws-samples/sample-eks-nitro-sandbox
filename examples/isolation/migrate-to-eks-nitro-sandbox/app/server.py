# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""tool-runner: runs one script from a fixed set and records how long it took.

POST /run {"script": "<id>"}  run the script in a subprocess and return its duration
GET  /runs                    the last results and a count per script, from memory
GET  /healthz                 200 when the process is up (no token needed, for the probes)

Every path except /healthz needs the header "Authorization: Bearer <token>". The token is
the content of the file named by TOKEN_FILE, which a Secret volume provides.

The script ids are the keys of SCRIPTS. A request can only pick one of them: nothing from
the request reaches a command line, a path or an environment variable.

Results live in memory (the last MAX_RECORDS) and, one JSON line each, in the container log.
They are gone when the pod goes. That is enough for this sample, which reads the log.
"""

import collections
import contextlib
import hmac
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

SCRIPT_DIR = os.environ.get("SCRIPT_DIR", "/app/scripts")
WORK_DIR = os.environ.get("WORK_DIR", "/work")
RUNTIME_NAME = os.environ.get("RUNTIME_NAME", "unknown")
MAX_PARALLEL = int(os.environ.get("MAX_PARALLEL", "4"))
MAX_RECORDS = int(os.environ.get("MAX_RECORDS", "5000"))
BIND_ADDRESS = os.environ.get("POD_IP", "127.0.0.1")  # the pod IP, set by the Deployment
MAX_BODY = 1024

# script id -> timeout in seconds. The script file is SCRIPT_DIR/<id>.sh.
SCRIPTS = {
    "git-clone": 60,
    "pip-install": 60,
    "small-build": 60,
    "file-write": 60,
    "http-call": 60,
}

slots = threading.BoundedSemaphore(MAX_PARALLEL)
records: collections.deque[dict[str, Any]] = collections.deque(maxlen=MAX_RECORDS)
records_lock = threading.Lock()


def read_token() -> bytes:
    """The token is a file from a Secret volume, so it is not in the pod's env."""
    token = Path(os.environ["TOKEN_FILE"]).read_text(encoding="utf-8").strip()
    if not token:
        raise SystemExit("TOKEN_FILE is empty")
    return token.encode()


def run_script(script_id: str) -> tuple[datetime, float, int]:
    """Run one script. Returns (started_at, duration_ms, exit_code)."""
    workdir = tempfile.mkdtemp(prefix="run-", dir=WORK_DIR)
    env = {
        "PATH": "/usr/local/bin:/usr/bin:/bin",
        "HOME": workdir,
        "TMPDIR": workdir,
        "ECHO_HOST": os.environ.get("ECHO_HOST", ""),
        "ECHO_PORT": os.environ.get("ECHO_PORT", "8080"),
    }
    started = datetime.now(UTC)
    t0 = time.perf_counter()
    proc = subprocess.Popen(
        ["/bin/sh", str(Path(SCRIPT_DIR) / f"{script_id}.sh")],
        cwd=workdir,
        env=env,
        start_new_session=True,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    # wait(timeout=...) polls with sleeps of up to 50 ms, which would round every duration up.
    # A timer kills the process group instead, and wait() blocks until the child exits.
    timed_out = threading.Event()

    def kill() -> None:
        timed_out.set()
        with contextlib.suppress(ProcessLookupError):
            os.killpg(proc.pid, signal.SIGKILL)

    timer = threading.Timer(SCRIPTS[script_id], kill)
    timer.start()
    code = proc.wait()
    timer.cancel()
    if timed_out.is_set():
        code = 124
    duration_ms = (time.perf_counter() - t0) * 1000
    shutil.rmtree(workdir, ignore_errors=True)
    return started, duration_ms, code


def record(script_id: str, started: datetime, duration_ms: float, code: int) -> None:
    row = {
        "runtime": RUNTIME_NAME,
        "script": script_id,
        "started_at": started.isoformat(),
        "duration_ms": round(duration_ms, 2),
        "exit_code": code,
    }
    with records_lock:
        records.append(row)
    log(json.dumps(row))


def log(line: str) -> None:
    """Write one line to the container log (stdout) and flush it."""
    sys.stdout.write(line + "\n")
    sys.stdout.flush()


class Handler(BaseHTTPRequestHandler):
    server_version = "tool-runner"
    timeout = 30  # seconds a client may hold a connection without sending a request

    token = b""  # set in main()

    def log_message(self, fmt: str, *args: object) -> None:  # one line per request on stdout
        log(f"{self.address_string()} {fmt % args}")

    def reply(self, status: int, body: dict[str, Any]) -> None:
        data = json.dumps(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authorized(self) -> bool:
        header = self.headers.get("Authorization", "")
        if not header.startswith("Bearer "):
            return False
        return hmac.compare_digest(header[len("Bearer ") :].encode(), self.token)

    def do_GET(self) -> None:
        if self.path == "/healthz":
            self.reply(200, {"status": "ok", "runtime": RUNTIME_NAME})
            return
        if not self.authorized():
            self.reply(401, {"error": "unauthorized"})
            return
        if self.path != "/runs":
            self.reply(404, {"error": "not found"})
            return
        with records_lock:
            rows = list(records)
        counts = collections.Counter(row["script"] for row in rows)
        self.reply(
            200,
            {
                "runtime": RUNTIME_NAME,
                "count": len(rows),
                "per_script": dict(counts),
                "last": rows[-20:],
            },
        )

    def do_POST(self) -> None:
        if not self.authorized():
            self.reply(401, {"error": "unauthorized"})
            return
        if self.path != "/run":
            self.reply(404, {"error": "not found"})
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= MAX_BODY:
                raise ValueError("bad length")
            script_id = json.loads(self.rfile.read(length)).get("script")
        except (ValueError, AttributeError):
            self.reply(400, {"error": 'send JSON like {"script": "git-clone"}'})
            return
        if not isinstance(script_id, str) or script_id not in SCRIPTS:
            self.reply(400, {"error": "unknown script", "scripts": sorted(SCRIPTS)})
            return
        with slots:
            started, duration_ms, code = run_script(script_id)
        record(script_id, started, duration_ms, code)
        status = 200 if code == 0 else 500
        self.reply(
            status, {"script": script_id, "exit_code": code, "duration_ms": round(duration_ms, 2)}
        )


if __name__ == "__main__":
    Handler.token = read_token()
    ThreadingHTTPServer((BIND_ADDRESS, 8080), Handler).serve_forever()
