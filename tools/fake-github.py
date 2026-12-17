#!/usr/bin/env python3
"""A local stand-in for the parts of the GitHub API the central publisher reads (tests only).

Usage: fake-github.py <state.json> <port-file>. Binds 127.0.0.1 on a free port and writes it to <port-file>. The state
file is re-read on every request, so a test can change answers between cases:
  {"json": {"/repos/o/r": {...}}, "raw": {"/path": "file"}, "redirect": {"/path": "/other"}, "log": "requests.log"}
Paths are matched without their query string. Every request is logged as "<path> auth=<yes|no>".
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

STATE, PORT_FILE = sys.argv[1], sys.argv[2]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def do_GET(self):
        state = json.load(open(STATE))
        path = urlsplit(self.path).path
        with open(state["log"], "a") as log:
            log.write(f"{path} auth={'yes' if self.headers.get('Authorization') else 'no'}\n")
        if path in state.get("redirect", {}):
            self.send_response(302)
            self.send_header("Location", state["redirect"][path])
            self.end_headers()
            return
        if path in state.get("json", {}):
            body, ctype = json.dumps(state["json"][path]).encode(), "application/json"
        elif path in state.get("raw", {}):
            body, ctype = open(state["raw"][path], "rb").read(), "application/octet-stream"
        else:
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


srv = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
open(PORT_FILE, "w").write(str(srv.server_address[1]))
srv.serve_forever()
