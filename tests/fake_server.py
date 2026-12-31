#!/usr/bin/env python3
"""Fake Notify / WAHA endpoint for the tests. Usage: fake_server.py <dir> <port>.

<dir>/mode selects the answer: ok, suppressed, html, or an HTTP status.
Every POST is appended to <dir>/requests as one JSON line.
"""
import json
import pathlib
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

root = pathlib.Path(sys.argv[1])


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("content-length", 0))).decode()
        with (root / "requests").open("a") as log:
            log.write(json.dumps({
                "path": self.path, "body": body,
                "auth": self.headers.get("authorization"),
                "request_id": self.headers.get("x-request-id"),
                "api_key": self.headers.get("x-api-key"),
            }) + "\n")
        mode = (root / "mode").read_text().strip() if (root / "mode").exists() else "ok"
        status, answer = {
            "ok": (202, '{"state":"sent"}'),
            "suppressed": (200, '{"state":"suppressed","window_s":3600}'),
            "html": (200, "<html></html>"),
        }.get(mode, None) or (int(mode), '{"error":{"code":"x"}}')
        self.send_response(status)
        self.end_headers()
        self.wfile.write(answer.encode())

    def log_message(self, *args):
        pass


HTTPServer(("127.0.0.1", int(sys.argv[2])), Handler).serve_forever()
