"""Per-test loopback DAV endpoint for the local cache, without third-party dependencies."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from threading import Lock
from urllib.parse import urlsplit
import base64
import hashlib
import os
import time

state = {"version": 1, "gets": 0, "break_length": False, "ranges": []}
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
        if self.path == "/ranges":
            return self.reply(200, ",".join(map(str, state["ranges"])).encode())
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
            if self.path.startswith("/dav/resume"):
                self.ranged_body(body, v)
                return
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

    def ranged_body(self, body, version):
        request = self.headers.get("Range")
        offset = int(request[6:-1]) if request else 0
        with lock:
            state["ranges"].append(offset)
        partial = request and not self.path.endswith("ignore")
        start = offset if partial else 0
        self.send_response(206 if partial else 200)
        self.send_header("ETag", f'"v{version}"')
        if partial:
            advertised = offset + 1 if self.path.endswith("wrong-start") else offset
            self.send_header("Content-Range", f"bytes {advertised}-{len(body)-1}/{len(body)}")
        else:
            self.send_header("Content-MD5", base64.b64encode(hashlib.md5(body).digest()).decode())
        self.send_header("Content-Length", str(len(body) - start))
        self.end_headers()
        if (partial and self.path.endswith("corrupt")) or (self.path.endswith("bad-full") and len(state["ranges"]) > 1):
            body = bytes([version + 1]) * len(body)
        try:
            for i in range(start, len(body), 32768):
                self.wfile.write(body[i:i + 32768])
                time.sleep(0.012)
        except OSError:
            pass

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
