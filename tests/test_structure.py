"""Inventory state tests use generated data, never the user's saved books."""

from hashlib import sha256
from io import BytesIO
import json
from pathlib import Path
import struct
import tempfile
import unittest
from zipfile import ZipFile

from PIL import Image

from core.structure import StructureAnalyzer


def document(text="Chapter"):
    return ('<?xml version="1.0"?><html xmlns="http://www.w3.org/1999/xhtml">'
            '<head><title>Chapter</title></head><body><h1>' + text + '</h1></body></html>').encode()


def package(items, spine=()):
    manifest = "".join(f'<item id="{identifier}" href="{href}" media-type="{media}"/>'
                       for identifier, href, media in items)
    reading = "".join(f'<itemref idref="{identifier}"/>' for identifier in spine)
    return ('<?xml version="1.0"?><package xmlns="http://www.idpf.org/2007/opf" version="3.0">'
            '<metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Test book</dc:title></metadata>'
            '<manifest>' + manifest + '</manifest><spine>' + reading + '</spine></package>').encode()


def encrypted_resource(data):
    size = ((len(data) + 15) // 16) * 16
    return struct.pack("<II", len(data), size) + b"\0" * 24 + b"x" * size


class StructureTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = Path(self.temporary.name)
        self.capture = self.root / "captures" / "session"
        self.capture.mkdir(parents=True)
        self.books = self.root / "viewer"
        self.source = self.books / "book" / "OEBPS"
        self.analyzer = StructureAnalyzer(self.books)

    def store(self, number, data, **extra):
        path = f"resources/{number:06d}.bin"
        (self.capture / path).parent.mkdir(exist_ok=True)
        (self.capture / path).write_bytes(data)
        return {"file": path, "size": len(data), "sha256": sha256(data).hexdigest(),
                "sequence_valid": True, "end_reason": "final_success", **extra}

    def source_book(self, files, items=None, spine=()):
        self.source.mkdir(parents=True)
        for name, data in files.items():
            path = self.source / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
        if items is None:
            items = [(f"item{index}", name, "application/xhtml+xml")
                     for index, name in enumerate(files)]
        opf = self.source / "content.opf"
        opf.write_bytes(package(items, spine))
        return {"title": "Test book", "source_opf": str(opf)}

    def lookup(self, snapshot, path):
        return next(item for item in snapshot["items"] if item["path"] == path)

    def test_no_opf_has_no_invented_files_or_progress_and_deduplicates(self):
        records = [self.store(1, document()), self.store(2, document())]
        result = self.analyzer.analyze(self.capture, records)
        self.assertFalse(result["known_total"])
        self.assertIsNone(result["progress"])
        self.assertEqual(result["counts"]["total"], 1)
        self.assertEqual(result["counts"]["loaded"], 1)
        self.assertEqual(result["items"][0]["path"], "resources/000001.bin")
        self.assertFalse(result["items"][0]["expected"])
        self.assertEqual(result["cover"]["status"], "unknown")
        self.assertIsNone(result["cover"]["preview"])
        self.assertEqual(set(result["counts"]), {"total", "loaded", "loading", "pending", "missing", "error", "unknown"})

    def test_successful_final_supersedes_identical_partial_record(self):
        partial = self.store(1, document(), end_reason="capture_stopped_before_final")
        complete = self.store(2, document())
        result = self.analyzer.analyze(self.capture, [partial, complete])
        self.assertEqual(result["counts"]["total"], 1)
        self.assertEqual(result["items"][0]["status"], "loaded")

    def test_pending_manifest_is_not_missing_when_viewer_file_not_downloaded(self):
        body = document()
        report = self.source_book({"Text/one.xhtml": encrypted_resource(body)},
            [("one", "Text/one.xhtml", "application/xhtml+xml"),
             ("later", "Text/later.xhtml", "application/xhtml+xml")], ["later", "one"])
        result = self.analyzer.analyze(self.capture, [], report)
        self.assertTrue(result["known_total"])
        self.assertEqual(self.lookup(result, "OEBPS/Text/one.xhtml")["status"], "pending")
        self.assertEqual(self.lookup(result, "OEBPS/Text/later.xhtml")["status"], "pending")
        self.assertEqual(self.lookup(result, "OEBPS/Text/later.xhtml")["order"], 1)
        self.assertEqual(result["counts"]["missing"], 0)
        self.assertEqual(result["progress"], 100 / 3)

    def test_unique_type_size_mapping_updates_pending_to_loaded(self):
        body = document()
        report = self.source_book({"Text/one.xhtml": encrypted_resource(body)},
            [("one", "Text/one.xhtml", "application/xhtml+xml")], ["one"])
        first = self.analyzer.analyze(self.capture, [], report)
        second = self.analyzer.analyze(self.capture, [self.store(1, body)], report)
        self.assertEqual(self.lookup(first, "OEBPS/Text/one.xhtml")["status"], "pending")
        item = self.lookup(second, "OEBPS/Text/one.xhtml")
        self.assertEqual(item["status"], "loaded")
        self.assertEqual(item["mapping_method"], "source_type_size_unique")
        self.assertIn("추정", item["detail"])
        self.assertEqual(second["counts"]["total"], 2)
        self.assertEqual(second["progress"], 100)

    def test_same_type_and_size_are_not_arbitrarily_matched(self):
        body = document()
        report = self.source_book({"Text/one.xhtml": encrypted_resource(body),
                                   "Text/two.xhtml": encrypted_resource(body)},
            [("one", "Text/one.xhtml", "application/xhtml+xml"),
             ("two", "Text/two.xhtml", "application/xhtml+xml")])
        result = self.analyzer.analyze(self.capture, [self.store(1, body)], report)
        self.assertEqual(self.lookup(result, "OEBPS/Text/one.xhtml")["status"], "pending")
        self.assertEqual(self.lookup(result, "OEBPS/Text/two.xhtml")["status"], "pending")
        self.assertEqual(self.lookup(result, "resources/000001.bin")["status"], "loaded")

    def test_report_binding_has_capture_proof_and_keeps_inference_label(self):
        body = document()
        report = self.source_book({"Text/one.xhtml": encrypted_resource(body),
                                   "Text/two.xhtml": encrypted_resource(body)},
            [("one", "Text/one.xhtml", "application/xhtml+xml"),
             ("two", "Text/two.xhtml", "application/xhtml+xml")])
        record = self.store(1, body)
        report["inferred_mappings"] = [{"original": "Text/one.xhtml", "target": "Text/capture-0001.xhtml",
                                       "capture_source": record["file"], "method": "unique_anchor"}]
        result = self.analyzer.analyze(self.capture, [record], report)
        self.assertEqual(self.lookup(result, "OEBPS/Text/one.xhtml")["status"], "loaded")
        self.assertIn("앵커", self.lookup(result, "OEBPS/Text/one.xhtml")["detail"])
        self.assertEqual(self.lookup(result, "OEBPS/Text/two.xhtml")["status"], "pending")

    def test_saved_report_requires_session_and_exact_current_or_original_capture_path(self):
        body = document()
        report = self.source_book({"Text/one.xhtml": encrypted_resource(body),
                                   "Text/two.xhtml": encrypted_resource(body)},
            [("one", "Text/one.xhtml", "application/xhtml+xml"),
             ("two", "Text/two.xhtml", "application/xhtml+xml")])
        record = self.store(1, body)
        original_directory = self.root / "original-session-name"
        (self.capture / ".session.json").write_text(json.dumps({
            "id": "same-session", "original_directory": str(original_directory)}))
        report.update(capture=str(original_directory), session_id="same-session",
                      inferred_mappings=[{"original": "Text/one.xhtml", "capture_source": record["file"],
                                          "method": "unique_anchor"}])
        output = self.root / "custom-output"
        output.mkdir()
        valid_path = output / "valid.report.json"
        valid_path.write_text(json.dumps(report))
        (output / "wrong-session.report.json").write_text(json.dumps({**report,
            "capture": str(self.capture), "session_id": "different-session"}))
        (output / "wrong-directory.report.json").write_text(json.dumps({**report,
            "capture": str(self.root / "other-capture")}))
        (output / "legacy.report.json").write_text(json.dumps({"capture": str(self.capture),
            "inferred_mappings": report["inferred_mappings"]}))
        analyzer = StructureAnalyzer(self.books, output_dir=output)
        result = analyzer.analyze(self.capture, [record])
        self.assertEqual(result["report_source"], str(valid_path.resolve()))
        self.assertEqual(self.lookup(result, "OEBPS/Text/one.xhtml")["status"], "loaded")
        self.assertEqual(self.lookup(result, "OEBPS/Text/two.xhtml")["status"], "pending")
        disabled = analyzer.analyze(self.capture, [record], report={"title": "Test book"})
        self.assertIsNone(disabled["report_source"])
        self.assertEqual(self.lookup(disabled, "OEBPS/Text/one.xhtml")["status"], "pending")
        self.assertIsNone(analyzer.analyze(self.capture, [record], report={})["report_source"])
        local_path = self.capture / "epub-build-report.json"
        local_path.write_text(json.dumps({**report, "capture": str(self.capture)}))
        result = analyzer.analyze(self.capture, [record])
        self.assertEqual(result["report_source"], str(local_path.resolve()))

    def test_clear_sha_mapping_is_explicitly_verified(self):
        body = document()
        report = self.source_book({"Text/one.xhtml": body})
        result = self.analyzer.analyze(self.capture, [self.store(1, body)], report)
        item = self.lookup(result, "OEBPS/Text/one.xhtml")
        self.assertEqual(item["mapping_method"], "source_clear_sha256")
        self.assertIn("SHA-256", item["detail"])
        unrelated = self.store(2, document("Changed"))
        self.assertEqual(unrelated["size"], len(body))
        for method in ("source_type_size_unique", "unique_anchor", "source_spine_aligned_gap"):
            with self.subTest(method=method):
                result = self.analyzer.analyze(self.capture, [unrelated], {**report,
                    "inferred_mappings": [{"original": "Text/one.xhtml", "capture_source": unrelated["file"],
                                           "method": method}]})
                item = self.lookup(result, "OEBPS/Text/one.xhtml")
                self.assertEqual(item["status"], "loaded")  # The actual clear source is readable.
                self.assertIn("source_path", item)
                self.assertNotIn("captured_path", item)
                self.assertNotIn("mapping_method", item)

    def test_inaccessible_source_snapshot_is_pending_not_false_missing(self):
        snapshot = {"title": "Test book", "opf_path": str(self.source / "content.opf"),
                    "items": [{"href": "Text/chapter.xhtml", "media_type": "application/xhtml+xml"}],
                    "spine": ["Text/chapter.xhtml"]}
        (self.capture / "source-structure.json").write_text(json.dumps(snapshot))
        result = self.analyzer.analyze(self.capture, [])
        self.assertEqual(self.lookup(result, "OEBPS/content.opf")["status"], "unknown")
        self.assertEqual(self.lookup(result, "OEBPS/Text/chapter.xhtml")["status"], "pending")
        self.assertEqual(result["counts"]["missing"], 0)
        old_report = self.source_book({"Text/old.xhtml": document("Old")})
        new_source = self.books / "new-book" / "OEBPS"
        new_source.mkdir(parents=True)
        (new_source / "content.opf").write_bytes(package([
            ("new", "Text/new.xhtml", "application/xhtml+xml")]).replace(b"Test book", b"New book"))
        result = self.analyzer.analyze(self.capture, [],
            {"title": "New book", "source_opf": old_report["source_opf"]})
        self.assertEqual(result["title"], "New book")
        self.assertEqual(self.lookup(result, "OEBPS/Text/new.xhtml")["status"], "pending")
        self.assertFalse(any(item["path"] == "OEBPS/Text/old.xhtml" for item in result["items"]))
        self.assertTrue(result["warnings"])

    def test_loading_and_corrupt_captures_are_distinct(self):
        malformed = self.store(1, b"<?xml version='1.0'?><html>")
        invalid_hash = self.store(2, document(), sha256="0" * 64)
        partial = self.store(3, b"<html><body>")
        result = self.analyzer.analyze(self.capture, [malformed, invalid_hash],
            loading_operations={"active": {"file": partial["file"], "chunks": 1}})
        self.assertEqual(result["counts"]["error"], 2)
        self.assertEqual(result["counts"]["loading"], 1)
        self.assertIn("SHA-256", self.lookup(result, invalid_hash["file"])["detail"])

    def test_intentionally_stopped_xml_fragment_is_pending_not_parse_error(self):
        fragment = self.store(1, b"<?xml version='1.0'?><html><body>",
                              end_reason="capture_stopped_before_final")
        damaged = self.store(2, b"<?xml version='1.0'?><html><body>",
                             end_reason="capture_stopped_before_final", sha256="wrong")
        result = self.analyzer.analyze(self.capture, [fragment])
        self.assertEqual(result["items"][0]["status"], "pending")
        self.assertEqual(result["counts"]["error"], 0)
        result = self.analyzer.analyze(self.capture, [damaged])
        self.assertEqual(result["items"][0]["status"], "error")
        self.assertIn("SHA-256", result["items"][0]["detail"])

    def test_legacy_raw_capture_is_visible_as_unassembled_fragment(self):
        fragment = self.store(1, b"<?xml version='1.0'?><html><body>")
        fragment.pop("end_reason")
        (self.capture / "manifest.jsonl").write_text(json.dumps(fragment) + "\n")
        result = self.analyzer.analyze(self.capture)
        self.assertEqual(result["counts"]["pending"], 1)
        self.assertEqual(result["counts"]["error"], 0)
        self.assertIsNone(result["progress"])

    def test_explicit_capture_failures_are_errors_but_intentional_stops_are_pending(self):
        failures = ["update_failed", "final_failed", "update_output_read_failed",
                    "final_output_read_failed", "queue_overflow"]
        stopped = ["feature_changed", "epub_disabled", "capture_stopped_before_final",
                   "initialization_missing"]
        records = [self.store(index, document(reason), end_reason=reason)
                   for index, reason in enumerate(failures, 1)]
        records += [self.store(index, ("<?xml version='1.0'?><html><body>" + reason).encode(),
                               end_reason=reason)
                    for index, reason in enumerate(stopped, len(failures) + 1)]
        result = self.analyzer.analyze(self.capture, records)
        self.assertEqual(result["counts"]["error"], len(failures))
        self.assertEqual(result["counts"]["pending"], len(stopped))
        for record, reason in zip(records, failures + stopped):
            item = self.lookup(result, record["file"])
            self.assertEqual(item["status"], "error" if reason in failures else "pending")
            if reason in failures:
                self.assertIn(reason, item["detail"])

    def test_captured_opf_exposes_expected_resources_without_invented_container(self):
        opf = package([("chapter", "Text/chapter.xhtml", "application/xhtml+xml")], ["chapter"])
        result = self.analyzer.analyze(self.capture, [self.store(1, opf)])
        self.assertTrue(result["known_total"])
        self.assertEqual(result["title"], "Test book")
        self.assertEqual(self.lookup(result, "Text/chapter.xhtml")["status"], "pending")
        self.assertFalse(any(item["path"] in ("mimetype", "META-INF/container.xml", "content.opf") for item in result["items"]))

    def test_ncx_and_xhtml_references_are_pending_without_an_invented_base(self):
        ncx = (b'<?xml version="1.0"?><ncx><docTitle><text>Test book</text></docTitle><navMap>'
               b'<navPoint><content src="Text/next.xhtml#chapter"/></navPoint>'
               b'<navPoint><content src="Text/next.xhtml#second"/></navPoint></navMap></ncx>')
        body = document().replace(b"</head>", b'<link href="../Styles/book.css" rel="stylesheet"/></head>').replace(
            b"</body>", b'<img src="../Images/cover%20image.png"/>'
            b'<a href="Text/next.xhtml#note">Next</a><a href="#local">Local</a>'
            b'<img src="data:image/png;base64,AA=="/><img src="https://example.com/remote.png"/>'
            b'<img src="//example.com/also-remote.png"/><a href="mailto:test@example.com">Mail</a>'
            b'<a href="?query">Query only</a></body>')
        result = self.analyzer.analyze(self.capture, [self.store(1, ncx), self.store(2, body)])
        self.assertFalse(result["known_total"])
        self.assertIsNone(result["progress"])
        references = [item for item in result["items"] if item.get("reference_only")]
        self.assertEqual({item["path"] for item in references},
                         {"Text/next.xhtml", "../Styles/book.css", "../Images/cover%20image.png"})
        self.assertTrue(all(item["status"] == "pending" for item in references))
        self.assertTrue(all("기준 경로 미확인" in item["detail"] for item in references))
        self.assertEqual(len(self.lookup(result, "Text/next.xhtml")["reference_sources"]), 3)
        self.assertEqual(result["counts"]["loaded"], 2)
        self.assertEqual(result["counts"]["missing"], 0)

    def test_ncx_reference_does_not_guess_captured_document_filename(self):
        ncx = b'<?xml version="1.0"?><ncx><navMap><navPoint><content src="Text/chapter.xhtml"/></navPoint></navMap></ncx>'
        doc = self.store(2, document())
        records = [self.store(1, ncx), doc]
        result = self.analyzer.analyze(self.capture, records, {
            "inferred_mappings": [{"original": "Text/chapter.xhtml", "method": "navigation_label"}]})
        self.assertEqual(self.lookup(result, "Text/chapter.xhtml")["status"], "pending")
        report = {"inferred_mappings": [{"original": "Text/chapter.xhtml", "method": "unique_anchor",
                                         "capture_source": doc["file"]}]}
        result = self.analyzer.analyze(self.capture, records, report)
        self.assertEqual(self.lookup(result, "Text/chapter.xhtml")["status"], "loaded")
        self.assertEqual(self.lookup(result, "Text/chapter.xhtml")["captured_path"], doc["file"])
        self.assertEqual(result["counts"]["total"], 2)
        self.assertFalse(result["known_total"])

    def test_existing_opf_inventory_does_not_duplicate_fallback_observed_references(self):
        body = document().replace(b"</body>", b'<img src="../Images/not-in-manifest.png"/></body>')
        report = self.source_book({"Text/one.xhtml": body})
        result = self.analyzer.analyze(self.capture, [self.store(1, body)], report)
        self.assertTrue(result["known_total"])
        self.assertEqual(result["counts"]["total"], 2)
        self.assertFalse(any(item.get("reference_only") for item in result["items"]))
        raw_opf = self.store(2, (self.source / "content.opf").read_bytes())
        result = self.analyzer.analyze(self.capture, [self.store(1, body), raw_opf], report)
        self.assertEqual(sum(item["expected"] for item in result["items"]), 2)
        self.assertFalse(self.lookup(result, raw_opf["file"])["expected"])

    def test_source_metadata_only_when_actual_files_exist_and_no_capture_write(self):
        report = self.source_book({"Text/one.xhtml": encrypted_resource(document())})
        before = set(self.capture.iterdir())
        self.analyzer.analyze(self.capture, [], report)
        self.assertEqual(set(self.capture.iterdir()), before)
        (self.source.parent / "mimetype").write_bytes(b"application/epub+zip")
        result = self.analyzer.analyze(self.capture, [], report)
        self.assertEqual(self.lookup(result, "mimetype")["status"], "loaded")
        self.assertFalse(any(item["path"] == "META-INF/container.xml" for item in result["items"]))

    def test_declared_cover_preview_and_expected_inventory_work_without_export_report(self):
        first, cover = BytesIO(), BytesIO()
        Image.new("RGB", (4, 3), "red").save(first, format="PNG")
        Image.new("RGB", (120, 180), "blue").save(cover, format="PNG")
        ncx = (b'<?xml version="1.0"?><ncx><docTitle><text>Test book</text></docTitle><navMap>'
               b'<navPoint><navLabel><text>Part</text></navLabel><content src="Text/part.xhtml"/>'
               b'<navPoint><navLabel><text>Next chapter</text></navLabel>'
               b'<content src="Text/one.xhtml"/></navPoint></navPoint>'
               b'<navPoint><navLabel><text>Later anchor</text></navLabel>'
               b'<content src="Text/one.xhtml#later"/></navPoint></navMap></ncx>')
        self.source_book({"Text/one.xhtml": encrypted_resource(document()),
                          "Images/first.png": encrypted_resource(first.getvalue()),
                          "Images/cover.png": encrypted_resource(cover.getvalue()),
                          "toc.ncx": encrypted_resource(ncx)},
            [("chapter", "Text/one.xhtml", "application/xhtml+xml"),
             ("first", "Images/first.png", "image/png"), ("cover", "Images/cover.png", "image/png"),
             ("ncx", "toc.ncx", "application/x-dtbncx+xml")], ["chapter"])
        opf = self.source / "content.opf"
        opf.write_bytes(opf.read_bytes().replace(b'id="cover"', b'id="cover" properties="cover-image"').replace(
            b"</metadata>", b"<dc:creator>Actual author</dc:creator><dc:language>en</dc:language></metadata>"))
        records = [self.store(1, ncx), self.store(2, first.getvalue())]
        pending = self.analyzer.analyze(self.capture, records)
        self.assertEqual(pending["creator"], "Actual author")
        self.assertEqual(pending["language"], "en")
        self.assertEqual(pending["cover"]["path"], "OEBPS/Images/cover.png")
        self.assertEqual(pending["cover"]["status"], "pending")
        self.assertIsNone(pending["cover"]["preview"])
        self.assertEqual(self.lookup(pending, "OEBPS/Text/one.xhtml")["label"], "Next chapter")
        self.assertEqual(self.lookup(pending, "OEBPS/Text/one.xhtml")["depth"], 1)
        self.assertTrue(all(item["expected"] for item in pending["items"]))
        records += [self.store(3, cover.getvalue()), self.store(4, b"unidentified resource"),
                    self.store(5, document())]
        loaded = self.analyzer.analyze(self.capture, records)
        self.assertEqual(self.lookup(loaded, "OEBPS/Text/one.xhtml")["label"], "Next chapter")
        self.assertEqual(loaded["cover"]["status"], "loaded")
        self.assertIn("추정", loaded["cover"]["detail"])
        self.assertTrue(loaded["cover"]["preview"].startswith(b"\x89PNG\r\n\x1a\n"))
        with Image.open(BytesIO(loaded["cover"]["preview"])) as preview:
            self.assertEqual(preview.getpixel((0, 0)), (0, 0, 255))
        self.assertFalse(self.lookup(loaded, "resources/000004.bin")["expected"])
        again = self.analyzer.analyze(self.capture, records)
        self.assertIs(again["cover"]["preview"], loaded["cover"]["preview"])

    def test_archive_inventory_and_missing_are_actual_zip_members_and_references(self):
        path = self.root / "sample.epub"
        picture = BytesIO()
        Image.new("RGB", (10, 20), "blue").save(picture, format="PNG")
        with ZipFile(path, "w") as archive:
            archive.writestr("mimetype", "application/epub+zip")
            archive.writestr("META-INF/container.xml", '<container><rootfiles><rootfile full-path="OEBPS/book.opf"/></rootfiles></container>')
            archive.writestr("OEBPS/book.opf", package([
                ("one", "Text/one.xhtml", "application/xhtml+xml"),
                ("gone", "Images/missing.png", "image/png"),
                ("cover", "Images/cover.png", "image/png")], ["one"]).replace(b"</metadata>",
                    b'<dc:creator>ZIP author</dc:creator><dc:language>ko</dc:language><meta name="cover" content="cover"/></metadata>'))
            archive.writestr("OEBPS/Text/one.xhtml", document("Hello&nbsp;world"))
            archive.writestr("OEBPS/bad.xhtml", "<html><body>")
            archive.writestr("OEBPS/Images/cover.png", picture.getvalue())
        result = self.analyzer.analyze_epub(path)
        self.assertTrue(result["known_total"])
        self.assertEqual(self.lookup(result, "OEBPS/Text/one.xhtml")["status"], "loaded")
        self.assertEqual(self.lookup(result, "OEBPS/Text/one.xhtml")["order"], 1)
        self.assertEqual(self.lookup(result, "OEBPS/Images/missing.png")["status"], "missing")
        self.assertEqual(self.lookup(result, "OEBPS/bad.xhtml")["status"], "error")
        self.assertEqual(result["counts"]["missing"], 1)
        self.assertEqual(result["creator"], "ZIP author")
        self.assertEqual(result["language"], "ko")
        self.assertEqual(result["cover"]["path"], "OEBPS/Images/cover.png")
        self.assertEqual(result["cover"]["status"], "loaded")
        self.assertIsNotNone(result["cover"]["preview"])
        self.assertTrue(all(item["expected"] for item in result["items"]))

    def test_malformed_jsonl_is_reported_and_path_escape_not_read(self):
        (self.capture / "resources.jsonl").write_text('{"file":"../../secret"}\n{bad\n')
        result = self.analyzer.analyze(self.capture)
        self.assertEqual(result["counts"]["total"], 0)
        self.assertEqual(len(result["warnings"]), 2)


if __name__ == "__main__":
    unittest.main()
