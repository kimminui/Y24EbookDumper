"""Serialized capture worker, run by the Mac app through mac/bridge.py."""

from collections import deque
from datetime import datetime
from pathlib import Path
from queue import Empty, Queue
from threading import Lock, Thread
from time import monotonic

import config
from core.transport import FridaTransport
from utils.diagnostics import DiagnosticCapture
from utils.epub import NotReady, build_epub


# The viewer decrypts every picture of a book within a third of a second of opening it, and never again while pages
# are turned: 286 pictures, 120 MB and over a thousand messages for one book. Whatever is refused here is lost until the
# book is opened again, so the limit only guards against running out of memory.
MAX_QUEUED_BYTES = 2 * 1024 ** 3


class CaptureController:
    def __init__(self, transport_factory=FridaTransport, analyzer=None, idle_seconds=3, metadata_poll_seconds=3):
        self._factory = transport_factory
        self._analyzer = analyzer
        self._idle_seconds = idle_seconds
        self._metadata_poll_seconds = max(.1, metadata_poll_seconds)
        self._commands = Queue()
        self._messages = Queue()
        self._events = deque(maxlen=3000)
        self._event_lock = Lock()
        self._state_lock = Lock()
        self._byte_lock = Lock()
        self._queued_bytes = 0
        self._overflow_seen = set()
        self._state = "stopped"
        self._features = {"pdf_enabled": False, "epub_enabled": False}
        self._epochs = {"pdf": 0, "epub": 0}
        self._transport = None
        self._capture = None
        self._last_capture = None
        self._diagnostic = False
        self._output_dir = config.OUTPUT_DIR
        self._capture_dir = "./captures"
        self._dirty = False
        self._structure_dirty = False
        self._changed_at = 0
        self._refreshed_at = 0
        self._last_report = None
        self._connection = 0
        self._shutdown = False
        self._close_requested = False
        self._notice = None
        self._tainted = set()
        self._known_paths = set()
        self._analysis_started = False
        self._analysis_warnings = set()
        self._thread = Thread(target=self._run, name="capture-core", daemon=True)
        self._thread.start()

    @property
    def is_running(self):
        with self._state_lock:
            return self._state in ("starting", "running", "stopping")

    def _emit(self, kind, **values):
        event = {"type": kind, **values}
        with self._event_lock:
            if kind == "structure":
                self._events = deque((item for item in self._events if item["type"] != "structure"), maxlen=3000)
            self._events.append(event)

    def poll_events(self):
        with self._event_lock:
            events = list(self._events)
            self._events.clear()
            return events

    def _log(self, feature, message, level="INFO"):
        self._emit("log", time=datetime.now().strftime("%H:%M:%S"), level=level, feature=feature, message=str(message))

    def _set_state(self, state, message=""):
        with self._state_lock:
            self._state = state
        self._emit("state", state=state, message=message)

    def start(self, pdf_enabled=True, epub_enabled=True, output_dir=None, capture_dir="./captures", diagnostic=False):
        if self._close_requested:
            return
        with self._state_lock:
            if self._state in ("starting", "running", "stopping"):
                return
            self._state = "starting"
        self._emit("state", state="starting", message="뷰어에 연결하는 중")
        self._commands.put(("start", (bool(pdf_enabled), bool(epub_enabled), output_dir or config.OUTPUT_DIR, capture_dir, diagnostic)))

    def set_features(self, pdf_enabled, epub_enabled):
        if not self._close_requested:
            self._commands.put(("features", (bool(pdf_enabled), bool(epub_enabled))))

    def stop(self):
        if not self._close_requested:
            self._commands.put(("stop", None))

    def inspect_capture(self, path, output_dir=None):
        if not self._close_requested:
            self._commands.put(("inspect", (str(path), output_dir)))

    def rebuild_capture(self, path, output_dir=None):
        if not self._close_requested:
            self._commands.put(("rebuild", (str(path), output_dir)))

    def close(self, timeout=5):
        if not self._close_requested:
            self._close_requested = True
            self._commands.put(("shutdown", None))
        self._thread.join(max(0, timeout))
        return not self._thread.is_alive()

    def _enqueue(self, token, message, data):
        with self._state_lock:
            if token != self._connection or self._state not in ("starting", "running", "stopping"):
                return
        size = len(data) if data else 0
        payload = message.get("payload", {})
        is_pdf = isinstance(payload, dict) and payload.get("format") == "pdf"
        is_stream = isinstance(payload, dict) and payload.get("event") in ("decrypted_data", "decryption_end")
        with self._byte_lock:
            # The legacy PDF path accepts a whole buffer of any size. Apply
            # the streaming queue budget only to EPUB; never truncate a PDF.
            if is_stream and not is_pdf and self._queued_bytes + size > MAX_QUEUED_BYTES:
                payload = payload if isinstance(payload, dict) else {}
                key = (token, payload.get("operation_id"), payload.get("feature_epoch"))
                if key not in self._overflow_seen:
                    self._overflow_seen.add(key)
                    self._commands.put(("overflow", key))
                return
            self._queued_bytes += size
            self._messages.put_nowait((token, message, data))

    def _ensure_capture(self):
        if self._capture is None:
            self._capture = DiagnosticCapture(self._capture_dir)
            self._last_capture = self._capture
            self._log("CORE", f"수집 폴더: {self._capture.directory.resolve()}")
        return self._capture

    def _analyze(self, path, records=None, report=None, loading=None, output_dir=None):
        if self._analyzer is None:
            from core.structure import StructureAnalyzer
            self._analyzer = StructureAnalyzer()
        self._analyzer.output_dir = Path(self._output_dir if output_dir is None else output_dir)
        if Path(path).is_file():
            snapshot = self._analyzer.analyze_epub(path)
        else:
            snapshot = self._analyzer.analyze(path, records=records, report=report, loading_operations=loading)
        self._emit("structure", snapshot=snapshot)
        for warning in snapshot.get("warnings", []):
            if warning not in self._analysis_warnings:
                self._log("EPUB", warning, "WARNING")
        self._analysis_warnings = set(snapshot.get("warnings", []))
        return snapshot

    def _connect(self, options):
        pdf, epub, self._output_dir, self._capture_dir, self._diagnostic = options
        self._capture = None
        self._dirty = self._structure_dirty = False
        self._last_report = None
        self._tainted.clear()
        self._overflow_seen.clear()
        self._notice = None
        self._known_paths.clear()
        self._analysis_started = False
        self._analysis_warnings.clear()
        self._connection += 1
        token = self._connection
        try:
            transport = self._factory()
            self._transport = transport
            response = transport.attach(
                lambda message, data: self._enqueue(token, message, data),
                lambda *reason: self._commands.put(("detached", (token, reason))),
                pdf or self._diagnostic, epub or self._diagnostic,
            )
            expected = (pdf or self._diagnostic, epub or self._diagnostic)
            if (response.get("pdf_enabled"), response.get("epub_enabled")) != expected:
                raise RuntimeError("후킹 스위치 상태가 요청과 일치하지 않습니다.")
            self._epochs = {"pdf": response.get("pdf_epoch", 0), "epub": response.get("epub_epoch", 0)}
            self._features = {"pdf_enabled": pdf, "epub_enabled": epub}
            self._emit("features", **self._features)
            self._set_state("running", "뷰어 연결됨")
            self._log("CORE", "뷰어 연결 완료")
            self._log("PDF", "감지 활성화" if pdf else "감지 비활성화")
            self._log("EPUB", "감지 활성화" if epub else "감지 비활성화")
        except Exception as exc:
            self._stop_connection(error=str(exc))

    def _configure(self, pdf, epub):
        if self._transport is None:
            self._emit("features", **self._features)
            return
        old = dict(self._features)
        if self._transport:
            response = self._transport.configure(pdf or self._diagnostic, epub or self._diagnostic)
            expected = (pdf or self._diagnostic, epub or self._diagnostic)
            if (response.get("pdf_enabled"), response.get("epub_enabled")) != expected:
                raise RuntimeError("후킹 스위치 상태가 요청과 일치하지 않습니다.")
            self._epochs = {"pdf": response["pdf_epoch"], "epub": response["epub_epoch"]}
        self._features = {"pdf_enabled": pdf, "epub_enabled": epub}
        if old["epub_enabled"] and not epub:
            self._dirty = self._structure_dirty = False
            if self._capture and not self._diagnostic:
                self._capture.interrupt_open("epub_disabled", format="epub")
                # Publish one final snapshot so interrupted streams cease to
                # appear as loading. No periodic analysis runs while paused.
                self._refresh(allow_paused=True)
        elif epub and not old["epub_enabled"] and self._capture:
            self._structure_dirty = True
            self._dirty = bool(self._capture.snapshot_resources())
            self._changed_at = monotonic()
        for feature, value in (("pdf", pdf), ("epub", epub)):
            if old[feature + "_enabled"] != value:
                self._log(feature.upper(), "감지 활성화" if value else "감지 비활성화 (수집 결과 유지)")
        self._emit("features", **self._features)

    def _pdf(self, message, data):
        # Deliberately use the original one-buffer PDF handler. No Final wait,
        # buffering, assembly, deduplication, or alternative PDF detection.
        from extractors.yes24 import on_message
        try:
            if data:
                self._log("PDF", f"PDF 감지: {len(data):,} bytes")
            result = on_message(message, data, output_dir=self._output_dir)
            if result:
                self._emit("pdf", path=str(result), name=Path(result).name, size=Path(result).stat().st_size,
                           pages=None, status="saved", message="PDF 저장 완료")
                self._log("PDF", f"PDF 저장 완료: {result}")
        except Exception as exc:
            self._emit("pdf", path="", name="PDF", size=len(data or b""), pages=None, status="error", message=str(exc))
            self._log("PDF", f"PDF 저장 실패: {exc}", "ERROR")

    def _handle_message(self, message, data):
        if message.get("type") == "error":
            self._log("CORE", message.get("stack", message), "ERROR")
            return
        payload = message.get("payload")
        if message.get("type") != "send" or not isinstance(payload, dict):
            return
        if payload.get("event") == "hook_status":
            if payload.get("ready") is False:
                if self._transport:
                    self._stop_connection(error=payload.get("message", "후킹 실패"))
                else:
                    self._log("CORE", payload.get("message", "후킹 실패"), "ERROR")
            else:
                self._log("CORE", payload.get("message", ""))
            return
        format = payload.get("format", "epub")
        if format not in ("pdf", "epub"):
            return
        epoch = payload.get("feature_epoch", self._epochs[format])
        if epoch != self._epochs[format]:
            return
        if not self._features[format + "_enabled"] and not self._diagnostic:
            return
        if format == "pdf":
            if self._diagnostic and data:
                self._ensure_capture().save(data, payload)
            if self._features["pdf_enabled"]:
                self._pdf(message, data)
            return
        if payload.get("event") not in ("decrypted_data", "decryption_end"):
            return
        operation = payload.get("operation_id")
        with self._byte_lock:
            overflowed = (self._connection, operation, epoch) in self._overflow_seen
        if overflowed:
            self._mark_overflow(self._connection, operation, epoch)
        if (operation, epoch) in self._tainted:
            return
        capture = self._ensure_capture()
        record = capture.receive(payload, data)
        if self._features["epub_enabled"]:
            self._structure_dirty = True
            if record and "decryption_complete" in record:
                if record["end_reason"] == "final_success" and record["sequence_valid"]:
                    self._dirty = True
                    self._changed_at = monotonic()
                    self._log("EPUB", f"리소스 확보: {record['file']} ({record['size']:,} bytes)")
                else:
                    self._log("EPUB", f"리소스 미완료: {record['file']} ({record['end_reason']})", "WARNING")

    def _export(self):
        if not self._capture or not self._features["epub_enabled"]:
            return
        self._dirty = False
        try:
            self._capture.apply_book_title()
            report = build_epub(self._capture.directory, self._output_dir, self._capture.snapshot_resources())
            self._last_report = report
            self._emit("export", report=report)
            self._log("EPUB", f"EPUB 저장: {report['output']} (본문 {report['documents']}개)")
            self._structure_dirty = True
            self._notice = None
        except NotReady as exc:
            if str(exc) != self._notice:
                self._log("EPUB", f"생성 대기: {exc}")
                self._notice = str(exc)
        except Exception as exc:
            self._log("EPUB", f"EPUB 저장 실패: {exc}", "ERROR")

    def _mark_overflow(self, token, operation, epoch):
        if (token != self._connection or epoch != self._epochs["epub"]
                or (operation, epoch) in self._tainted):
            return
        self._tainted.add((operation, epoch))
        self._log("EPUB", "처리 큐가 가득 차서 일부를 받지 못했습니다. 뷰어에서 책을 닫았다가 다시 열어 주세요.", "ERROR")
        if self._capture and operation in self._capture.snapshot_loading():
            self._capture.receive({"event": "decryption_end", "operation_id": operation,
                                   "success": False, "reason": "queue_overflow",
                                   "capture_error": "입력 큐에서 데이터 유실"})
            self._structure_dirty = True

    def _refresh(self, allow_paused=False):
        if (not self._features["epub_enabled"] and not allow_paused) or not self._capture:
            return
        self._structure_dirty = False
        self._refreshed_at = monotonic()
        try:
            first = not self._analysis_started
            if first:
                self._log("EPUB", "구조 분석 시작")
            self._capture.apply_book_title()
            snapshot = self._analyze(self._capture.directory, self._capture.snapshot_resources(), self._last_report, self._capture.snapshot_loading())
            paths = {item["path"] for item in snapshot.get("items", [])}
            added = paths - self._known_paths
            if added:
                self._log("EPUB", f"새 구조 항목 {len(added)}개 확인 (현재 {len(paths)}개)")
            self._known_paths = paths
            if first:
                self._log("EPUB", "현재 수집 데이터의 구조 분석 완료 · 새 데이터 수신 시 갱신")
            self._analysis_started = True
        except Exception as exc:
            self._log("EPUB", f"구조 분석 실패: {exc}", "ERROR")

    def _stop_connection(self, error=None):
        if self._transport:
            self._set_state("stopping", "연결 종료 중")
        transport, self._transport = self._transport, None
        try:
            if transport:
                transport.detach()
        except Exception as exc:
            self._log("CORE", f"연결 해제 중 오류: {exc}", "WARNING")
        with self._byte_lock:
            overflows = list(self._overflow_seen)
        for key in overflows:
            try:
                self._mark_overflow(*key)
            except Exception as exc:
                self._log("EPUB", f"유실된 수집 종료 실패: {exc}", "ERROR")
        # Drain bytes already delivered before detach, preserving the legacy
        # one-buffer PDF save and completed EPUB messages on a normal stop.
        while True:
            try:
                token, message, data = self._messages.get_nowait()
            except Empty:
                break
            with self._byte_lock:
                self._queued_bytes -= len(data) if data else 0
            if not error and token == self._connection:
                try:
                    self._handle_message(message, data)
                except Exception as exc:
                    self._log("CORE", f"종료 중 수신 데이터 처리 실패: {exc}", "ERROR")
        if self._capture:
            try:
                self._capture.close()
                if not error:
                    if self._dirty:
                        self._export()
                self._refresh()
            except Exception as exc:
                self._log("CORE", f"수집 종료 중 오류: {exc}", "ERROR")
        self._features = {"pdf_enabled": False, "epub_enabled": False}
        self._emit("features", **self._features)
        self._dirty = self._structure_dirty = False
        if error:
            self._log("CORE", error, "ERROR")
            self._set_state("error", error)
        else:
            self._set_state("stopped", "연결 종료됨 · 기존 결과 유지")

    def _command(self, kind, value):
        if kind == "start":
            self._connect(value)
        elif kind == "features":
            try:
                self._configure(*value)
            except Exception as exc:
                self._log("CORE", f"스위치 변경 실패: {exc}", "ERROR")
                # A failed RPC may already have changed native state. Detach
                # rather than report an active detector without an ack.
                self._stop_connection(error=f"감지 상태를 확인할 수 없습니다: {exc}")
        elif kind == "stop":
            self._stop_connection()
        elif kind == "shutdown":
            try:
                self._stop_connection()
            finally:
                self._shutdown = True
        elif kind == "detached":
            token, reason = value
            if token == self._connection and self._transport:
                self._stop_connection(error=f"뷰어 연결이 끊겼습니다: {reason[0] if reason else 'unknown'}")
        elif kind == "overflow":
            self._mark_overflow(*value)
        elif kind in ("inspect", "rebuild"):
            path = value[0]
            try:
                self._log("EPUB", f"{'구조 분석' if kind == 'inspect' else 'EPUB 생성'} 시작: {path}")
                report = None
                if kind == "rebuild":
                    report = build_epub(path, value[1] or self._output_dir)
                    self._emit("export", report=report)
                self._analyze(path, report=report, output_dir=value[1] if kind == "inspect" else None)
                self._log("EPUB", "구조 분석 완료")
            except Exception as exc:
                self._log("EPUB", f"작업 실패: {exc}", "ERROR")

    def _run(self):
        while not self._shutdown:
            try:
                try:
                    command = self._commands.get_nowait()
                except Empty:
                    command = None
                if command:
                    if self._close_requested and command[0] not in ("shutdown", "overflow"):
                        continue
                    self._command(*command)
                    continue
                try:
                    token, message, data = self._messages.get(timeout=0.05)
                    with self._byte_lock:
                        self._queued_bytes -= len(data) if data else 0
                    if token == self._connection and self._transport:
                        self._handle_message(message, data)
                except Empty:
                    pass
                now = monotonic()
                if self._dirty and now - self._changed_at >= self._idle_seconds:
                    self._export()
                if (self._features["epub_enabled"] and self._capture and
                        ((self._structure_dirty and now - self._refreshed_at >= .5) or
                         now - self._refreshed_at >= self._metadata_poll_seconds)):
                    self._refresh()
            except Exception as exc:
                self._log("CORE", f"작업 오류: {exc}", "ERROR")

