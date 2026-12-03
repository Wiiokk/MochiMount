"""A loopback-only 123-style DAV fixture for ManagedUploadTests."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from hashlib import sha256
from threading import Lock
from urllib.parse import urlsplit, unquote
from xml.sax.saxutils import escape
import time

objects = {}
lag_reads = {}
deletes = {}
received = {}
lock = Lock()


def etag(data):
    return '"' + sha256(data).hexdigest() + '"'


class Handler(BaseHTTPRequestHandler):
    def resource(self):
        return unquote(urlsplit(self.path).path.rstrip("/"))

    def reply(self, status, data=b""):
        self.send_response(status)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_PROPFIND(self):
        key = self.resource()
        with lock:
            if key in lag_reads:
                lag_reads[key] -= 1
                if lag_reads[key] == 0:
                    del lag_reads[key]
                    objects.pop(key, None)
            data = objects.get(key)
        if data is None:
            return self.reply(404)
        size = len(data) + (1 if self.path.startswith("/bad-size/") else 0)
        tag = '"opaque"' if key.startswith("/stable-tag/") else etag(data)
        self.reply(207, f"""<d:multistatus xmlns:d="DAV:"><d:response>
          <d:href>{escape(self.path)}</d:href><d:propstat><d:prop><d:resourcetype/>
          <d:getcontentlength>{size}</d:getcontentlength><d:getetag>{tag}</d:getetag>
          </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat>
          </d:response></d:multistatus>""".encode())

    def do_PUT(self):
        # Like the observed 123 endpoint, this writes even when If-None-Match would fail.
        size = int(self.headers["Content-Length"])
        if self.path.startswith("/origin-slow/"):
            data = bytearray()
            while len(data) < size:
                chunk = self.rfile.read(min(65536, size - len(data)))
                if not chunk:
                    return
                data.extend(chunk)
                with lock:
                    received["slow"] = len(data)
                time.sleep(0.016)
            data = bytes(data)
        else:
            data = self.rfile.read(size)
        if self.resource().startswith("/put-timeout/"):
            return self.reply(504)
        with lock:
            objects[self.resource()] = data
        self.reply(201)

    def do_MOVE(self):
        source = self.resource()
        target = unquote(urlsplit(self.headers["Destination"]).path)
        with lock:
            if source.startswith("/race/"):
                objects.setdefault(target, b"concurrent writer")
            if target in objects and self.headers.get("Overwrite") == "F":
                return self.reply(500)
            objects[target] = objects.pop(source)
        if source.startswith("/lost-commit/"):
            return self.reply(504)
        self.reply(201)

    def do_DELETE(self):
        with lock:
            key = self.resource()
            deletes[key] = deletes.get(key, 0) + 1
            current = objects.get(key)
            condition = self.headers.get("If-Match")
            if condition and (current is None or condition != etag(current)):
                return self.reply(412)
            if key.startswith("/lag-delete/"):
                lag_reads[key] = 3
            else:
                objects.pop(key, None)
        self.reply(204)

    def do_GET(self):
        # Test assertions read only this synthetic fixture.
        with lock:
            if self.path == "/delete-count":
                return self.reply(200, str(deletes.get("/lag-delete/file", 0)).encode())
            if self.path == "/stage-count":
                return self.reply(200, str(sum("/.kcloud-upload-" in key for key in objects)).encode())
            if self.path == "/slow-count":
                return self.reply(200, str(received.get("slow", 0)).encode())
            value = objects.get(self.resource())
            if value and self.resource().startswith("/changes-during-get/"):
                objects[self.resource()] = b"z" * len(value)
        self.reply(404 if value is None else 200, value or b"")

    def log_message(self, *_):
        pass


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
