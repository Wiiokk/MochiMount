"""A loopback-only 123-style DAV fixture for ManagedUploadTests."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from hashlib import sha256
from threading import Lock
from urllib.parse import urlsplit, unquote, quote
from xml.sax.saxutils import escape
import time

objects = {}
lag_reads = {}
deletes = {}
received = {}
lock = Lock()
update_root = "/folder-update/Project"
update_folders = {update_root, update_root + "/nested", update_root + "/cloud-only"}
update_reads = []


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

    def list_update_folder(self, path):
        with lock:
            if path not in update_folders and path not in objects:
                return self.reply(404)
            keys = [path]
            if self.headers.get("Depth") == "1":
                keys.extend(k for k in [*update_folders, *objects] if k.rpartition("/")[0] == path)
            rows = []
            for key in keys:
                props = ("<d:resourcetype><d:collection/></d:resourcetype>" if key in update_folders else
                         f'<d:resourcetype/><d:getcontentlength>{len(objects[key])}</d:getcontentlength>'
                         '<d:getetag>"opaque"</d:getetag>')
                rows.append(f"<d:response><d:href>{escape(quote(key))}</d:href><d:propstat><d:prop>{props}"
                            "</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>")
        self.reply(207, ('<d:multistatus xmlns:d="DAV:">' + "".join(rows) + '</d:multistatus>').encode())

    def do_MKCOL(self):
        key = self.resource()
        with lock:
            if key in update_folders or key in objects:
                return self.reply(405)
            if key.rpartition("/")[0] not in update_folders:
                return self.reply(409)
            update_folders.add(key)
        self.reply(201)

    def do_PROPFIND(self):
        key = self.resource()
        if key.startswith(update_root):
            return self.list_update_folder(key)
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
        if self.path.startswith("/late-size/") and ".kcloud-upload-" in self.path:
            with lock:
                received["metadata"] = received.get("metadata", 0) + 1
                if received["metadata"] == 1:
                    size = 0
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
        if self.resource().startswith("/incomplete-put/"):
            with lock:
                received["put-400"] = received.get("put-400", 0) + 1
                if received["put-400"] == 1:
                    return self.reply(400)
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
            if source.endswith("/park-race.bin") and target.rpartition("/")[2].startswith("MochiMount-Recovery-"):
                objects[source] = b"x" * len(objects[source])
            objects[target] = objects.pop(source)
            if target == "/enhanced-corrupt/report" and "/.kcloud-edit-" in source:
                objects[target] = b"x" * len(objects[target])
        if source.startswith("/lost-commit/"):
            return self.reply(504)
        self.reply(201)

    def do_DELETE(self):
        with lock:
            key = self.resource()
            deletes[key] = deletes.get(key, 0) + 1
            current = objects.get(key)
            condition = self.headers.get("If-Match")
            tag = '"opaque"' if key.startswith(update_root) else (etag(current) if current is not None else None)
            if condition and condition != tag:
                return self.reply(412)
            if key.startswith("/lag-delete/"):
                lag_reads[key] = 3
            else:
                objects.pop(key, None)
        self.reply(204)

    def do_GET(self):
        # Test assertions read only this synthetic fixture.
        with lock:
            if self.path == "/update-read-count":
                return self.reply(200, str(len(update_reads)).encode())
            if self.resource().startswith(update_root):
                update_reads.append(self.resource())
            if self.path == "/delete-count":
                return self.reply(200, str(deletes.get("/lag-delete/file", 0)).encode())
            if self.path == "/count-backups":
                return self.reply(200, str(sum("/MochiMount-Recovery-" in key for key in objects)).encode())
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
