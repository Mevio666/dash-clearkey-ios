"""CDN finta: serve Tests/fixtures e risponde 401 senza lo User-Agent atteso."""
import functools, http.server, pathlib, sys


class Handler(http.server.SimpleHTTPRequestHandler):
    extensions_map = {".m3u8": "application/vnd.apple.mpegurl", ".ts": "video/mp2t", ".aac": "audio/aac"}

    def do_GET(self):
        if self.headers.get("User-Agent") != "FixtureUA/1.0":
            self.send_error(401)
            return
        super().do_GET()


root = pathlib.Path(__file__).resolve().parent.parent / "fixtures"
http.server.ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), functools.partial(Handler, directory=root)).serve_forever()
