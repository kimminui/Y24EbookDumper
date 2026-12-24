"""Worker integration tests using real capture files and an inert transport."""

from io import BytesIO
from pathlib import Path
import tempfile
from threading import Event
import time
import unittest
from unittest.mock import patch
from zipfile import ZipFile

import pikepdf

from core.controller import CaptureController


class Transport:
    def __init__(self):
        self.flags = (False, False)
        self.epochs = [0, 0]
        self.fail_configure = False
        self.detached = False

    def attach(self, callback, detached, pdf_enabled, epub_enabled):
        self.callback = callback
        self.detached_callback = detached
        return self.configure(pdf_enabled, epub_enabled)

    def configure(self, pdf_enabled, epub_enabled):
        if self.fail_configure:
            raise RuntimeError("synthetic RPC failure")
        flags = (pdf_enabled, epub_enabled)
        self.epochs = [epoch + int(before != after)
                       for epoch, before, after in zip(self.epochs, self.flags, flags)]
        self.flags = flags
        return dict(pdf_enabled=pdf_enabled, epub_enabled=epub_enabled,
                    pdf_epoch=self.epochs[0], epub_epoch=self.epochs[1])

    def detach(self):
        self.detached = True

    def send(self, format="epub", data=None, **payload):
        payload = {"event": "decrypted_data", "format": format,
                   "feature_epoch": self.epochs[0 if format == "pdf" else 1], **payload}
        self.callback({"type": "send", "payload": payload}, data)


class Analyzer:
    def analyze(self, path, **kwargs):
        return dict(capture_dir=str(path), title="test", items=[], counts={},
                    known_total=False, progress=None)


class ControllerTests(unittest.TestCase):
    BODY = b'<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>Test</title></head><body><p>worker export test</p></body></html>'
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.root = Path(self.directory.name)
        self.transport = Transport()
        self.controller = CaptureController(lambda: self.transport, Analyzer(), idle_seconds=3600)
        self.events = []

    def tearDown(self):
        self.assertTrue(self.controller.close(timeout=5), "worker did not shut down")
        self.directory.cleanup()

    def until(self, predicate, timeout=4):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.events.extend(self.controller.poll_events())
            if predicate(self.events):
                return
            time.sleep(.01)
        self.fail(f"timed out; events: {self.events}")

    def start(self, pdf=True, epub=True):
        self.controller.start(pdf, epub, self.root / "output", self.root / "captures")
        self.until(lambda events: any(e.get("state") == "running" for e in events))

    def features(self, pdf, epub):
        self.events.clear()
        self.controller.set_features(pdf, epub)
        self.until(lambda events: any(e["type"] == "features" and
                   (e["pdf_enabled"], e["epub_enabled"]) == (pdf, epub) for e in events))

    def resource(self, operation="one", data=b"resource"):
        self.transport.send(operation_id=operation, stage="begin", chunk_index=0,
                            size=0, started_at_init=True)
        self.transport.send(data=data, operation_id=operation, stage="update",
                            chunk_index=1, size=len(data), started_at_init=True)
        self.transport.send(operation_id=operation, event="decryption_end", success=True,
                            reason="final_success", chunks=1)

    def test_pdf_saved_immediately_with_both_detectors_without_final(self):
        self.start()
        buffer = BytesIO()
        with pikepdf.new() as pdf:
            pdf.add_blank_page()
            pdf.save(buffer)
        data = buffer.getvalue()
        self.transport.send(format="pdf", data=data, stage="update", size=len(data))
        self.until(lambda events: any(e["type"] == "pdf" for e in events))
        event = next(e for e in self.events if e["type"] == "pdf")
        self.assertEqual(event["status"], "saved")
        with pikepdf.open(event["path"]) as pdf:
            self.assertEqual(len(pdf.pages), 1)
        self.assertFalse((self.root / "captures").exists())

    def test_pdf_above_stream_budget_is_forwarded_unchanged(self):
        self.start(pdf=True, epub=False)
        data = b"%PDF" + bytes(65 * 1024 * 1024)
        seen = []
        with patch("extractors.yes24.on_message", side_effect=lambda message, payload, **kw: seen.append(payload)):
            self.transport.send(format="pdf", data=data)
            self.until(lambda events: bool(seen))
        self.assertIs(seen[0], data)

    def test_independent_toggles_reject_old_epub_epoch_and_preserve_pdf(self):
        self.start()
        previous = self.transport.epochs[1]
        pdf_epoch = self.transport.epochs[0]
        self.features(True, False)
        self.features(True, True)
        self.assertEqual(self.transport.epochs[0], pdf_epoch)
        self.transport.callback({"type": "send", "payload": dict(
            event="decrypted_data", format="epub", feature_epoch=previous,
            operation_id="old", stage="update", size=3, chunk_index=1)}, b"old")
        self.resource(data=b"new data")
        self.until(lambda events: any("리소스 확보" in e.get("message", "") for e in events))
        capture = self.controller._capture
        records = capture.snapshot_resources()
        self.assertEqual(len(records), 1)
        self.assertEqual((capture.directory / records[0]["file"]).read_bytes(), b"new data")

    def test_disabling_epub_keeps_partial_bytes_and_pdf_enabled(self):
        self.start()
        self.transport.send(operation_id="partial", stage="begin", chunk_index=0, size=0)
        self.transport.send(operation_id="partial", data=b"kept", stage="update", chunk_index=1, size=4)
        self.until(lambda events: any(e["type"] == "structure" for e in events))
        capture = self.controller._capture
        self.features(True, False)
        record = capture.snapshot_resources()[0]
        self.assertFalse(record["decryption_complete"])
        self.assertEqual(record["end_reason"], "epub_disabled")
        self.assertEqual((capture.directory / record["file"]).read_bytes(), b"kept")
        self.assertEqual(self.transport.flags, (True, False))

    def test_both_off_do_not_create_capture(self):
        self.start(pdf=False, epub=False)
        self.resource()
        self.transport.send(format="pdf", data=b"%PDF ignored")
        self.events.clear()
        report_directory = self.root / "custom-reports"
        self.controller.inspect_capture(self.root, output_dir=report_directory)
        self.until(lambda events: any(e.get("message") == "구조 분석 완료" for e in events))
        self.assertEqual(self.controller._analyzer.output_dir, report_directory)
        self.assertEqual(self.controller._output_dir, self.root / "output")
        self.assertFalse(report_directory.exists())
        self.events.clear()
        self.controller.inspect_capture(self.root)
        self.until(lambda events: any(e.get("message") == "구조 분석 완료" for e in events))
        self.assertEqual(self.controller._analyzer.output_dir, self.root / "output")
        self.assertFalse((self.root / "captures").exists())
        self.assertFalse((self.root / "output").exists())

    def test_rpc_failure_disconnects_and_worker_remains_available(self):
        self.start()
        self.transport.fail_configure = True
        self.controller.set_features(False, True)
        self.until(lambda events: any(e.get("state") == "error" for e in events))
        self.assertFalse(self.controller.is_running)
        self.assertTrue(self.transport.detached)
        actual = [e for e in self.events if e["type"] == "features"][-1]
        self.assertFalse(actual["pdf_enabled"])
        self.assertFalse(actual["epub_enabled"])
        self.controller.inspect_capture(self.root)
        self.until(lambda events: any(e.get("message") == "구조 분석 완료" for e in events))

    def test_initial_feature_ack_mismatch_is_an_error(self):
        original = self.transport.attach
        def attach(*args):
            response = original(*args)
            response["pdf_enabled"] = False
            return response
        self.transport.attach = attach
        self.controller.start(True, True, self.root / "output", self.root / "captures")
        self.until(lambda events: any(e.get("state") == "error" for e in events))
        self.assertFalse(any(e.get("state") == "running" for e in self.events))
        self.assertTrue(self.transport.detached)
        # A connection adapter constructor must also leave "starting" on
        # failure so the window can retry rather than stay disabled forever.
        self.events.clear()
        def broken_factory():
            raise RuntimeError("synthetic adapter constructor failure")
        self.controller._factory = broken_factory
        self.controller.start()
        self.until(lambda events: any(e.get("state") == "error" for e in events))
        self.assertFalse(self.controller.is_running)
        self.assertTrue(any("constructor failure" in e.get("message", "") for e in self.events))

    def test_pdf_failure_does_not_end_capture(self):
        self.start()
        self.transport.send(format="pdf", data=b"%PDF invalid")
        self.until(lambda events: any(e["type"] == "pdf" and e["status"] == "error" for e in events))
        self.assertTrue(self.controller.is_running)
        self.resource()
        self.until(lambda events: any("리소스 확보" in e.get("message", "") for e in events))

    def test_stop_drains_delivered_resource_without_deleting_results(self):
        self.start()
        self.resource(data=b"delivered")
        self.controller.stop()
        self.until(lambda events: any(e.get("state") == "stopped" for e in events))
        capture = self.controller._capture
        records = capture.snapshot_resources()
        self.assertEqual(len(records), 1)
        self.assertTrue(records[0]["decryption_complete"])
        self.assertEqual((capture.directory / records[0]["file"]).read_bytes(), b"delivered")

    def test_queue_loss_finalizes_partial_as_error_and_ignores_remaining_tail(self):
        self.start()
        self.transport.send(operation_id="partial", stage="begin", chunk_index=0, size=0)
        self.transport.send(operation_id="partial", data=b"kept", stage="update", chunk_index=1, size=4)
        self.until(lambda events: any(e["type"] == "structure" for e in events))
        capture = self.controller._capture
        self.controller._commands.put(("overflow", (self.controller._connection, "partial", self.transport.epochs[1])))
        self.until(lambda events: any("처리 큐가 가득" in e.get("message", "") for e in events))
        self.transport.send(operation_id="partial", data=b"tail", stage="final", chunk_index=2, size=4)
        self.transport.send(operation_id="partial", event="decryption_end", success=True,
                            reason="final_success", chunks=2)
        self.controller.stop()
        self.until(lambda events: any(e.get("state") == "stopped" for e in events))
        records = capture.snapshot_resources()
        self.assertEqual(len(records), 1)
        self.assertEqual(records[0]["end_reason"], "queue_overflow")
        self.assertFalse(records[0]["sequence_valid"])
        self.assertEqual((capture.directory / records[0]["file"]).read_bytes(), b"kept")

    def test_pictures_arriving_at_once_during_analysis_are_all_kept(self):
        # Opening a book sends hundreds of pictures while the worker is busy analyzing.
        busy, go_on = Event(), Event()
        original = self.controller._analyzer.analyze
        def analyze(*args, **kwargs):
            busy.set()
            go_on.wait(10)
            return original(*args, **kwargs)
        self.controller._analyzer.analyze = analyze
        self.start()
        self.resource(data=b"first")
        self.assertTrue(busy.wait(5))
        for number in range(400):
            self.resource(data=b"%06d" % number, operation=f"picture-{number}")
        go_on.set()
        self.controller.stop()
        self.until(lambda events: any(e.get("state") == "stopped" for e in events))
        records = self.controller._capture.snapshot_resources()
        self.assertEqual(len(records), 401)
        self.assertTrue(all(r["sequence_valid"] for r in records))
        self.assertFalse(any("처리 큐" in e.get("message", "") for e in self.events))

    def test_data_beyond_the_memory_limit_is_reported_not_silently_dropped(self):
        self.start()
        with patch("core.controller.MAX_QUEUED_BYTES", 3):
            self.resource(data=b"too much")
        self.until(lambda events: any("처리 큐" in e.get("message", "") for e in events))
        capture = self.controller._capture
        self.assertEqual([r for r in capture.snapshot_resources() if r["end_reason"] == "final_success"] if capture else [], [])

    def test_source_inventory_refreshes_without_new_chunks_and_pauses_when_disabled(self):
        calls = []
        original = self.controller._analyzer.analyze
        def analyze(*args, **kwargs):
            calls.append(time.monotonic())
            return original(*args, **kwargs)
        self.controller._analyzer.analyze = analyze
        self.controller._metadata_poll_seconds = .1
        self.start()
        self.resource()
        self.until(lambda events: len(calls) >= 2)
        self.features(True, False)
        count = len(calls)
        time.sleep(.25)
        self.assertEqual(len(calls), count)

    def test_core_exports_real_epub_after_idle(self):
        self.controller._idle_seconds = .05
        self.start()
        self.resource(data=self.BODY)
        self.until(lambda events: any(e["type"] == "export" for e in events))
        report = next(e["report"] for e in self.events if e["type"] == "export")
        with ZipFile(report["output"]) as archive:
            self.assertIsNone(archive.testzip())
            self.assertIn(b"worker export test", archive.read("OEBPS/Text/capture-0001.xhtml"))

    def test_pausing_cancels_export_and_resume_uses_preserved_complete_data(self):
        self.controller._idle_seconds = .2
        self.start()
        self.resource(data=self.BODY)
        self.until(lambda events: any("리소스 확보" in e.get("message", "") for e in events))
        self.features(True, False)
        time.sleep(.3)
        self.assertFalse(list((self.root / "output").glob("*.epub")))
        self.features(True, True)
        self.until(lambda events: any(e["type"] == "export" for e in events))
        self.assertEqual(len(list((self.root / "output").glob("*.epub"))), 1)


if __name__ == "__main__":
    unittest.main()
