#!/usr/bin/env python3
"""Serve the FLOP miner status file to Home Assistant (read-only).

GET /status -> www/status.json plus "age_s" and "stale" (no fresh collector run for > 180 s).
GET /health -> 200 "ok". Anything else -> 404. No writes, no other files.
"""
import json, os, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

FILE = os.environ.get("STATUS_FILE", "/www/status.json")
STALE_S = 180


class H(BaseHTTPRequestHandler):
    server_version = "flop-status/1"
    timeout = 10
    sys_version = ""

    def _send(self, code, body, ctype="application/json"):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype + "; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):  # noqa: N802
        path = self.path.split("?", 1)[0]
        if path == "/health":
            return self._send(200, "ok", "text/plain")
        if path != "/status":
            return self._send(404, '{"error":"not found"}')
        try:
            age = time.time() - os.stat(FILE).st_mtime
            with open(FILE) as f:
                d = json.load(f)
        except (OSError, ValueError):
            return self._send(503, json.dumps({"error": "status not available yet", "stale": True}))
        d["age_s"] = int(age)
        d["stale"] = age > STALE_S
        return self._send(200, json.dumps(d, ensure_ascii=False))

    def log_message(self, *a):  # keep container logs quiet
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 9100), H).serve_forever()
