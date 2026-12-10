from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import hashlib
import json


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 <= length <= 65536:
            self.send_error(413)
            return
        self.connection.settimeout(10)
        body = self.rfile.read(length)
        response = json.dumps({
            "bytes": len(body),
            "sha256": hashlib.sha256(body).hexdigest(),
        }).encode()
        self.send_response(200 if len(body) == length else 400)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", 18743), Handler).serve_forever()
