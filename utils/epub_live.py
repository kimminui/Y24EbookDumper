"""Debounced EPUB export outside Frida's message callback."""

import logging
from threading import Condition, Thread
from time import monotonic

from utils.epub import NotReady, build_epub

_logger = logging.getLogger(__name__)


class LiveEpubExporter:
    def __init__(self, capture, output_dir, idle_seconds=3):
        self.capture = capture
        self.output_dir = output_dir
        self.idle_seconds = idle_seconds
        self._condition = Condition()
        self._hashes = set()
        self._version = 0
        self._handled = 0
        self._changed_at = 0
        self._stopping = False
        self._last_notice = None
        self._thread = Thread(target=self._run, name="epub-export", daemon=True)
        self._thread.start()

    def notify(self, record):
        if record.get("end_reason") != "final_success" or not record.get("sequence_valid"):
            return
        with self._condition:
            if record["sha256"] in self._hashes or self._stopping:
                return
            self._hashes.add(record["sha256"])
            self._version += 1
            self._changed_at = monotonic()
            self._condition.notify()

    def _export(self):
        try:
            previous = self.capture.directory
            self.capture.apply_book_title()
            if previous != self.capture.directory:
                _logger.info("수집 폴더 이름 변경: %s", self.capture.directory)
            records = self.capture.snapshot_resources()
            report = build_epub(self.capture.directory, self.output_dir, records)
            _logger.info(
                "EPUB 갱신: %s (본문 %d개, 이미지 %d개, 미연결 참조 %d개, 미확인 목차 %d개)",
                report["output"], report["documents"], report["images"],
                len(report["missing_references"]), len(report["missing_navigation"]),
            )
            if report["source_opf"]:
                _logger.info("원본 OPF 적용: 본문 %d/%d 연결, 표지 %s", report["expected_documents"] - len(report["missing_spine"]), report["expected_documents"], "연결됨" if report["cover_image"] else "미수집")
            self._last_notice = None
        except NotReady as exc:
            notice = str(exc)
            if notice != self._last_notice:
                _logger.info("EPUB 저장 대기: %s", notice)
                self._last_notice = notice
        except Exception:
            _logger.exception("EPUB 갱신 실패. 원본 리소스는 수집 폴더에 보존됩니다.")

    def _run(self):
        while True:
            with self._condition:
                while not self._stopping and self._version == self._handled:
                    self._condition.wait()
                if self._stopping:
                    pending = self._version != self._handled
                    break
                delay = self.idle_seconds - (monotonic() - self._changed_at)
                if delay > 0:
                    self._condition.wait(delay)
                    continue
                version = self._version
            self._export()
            with self._condition:
                self._handled = version
        if pending:
            self._export()

    def close(self):
        with self._condition:
            self._stopping = True
            self._condition.notify()
        self._thread.join()
