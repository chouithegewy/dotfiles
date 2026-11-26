"""Accept `curl -T file http://host:PORT/name` uploads into DEST.
Only simple names, max 32 MiB, never overwrites.
usage: python3 upload_server.py DEST [BIND_IP] [PORT]"""
import http.server
import os
import re
import sys

DEST = sys.argv[1]
BIND = sys.argv[2] if len(sys.argv) > 2 else "0.0.0.0"
PORT = int(sys.argv[3]) if len(sys.argv) > 3 else 8001
MAX = 32 * 1024 * 1024
os.makedirs(DEST, exist_ok=True)


class H(http.server.BaseHTTPRequestHandler):
    def do_PUT(self):
        name = os.path.basename(self.path)
        n = int(self.headers.get("Content-Length", "0"))
        if not re.fullmatch(r"[A-Za-z0-9._-]{1,64}", name) or not 0 < n <= MAX:
            self.send_response(400)
            self.end_headers()
            return
        path = os.path.join(DEST, name)
        if os.path.exists(path):
            self.send_response(409)
            self.end_headers()
            self.wfile.write(b"exists\n")
            return
        data = self.rfile.read(n)
        with open(path, "xb") as f:
            f.write(data)
        self.send_response(201)
        self.end_headers()
        self.wfile.write(b"saved\n")
        print(f"saved {path} ({n} bytes)", flush=True)


http.server.HTTPServer((BIND, PORT), H).serve_forever()
