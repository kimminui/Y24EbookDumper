"""Frida connection adapter, kept independent of GUI and export logic."""

import json
from pathlib import Path

from utils.process import find_pid_by_name

HOOK_PATH = Path(__file__).resolve().parents[1] / "hooks" / "yes24.js"


class FridaTransport:
    def __init__(self):
        self.session = None
        self.script = None
        self.pid = None

    def attach(self, on_message, on_detached, pdf_enabled, epub_enabled):
        import frida

        self.pid = find_pid_by_name("YES24_eBook")
        if self.pid is None:
            raise RuntimeError("YES24_eBook 프로세스를 찾을 수 없습니다. 뷰어를 먼저 실행해 주세요.")
        try:
            self.session = frida.attach(self.pid)
            self.session.on("detached", on_detached)
            options = json.dumps({"pdf": pdf_enabled, "epub": epub_enabled})
            source = "var Y24_OPTIONS = " + options + ";\n" + HOOK_PATH.read_text(encoding="utf-8")
            self.script = self.session.create_script(source)
            self.script.on("message", on_message)
            self.script.load()
            return self.configure(pdf_enabled, epub_enabled)
        except Exception:
            try:
                self.detach()
            except Exception:
                # A disappearing process can also make cleanup fail. Keep
                # the original attach/load error as the reported cause.
                pass
            raise

    def configure(self, pdf_enabled, epub_enabled):
        if self.script is None:
            raise RuntimeError("뷰어에 연결되지 않았습니다.")
        return self.script.exports_sync.configure(bool(pdf_enabled), bool(epub_enabled))

    def detach(self):
        session, self.session = self.session, None
        self.script = None
        if session is not None:
            session.detach()
