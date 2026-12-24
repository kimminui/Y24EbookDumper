"""Preserve individual viewer messages for later format analysis."""

import hashlib
import json
from datetime import datetime, timezone
from io import BytesIO
from pathlib import Path
from threading import RLock
from uuid import uuid4
from zipfile import BadZipFile, ZipFile
import xml.etree.ElementTree as ET
from utils.book_names import rename_capture, session_info


def inspect_payload(data: bytes) -> dict:
    result = {"kind": "unknown", "size": len(data)}
    if data.startswith(b"%PDF"):
        result["kind"] = "pdf_candidate"
    elif data.startswith(b"PK\x03\x04"):
        result["kind"] = "zip_fragment"
        try:
            with ZipFile(BytesIO(data)) as archive:
                names = archive.namelist()
                result.update(kind="zip", entries=names)
                # Identification only: this is not full EPUB validation.
                if "mimetype" in names and "META-INF/container.xml" in names:
                    info = archive.getinfo("mimetype")
                    if info.file_size == 20 and archive.read(info) == b"application/epub+zip":
                        result["kind"] = "epub_candidate"
        except (BadZipFile, RuntimeError, NotImplementedError, OSError, ValueError) as exc:
            result["zip_error"] = str(exc)
    elif data.startswith(b"\xff\xd8\xff"):
        result.update(kind="jpeg_candidate", jpeg_has_eoi=b"\xff\xd9" in data)
    elif data.startswith(b"\x89PNG\r\n\x1a\n"):
        result["kind"] = "png_candidate"
    elif data.lstrip().startswith((b"@charset", b"@font-face")):
        result["kind"] = "css_candidate"
    elif data.lstrip().startswith((b"<?xml", b"<html", b"<!DOCTYPE", b"<package", b"<container")):
        result["kind"] = "markup_candidate"
        try:
            root = ET.fromstring(data)
            result.update(xml_valid=True, xml_root=root.tag)
        except ET.ParseError as exc:
            result.update(xml_valid=False, xml_error=str(exc))
    return result


class DiagnosticCapture:
    def __init__(self, output_dir: str):
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        self.directory = Path(output_dir) / f"{stamp}-{uuid4().hex[:8]}"
        self.directory.mkdir(parents=True, exist_ok=False)
        session_info(self.directory)
        self._sequence = 0
        self._lock = RLock()
        self._streams = {}
        self._resource_sequence = 0
        self._closed = False
        self._book_title = None
        self._title_applied = False

    def save(self, data: bytes, metadata=None) -> dict:
        with self._lock:
            self._sequence += 1
            name = f"{self._sequence:06d}.bin"
            # Keep bytes unchanged, including repeated payloads and fragments.
            (self.directory / name).write_bytes(data)
            record = {
                "sequence": self._sequence,
                "file": name,
                "received_at": datetime.now(timezone.utc).isoformat(),
                "sha256": hashlib.sha256(data).hexdigest(),
                **inspect_payload(data),
            }
            if metadata:
                record["source"] = metadata
            with (self.directory / "manifest.jsonl").open("a", encoding="utf-8") as manifest:
                manifest.write(json.dumps(record, ensure_ascii=False) + "\n")
            return record


    def receive(self, payload: dict, data=None):
        """Preserve chunks; assemble only messages sharing an operation ID."""
        with self._lock:
            if self._closed:
                return None
            event = payload.get("event")
            if event not in ("decrypted_data", "decryption_end"):
                return None
            operation = payload.get("operation_id")
            if operation is None:
                return self.save(data) if data else None
            if operation not in self._streams:
                self._resource_sequence += 1
                relative = f"resources/{self._resource_sequence:06d}.bin"
                path = self.directory / relative
                path.parent.mkdir(exist_ok=True)
                path.touch()
                self._streams[operation] = {
                    "file": relative, "operation_id": operation,
                    "context": payload.get("context"),
                    "started_at_init": payload.get("started_at_init") is True,
                    "chunks": 0, "update_bytes": 0, "final_bytes": 0,
                    "sequence_valid": True,
                    "format": payload.get("format", "epub"),
                }
            item = self._streams[operation]
            if event == "decrypted_data" and data:
                raw = self.save(data, payload)
                item["chunks"] += 1
                stage = payload.get("stage")
                item["sequence_valid"] &= (
                    payload.get("chunk_index") == item["chunks"]
                    and payload.get("size") == len(data)
                    and stage in ("update", "final")
                )
                if stage in ("update", "final"):
                    item[f"{stage}_bytes"] += len(data)
                with (self.directory / item["file"]).open("ab") as assembled:
                    assembled.write(data)
                return raw
            if event == "decryption_end":
                # Missing Init does not imply lost data, but a final summary
                # that disagrees with received chunks does. Exporters also use
                # sequence_valid when Init was not observable.
                item["sequence_valid"] &= (
                    payload.get("chunks") == item["chunks"]
                    and not payload.get("capture_error")
                )
                complete = (
                    payload.get("success") is True
                    and payload.get("reason") == "final_success"
                    and not payload.get("capture_error")
                    and item["started_at_init"]
                    and item["sequence_valid"]
                )
                return self._finish(operation, complete, payload.get("reason", "unknown"))
            return None

    def _finish(self, operation, complete, reason):
        item = self._streams[operation]
        data = (self.directory / item["file"]).read_bytes()
        if not self._book_title:
            try:
                root = ET.fromstring(data)
                if root.tag.rsplit("}", 1)[-1] == "ncx":
                    title = root.find("{*}docTitle/{*}text")
                    if title is not None and title.text and title.text.strip():
                        self._book_title = title.text.strip()
            except ET.ParseError:
                pass
        record = {
            **item, "decryption_complete": bool(complete), "end_reason": reason,
            "sha256": hashlib.sha256(data).hexdigest(), **inspect_payload(data),
        }
        with (self.directory / "resources.jsonl").open("a", encoding="utf-8") as manifest:
            manifest.write(json.dumps(record, ensure_ascii=False) + "\n")
        del self._streams[operation]
        return record

    def apply_book_title(self):
        with self._lock:
            if self._book_title and not self._title_applied:
                self.directory = rename_capture(self.directory, self._book_title)
                self._title_applied = True
            return self.directory

    def snapshot_resources(self):
        """Read only finalized resources while holding the writer's lock."""
        with self._lock:
            path = self.directory / "resources.jsonl"
            if not path.exists():
                return []
            return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]

    def snapshot_loading(self):
        with self._lock:
            return {key: dict(value) for key, value in self._streams.items()}

    def interrupt_open(self, reason="feature_disabled", format=None):
        """Keep partial bytes when a detector is paused; never claim completion."""
        with self._lock:
            for operation, item in list(self._streams.items()):
                if format is None or item.get("format") == format:
                    self._finish(operation, False, reason)

    def close(self):
        with self._lock:
            self._closed = True
            for operation in list(self._streams):
                self._finish(operation, False, "capture_stopped_before_final")
