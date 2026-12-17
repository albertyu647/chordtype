"""Practice page server for ChordType: serves index.html, saves rounds, pauses the app while recording.

POST /pause   touch ~/Library/Application Support/ChordType/paused (the app ignores it after 90 s)
POST /resume  remove it
POST /save    append the JSON body to data/rounds.jsonl
"""
import json, os, time, atexit
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
DATA = HERE / "data"
DATA.mkdir(exist_ok=True)
PAUSED = Path.home() / "Library/Application Support/ChordType/paused"


def resume():
    PAUSED.unlink(missing_ok=True)


atexit.register(resume)


class H(SimpleHTTPRequestHandler):
    def __init__(self, *a, **k):
        super().__init__(*a, directory=str(HERE), **k)

    def log_message(self, fmt, *args):
        if "/pause" not in (args[0] if args else ""):
            super().log_message(fmt, *args)

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0) or 0))
        if self.path == "/pause":
            PAUSED.touch()
        elif self.path == "/resume":
            resume()
        elif self.path == "/save":
            rec = json.loads(body)
            rec["saved"] = int(time.time() * 1000)
            with open(DATA / "rounds.jsonl", "a") as f:
                f.write(json.dumps(rec) + "\n")
        else:
            self.send_error(404)
            return
        self.send_response(204)
        self.end_headers()


if __name__ == "__main__":
    port = int(os.environ.get("PORT", 8765))
    print(f"ChordType practice page on http://localhost:{port}", flush=True)
    try:
        ThreadingHTTPServer(("127.0.0.1", port), H).serve_forever()
    finally:
        resume()
