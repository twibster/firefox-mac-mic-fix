"""Tiny local server for the repro page: serves this directory, appends POST /report bodies to a file.

usage: python3 -I server.py <report-file> <port-file>
"""
import http.server
import os
import sys

ROOT = os.path.dirname(os.path.abspath(__file__))
REPORT = sys.argv[1]
PORT_FILE = sys.argv[2]


class Handler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=ROOT, **kwargs)

    def do_POST(self):
        if self.path != "/report":
            self.send_error(404)
            return
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(min(length, 65536)).decode("utf-8", "replace")
        with open(REPORT, "a") as f:
            f.write(body.replace("\n", " ") + "\n")
        self.send_response(204)
        self.end_headers()

    def log_message(self, *args):
        pass


server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
