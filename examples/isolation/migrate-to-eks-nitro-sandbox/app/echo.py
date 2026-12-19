# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""A tiny in-cluster echo service for the http-call script. GET anything, get a fixed JSON."""

import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

BODY = b'{"echo":"ok"}'


class Handler(BaseHTTPRequestHandler):
    def do_GET(self) -> None:
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(BODY)))
        self.end_headers()
        self.wfile.write(BODY)

    def log_message(self, *args: object) -> None:
        pass


if __name__ == "__main__":
    ThreadingHTTPServer((os.environ.get("POD_IP", "127.0.0.1"), 8080), Handler).serve_forever()
