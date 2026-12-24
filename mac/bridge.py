"""JSON-lines bridge between the Mac app and the unchanged capture core.

stdin: one JSON command per line. stdout: one JSON event per line.
Closing stdin is the shutdown request, so the core also stops when the app dies.
"""
import base64
import json
import os
import sys
import threading
import time
from pathlib import Path, PurePath

PROTOCOL = 1
BOOK_INFO = Path(__file__).resolve().with_name("book_info.js")


def _default(value):
    if isinstance(value, (bytes, bytearray)):
        return base64.b64encode(value).decode("ascii")
    if isinstance(value, PurePath):
        return str(value)
    if isinstance(value, (set, frozenset)):
        return sorted(value)
    raise TypeError(type(value).__name__)


def with_book_names(transport, emit):
    """The core's own viewer connection, which also tells the title and author of a PDF book being opened."""
    def report(message, data=None):
        payload = message.get("payload") if message.get("type") == "send" else None
        if isinstance(payload, dict) and payload.get("event") == "book":
            emit({"type": "book", "title": payload.get("title") or "", "author": payload.get("author") or ""})
        elif not isinstance(payload, dict) or payload.get("event") == "book_error":
            why = (payload or {}).get("message") if isinstance(payload, dict) else message.get("description")
            emit({"type": "log", "time": time.strftime("%H:%M:%S"), "level": "WARNING", "feature": "PDF",
                  "message": f"PDF 제목을 읽지 못합니다. 저장은 그대로 됩니다: {why}"})

    class NamingTransport(transport):
        def attach(self, *args, **kwargs):
            response = super().attach(*args, **kwargs)
            try:
                # A script of its own in the same session: it goes away with it, and its failure costs only the title.
                self.book_script = self.session.create_script(BOOK_INFO.read_text(encoding="utf-8"))
                self.book_script.on("message", report)
                self.book_script.load()
            except Exception as exc:
                report({"type": "error", "description": f"{type(exc).__name__}: {exc}"})
            return response

    return NamingTransport


class Bridge:
    def __init__(self, controller, wire):
        self.controller = controller
        self._wire = wire
        self._lock = threading.Lock()
        self._cover = None
        self._done = threading.Event()

    def emit(self, event):
        line = json.dumps(self._slim(event), ensure_ascii=False, default=_default)
        with self._lock:
            try:
                self._wire.write(line + "\n")
                self._wire.flush()
            except (BrokenPipeError, ValueError):
                self._done.set()  # The app is gone; keep closing the core quietly.

    def _slim(self, event):
        """Snapshots repeat while gathering; send the cover image only when it changes."""
        if event.get("type") != "structure":
            return event
        snapshot = dict(event["snapshot"])
        cover = snapshot.get("cover")
        if isinstance(cover, dict) and cover.get("preview"):
            key = (snapshot.get("capture_dir"), hash(cover["preview"]))
            if key == self._cover:
                snapshot["cover"] = {**cover, "preview": None, "unchanged": True}
            self._cover = key
        return {**event, "snapshot": snapshot}

    def command(self, message):
        name = message["cmd"]
        if name == "start":
            self.controller.start(message["pdf"], message["epub"],
                                  output_dir=message["output"], capture_dir=message["captures"])
        elif name == "set_features":
            self.controller.set_features(message["pdf"], message["epub"])
        elif name == "stop":
            self.controller.stop()
        elif name == "inspect":
            self.controller.inspect_capture(message["path"], message["output"])
        elif name == "rebuild":
            self.controller.rebuild_capture(message["path"], message["output"])
        elif name == "bind_pdf":
            from utils.pdf_book import bind_pdf
            try:
                bind_pdf(message["path"], message["output"])
            except Exception as exc:
                self.emit({"type": "log", "level": "ERROR", "feature": "PDF", "message": f"PDF를 묶지 못했습니다: {type(exc).__name__}: {exc}"})
            else:
                self.emit({"type": "bound"})
        else:
            raise ValueError(f"unknown command: {name}")

    def _pump(self):
        while True:
            stopping = self._done.is_set()
            for event in self.controller.poll_events():
                self.emit(event)
            if stopping:
                return
            time.sleep(.05)

    def run(self, lines):
        pump = threading.Thread(target=self._pump, daemon=True)
        pump.start()
        self.emit({"type": "ready", "pid": os.getpid(), "protocol": PROTOCOL})
        clean = False
        try:
            for line in lines:
                try:
                    self.command(json.loads(line))
                except (ValueError, KeyError, TypeError, AttributeError) as exc:
                    self.emit({"type": "command_error", "message": f"{type(exc).__name__}: {exc}"})
        finally:
            clean = self.controller.close(timeout=15)
            self._done.set()
            pump.join(5)
            self.emit({"type": "bye", "clean": clean})
        return clean


def main():
    # Keep the protocol on a private descriptor: prints from the core go to stderr.
    wire = os.fdopen(os.dup(1), "w", encoding="utf-8")
    os.dup2(2, 1)
    sys.stdout = sys.stderr
    sys.path.insert(0, str(Path(sys.argv[1]).resolve()))
    from core.controller import CaptureController
    from core.transport import FridaTransport
    bridge = Bridge(None, wire)
    bridge.controller = CaptureController(transport_factory=with_book_names(FridaTransport, bridge.emit))
    clean = bridge.run(sys.stdin)
    sys.stderr.flush()
    os._exit(0 if clean else 1)  # A stuck native thread must not keep the process alive.


if __name__ == "__main__":
    main()
