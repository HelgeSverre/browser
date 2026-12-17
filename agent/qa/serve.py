"""Serves agent/qa/pages on 127.0.0.1:8422. A missing .json path answers 404 with a JSON body."""

import functools
import http.server
import pathlib

PAGES = pathlib.Path(__file__).parent / "pages"


class Handler(http.server.SimpleHTTPRequestHandler):
    def send_error(self, code, message=None, explain=None):
        if code == 404 and self.path.split("?")[0].endswith(".json"):
            body = b'{"error":"not found","path":"%s","hints":["check the name",1,true]}' % self.path.encode()
            self.send_response(404)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        super().send_error(code, message, explain)

    def log_message(self, format, *args):
        print(self.address_string(), format % args, flush=True)


if __name__ == "__main__":
    handler = functools.partial(Handler, directory=str(PAGES))
    http.server.ThreadingHTTPServer(("127.0.0.1", 8422), handler).serve_forever()
