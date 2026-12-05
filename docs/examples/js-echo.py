"""HTTP origin for the ProxyCat JavaScript examples. Requires Python 3."""
from argparse import ArgumentParser
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class EchoHandler(BaseHTTPRequestHandler):
    def reply(self, content_type, body, headers=()):
        self.send_response(200)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for key, value in headers:
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path == "/preview":
            self.reply("application/json", b'{"title":"hello"}')
        else:
            self.send_error(404)

    def receive(self):
        try:
            size = int(self.headers.get("Content-Length", ""))
        except ValueError:
            self.send_error(411)
            return
        if not 0 <= size <= 1024 * 1024:
            self.send_error(413)
            return
        body = self.rfile.read(size)
        if self.command == "PUT" and self.path == "/saved":
            headers = [("X-Origin-Route", "PUT /saved")]
            if self.headers.get("X-Stage") == "saved":
                headers.append(("X-Origin-Stage", "saved"))
            self.reply("application/json", body, headers)
        elif self.command == "POST" and self.path == "/bytes":
            self.reply("application/octet-stream", body, [("X-Origin-Bytes", body[:16].hex(" "))])
        elif self.command == "POST" and self.path == "/echo":
            self.reply("text/plain; charset=utf-8", body)
        else:
            self.send_error(404)

    do_POST = do_PUT = receive


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--bind", default="127.0.0.1", help="address reachable by the test device")
    args = parser.parse_args()
    with ThreadingHTTPServer((args.bind, 8080), EchoHandler) as server:
        print(f"Listening on http://{args.bind}:8080", flush=True)
        try:
            server.serve_forever()
        except KeyboardInterrupt:
            pass
