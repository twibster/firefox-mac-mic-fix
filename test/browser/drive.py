"""Drive a throwaway Zen/Firefox instance over Marionette, Firefox's built-in automation protocol.

Optionally installs an extension, opens the test page, waits for it to report "done", then quits the browser.

usage: python3 -I drive.py <marionette-port> <url> <report-file> <timeout-s> [<xpi-path> <permanent|temporary>]
"""
import json
import socket
import sys
import time


class Marionette:
    def __init__(self, port, wait=60.0):
        deadline = time.time() + wait
        while True:
            try:
                self.sock = socket.create_connection(("127.0.0.1", port), timeout=5)
                self.sock.settimeout(120)
                self.buf = b""
                self.hello = self._read()
                break
            except (OSError, ValueError):
                if time.time() > deadline:
                    raise
                time.sleep(0.3)
        self.last_id = 0

    def _more(self):
        chunk = self.sock.recv(65536)
        if not chunk:
            raise OSError("connection closed")
        self.buf += chunk

    def _read(self):
        # Wire format: <decimal length>:<json>
        while b":" not in self.buf:
            self._more()
        head, _, _ = self.buf.partition(b":")
        size = int(head)
        start = len(head) + 1
        while len(self.buf) < start + size:
            self._more()
        body = self.buf[start:start + size]
        self.buf = self.buf[start + size:]
        return json.loads(body.decode("utf-8"))

    def cmd(self, name, params=None):
        self.last_id += 1
        payload = json.dumps([0, self.last_id, name, params or {}]).encode("utf-8")
        self.sock.sendall(str(len(payload)).encode("ascii") + b":" + payload)
        while True:
            msg = self._read()
            if msg[0] == 1 and msg[1] == self.last_id:
                if msg[2]:
                    raise RuntimeError("%s failed: %s" % (name, msg[2].get("message", msg[2])))
                return msg[3]


def main():
    port, url, report, timeout = int(sys.argv[1]), sys.argv[2], sys.argv[3], float(sys.argv[4])
    xpi, install_mode = (sys.argv[5], sys.argv[6]) if len(sys.argv) > 6 else (None, None)

    m = Marionette(port)
    m.cmd("WebDriver:NewSession", {})
    if xpi:
        try:
            r = m.cmd("Addon:Install", {"path": xpi, "temporary": install_mode == "temporary"})
            print("driver: extension installed (%s): %s" % (install_mode, r.get("value")))
        except RuntimeError as e:
            print("driver: %s install refused: %s" % (install_mode, e))
            if install_mode == "temporary":
                raise
            r = m.cmd("Addon:Install", {"path": xpi, "temporary": True})
            print("driver: extension installed (temporary, as a fallback): %s" % r.get("value"))

    m.cmd("WebDriver:Navigate", {"url": url})
    deadline = time.time() + timeout
    finished = False
    while time.time() < deadline:
        with open(report) as f:
            text = f.read()
        if '"step":"done"' in text or '"step":"error"' in text:
            finished = True
            break
        time.sleep(0.5)
    print("driver: page %s" % ("finished" if finished else "TIMED OUT"))
    try:
        m.cmd("Marionette:Quit", {"flags": ["eForceQuit"]})
    except Exception:
        pass
    return 0 if finished else 1


if __name__ == "__main__":
    sys.exit(main())
