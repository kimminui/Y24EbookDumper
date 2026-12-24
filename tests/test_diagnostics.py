import hashlib
import json
import tempfile
import unittest
from io import BytesIO
from zipfile import ZipFile

from utils.diagnostics import DiagnosticCapture, inspect_payload


def make_zip(entries):
    buffer = BytesIO()
    with ZipFile(buffer, "w") as archive:
        for name, content in entries.items():
            archive.writestr(name, content)
    return buffer.getvalue()


class DiagnosticTests(unittest.TestCase):
    def test_pdf_is_only_a_candidate(self):
        self.assertEqual(inspect_payload(b"%PDF-1.7\nfragment")["kind"], "pdf_candidate")

    def test_epub_identification(self):
        data = make_zip({"mimetype": "application/epub+zip", "META-INF/container.xml": "<container/>"})
        self.assertEqual(inspect_payload(data)["kind"], "epub_candidate")

    def test_generic_zip_is_not_epub(self):
        self.assertEqual(inspect_payload(make_zip({"chapter.xhtml": "hello"}))["kind"], "zip")
        wrong_type = make_zip({"mimetype": "application/zip", "META-INF/container.xml": ""})
        self.assertEqual(inspect_payload(wrong_type)["kind"], "zip")

    def test_truncated_zip_is_preserved_as_fragment(self):
        self.assertEqual(inspect_payload(b"PK\x03\x04partial")["kind"], "zip_fragment")

    def test_unknown_and_markup(self):
        self.assertEqual(inspect_payload(b"\x00\xff\x01")["kind"], "unknown")
        self.assertEqual(inspect_payload(b" \n<?xml version='1.0'?>")["kind"], "markup_candidate")

    def test_capture_preserves_bytes_order_duplicates_and_sessions(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            other = DiagnosticCapture(directory)
            self.assertNotEqual(capture.directory, other.directory)
            payloads = [b"PK\x03\x04partial", b"\xff\x00tail", b"\xff\x00tail"]
            for payload in payloads:
                capture.save(payload)
            records = [json.loads(line) for line in (capture.directory / "manifest.jsonl").read_text().splitlines()]
            self.assertEqual([r["sequence"] for r in records], [1, 2, 3])
            for record, payload in zip(records, payloads):
                self.assertEqual((capture.directory / record["file"]).read_bytes(), payload)
                self.assertEqual(record["size"], len(payload))
                self.assertEqual(record["sha256"], hashlib.sha256(payload).hexdigest())

    def test_capture_joins_update_and_final_by_operation_and_checks_order(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            operation = "0x1234:0"
            capture.receive({"event": "decrypted_data", "operation_id": operation, "context": "0x1234", "started_at_init": True, "chunk_index": 0, "size": 0, "stage": "begin"})
            capture.receive({"event": "decrypted_data", "operation_id": operation, "context": "0x1234", "started_at_init": True, "chunk_index": 1, "size": 5, "stage": "update"}, b"hello")
            capture.receive({"event": "decrypted_data", "operation_id": operation, "context": "0x1234", "started_at_init": True, "chunk_index": 2, "size": 6, "stage": "final"}, b" world")
            record = capture.receive({"event": "decryption_end", "operation_id": operation, "context": "0x1234", "success": True, "reason": "final_success", "chunks": 2})
            self.assertTrue(record["decryption_complete"])
            self.assertEqual(record["update_bytes"], 5)
            self.assertEqual(record["final_bytes"], 6)
            self.assertEqual((capture.directory / record["file"]).read_bytes(), b"hello world")
            self.assertTrue(record["sequence_valid"])

    def test_capture_marks_failed_final_and_invalid_chunk_sequence_incomplete(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            operation = "0x1234:1"
            capture.receive({"event": "decrypted_data", "operation_id": operation, "context": "0x1234", "started_at_init": True, "chunk_index": 0, "size": 0, "stage": "begin"})
            capture.receive({"event": "decrypted_data", "operation_id": operation, "context": "0x1234", "started_at_init": True, "chunk_index": 2, "size": 4, "stage": "update"}, b"data")
            record = capture.receive({"event": "decryption_end", "operation_id": operation, "context": "0x1234", "success": False, "reason": "final_failed", "chunks": 1})
            self.assertFalse(record["decryption_complete"])
            self.assertFalse(record["sequence_valid"])
            self.assertEqual((capture.directory / record["file"]).read_bytes(), b"data")
            for number, ending in enumerate((
                {"chunks": 2}, {"chunks": 1, "capture_error": "output read failed"}, {"chunks": 1}
            )):
                with self.subTest(ending=ending):
                    operation = f"summary:{number}"
                    capture.receive({"event": "decrypted_data", "operation_id": operation,
                                     "chunk_index": 1, "size": 4, "stage": "update"}, b"data")
                    record = capture.receive({"event": "decryption_end", "operation_id": operation,
                                              "success": True, "reason": "final_success", **ending})
                    self.assertEqual(record["sequence_valid"], number == 2)
                    # Missing Init remains independent from sequence integrity.
                    self.assertFalse(record["decryption_complete"])

    def test_capture_stop_keeps_open_stream_incomplete(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            operation = "0x1234:2"
            capture.receive({"event": "decrypted_data", "operation_id": operation, "context": "0x1234", "started_at_init": True, "chunk_index": 0, "size": 0, "stage": "begin"})
            capture.receive({"event": "decrypted_data", "operation_id": operation, "context": "0x1234", "started_at_init": True, "chunk_index": 1, "size": 7, "stage": "update"}, b"pending")
            capture.close()
            records = [json.loads(line) for line in (capture.directory / "resources.jsonl").read_text().splitlines()]
            self.assertFalse(records[0]["decryption_complete"])
            self.assertEqual(records[0]["end_reason"], "capture_stopped_before_final")


if __name__ == "__main__":
    unittest.main()
