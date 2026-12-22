#!/usr/bin/env python3
"""Web server for the tests: serves a directory, plus a few paths that misbehave.

    /slow/...       answers after 5 seconds (for timeouts)
    /forbidden/...  403, as some storage services answer for a missing object
    /gone/...       410
Requests are logged to stderr like http.server does.
"""
import sys, time
from functools import partial
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer


class Handler(SimpleHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith("/slow/"):
            time.sleep(5)
            self.send_error(404)
        elif self.path.startswith("/forbidden/"):
            self.send_error(403)
        elif self.path.startswith("/gone/"):
            self.send_error(410)
        else:
            super().do_GET()


if __name__ == "__main__":
    port, directory = int(sys.argv[1]), sys.argv[2]
    server = ThreadingHTTPServer(("127.0.0.1", port), partial(Handler, directory=directory))
    server.daemon_threads = True
    server.serve_forever()
