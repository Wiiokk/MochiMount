"""Loopback-only directory MOVE fixture. Every DELETE, including an attempted cleanup, is counted."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import urlsplit

# Every scenario has one collection. The server initially lists it as empty and
# discloses a hidden, malformed or concurrent child on the Nth depth-1 request.
cases = {"before": 1, "baseline": 2, "parked": 3, "final": 4, "malformed": 1, "concurrent": 4,
         "vanished": 4, "timeout": 99}
directories = {case: {"name": "folder", "lists": 0, "deletes": 0, "moves": 0} for case in cases}


class ListingFixture(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code, body=""):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_PROPFIND(self):
        case, name = self.path.strip("/").split("/")
        state = directories[case]
        if name != state["name"]:
            return self.reply(404)
        folder = self.path.rstrip("/")
        row = (f'<d:response><d:href>{folder}/</d:href><d:propstat><d:prop>'
               '<d:resourcetype><d:collection/></d:resourcetype><d:getetag>"stable"</d:getetag>'
               '</d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>')
        if self.headers["Depth"] == "1":
            state["lists"] += 1
            if state["lists"] >= cases[case]:
                if case == "malformed":
                    row += '<d:response><d:status>HTTP/1.1 200 OK</d:status></d:response>'
                elif case == "concurrent":
                    row += (f'<d:response><d:href>{folder}/new.txt</d:href><d:propstat><d:prop>'
                            '<d:resourcetype/></d:prop><d:status>HTTP/1.1 200 OK</d:status>'
                            '</d:propstat></d:response>')
                else:
                    status = "404 Not Found" if case == "vanished" else "403 Forbidden"
                    row += (f'<d:response><d:href>{folder}/private.txt</d:href>'
                            f'<d:status>HTTP/1.1 {status}</d:status></d:response>')
        self.reply(207, f'<d:multistatus xmlns:d="DAV:">{row}</d:multistatus>')

    def do_MOVE(self):
        case, name = self.path.strip("/").split("/")
        parent, target = urlsplit(self.headers["Destination"]).path.strip("/").split("/")
        state = directories[case]
        if parent != case or state["name"] != name or self.headers["Overwrite"] != "F":
            return self.reply(412)
        state["name"] = target
        state["moves"] += 1
        self.reply(201)

    def do_DELETE(self):
        state = directories[self.path.strip("/").split("/")[0]]
        state["deletes"] += 1
        if self.path.startswith("/timeout/"):
            return self.reply(504)
        state["name"] = None
        self.reply(204)

    def do_GET(self):
        state = directories[self.path.strip("/").split("/")[0]]
        self.reply(200, "{name} {moves} {deletes} {lists}".format(**state))


with HTTPServer(("127.0.0.1", 0), ListingFixture) as server:
    print(server.server_port, flush=True)
    server.serve_forever()
