"""Per-test loopback DAV endpoint for the local cache, without third-party dependencies."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock
from urllib.parse import urlsplit
import os
import time

state = {"version": 1, "gets": 0, "break_length": False}
lock = Lock()


class Handler(BaseHTTPRequestHandler):
    def reply(self, code, body=b"", **headers):
        self.send_response(code)
        for name, value in headers.items():
            self.send_header(name.replace("_", "-"), value)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PROPFIND(self):
        if self.headers.get("Depth") != "0":
            return self.reply(400)
        with lock:
            v = state["version"]
        if self.path.startswith("/dav/"):
            size = "" if self.path.endswith("/unknown") else f"<d:getcontentlength>{1024 * 1024}</d:getcontentlength>"
            body = f"""<d:multistatus xmlns:d="DAV:"><d:response><d:href>{self.path}</d:href>
            <d:propstat><d:prop><d:resourcetype/>{size}
            <d:getetag>"v{v}"</d:getetag></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
            </d:response></d:multistatus>"""
            return self.reply(207, body.encode())
        self.reply(404)

    def do_GET(self):
        if self.path == "/gets":
            return self.reply(200, str(state["gets"]).encode())
        if self.path.startswith("/dav/"):
            with lock:
                v, broken = state["version"], state["break_length"]
                state["gets"] += 1
            if self.headers.get("Authorization") != "Basic Zml4dHVyZTpmaXh0dXJl" or self.headers.get("If-Match") != f'"v{v}"':
                return self.reply(403)
            if self.path.endswith("escaped"):
                self.send_response(307)
                self.send_header("Location", f"http://localhost:{self.server.server_port}/trap")
                self.end_headers()
                return
            body = bytes([v]) * (1024 * 1024 if not broken else 15)
            self.send_response(200)
            if not self.path.endswith("/unknown"):
                self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            try:
                if self.path.endswith(("slow", "/unknown")):
                    for start in range(0, len(body), 8192):
                        self.wfile.write(body[start:start + 8192])
                        time.sleep(0.03)
                else:
                    self.wfile.write(body)
            except OSError:
                pass
            return
        self.reply(404)

    def do_POST(self):
        with lock:
            if self.path == "/change":
                state["version"] += 1
            elif self.path == "/break-length":
                state["break_length"] = True
            else:
                return self.reply(404)
        self.reply(204)

    def log_message(self, *_):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
