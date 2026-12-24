from io import BytesIO
import json
from pathlib import Path
import tempfile
import unittest
import struct
from threading import Event
from unittest.mock import patch
from zipfile import ZipFile

from PIL import Image
from lxml import etree as ET

from utils.diagnostics import DiagnosticCapture
from utils.epub import NotReady, build_epub, is_css
from utils.epub_live import LiveEpubExporter


def xhtml(body, heading=""):
    return ('<?xml version="1.0" encoding="UTF-8"?><html xmlns="http://www.w3.org/1999/xhtml"><head><title>' + heading + '</title><link rel="stylesheet" href="../Styles/book.css"/></head><body>' + body + '</body></html>').encode()


def ncx(title="Test book"):
    return ('<?xml version="1.0"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><docTitle><text>' + title + '</text></docTitle><navMap><navPoint id="p1"><navLabel><text>Chapter one</text></navLabel><content src="Text/chapter.xhtml"/></navPoint><navPoint id="p2"><navLabel><text>Notes</text></navLabel><content src="Text/notes.xhtml"/></navPoint></navMap></ncx>').encode()


def store(capture, number, data):
    operation = f"context:{number}"
    capture.receive({"event": "decrypted_data", "operation_id": operation, "context": "ctx", "stage": "update", "chunk_index": 1, "size": len(data), "started_at_init": False}, data)
    # Live captures may miss Init; content can still be structurally valid.
    return capture.receive({"event": "decryption_end", "operation_id": operation, "context": "ctx", "success": True, "reason": "final_success", "chunks": 1})


def font(name):
    """The smallest file that passes for a font: a name table, and a word that makes the checksum right."""
    text = name.encode("utf-16-be")
    table = struct.pack(">HHH6H", 0, 1, 18, 3, 1, 0x409, 6, len(text), 0) + text
    table += b"\0" * (-len(table) % 4)
    start = 12 + 2 * 16
    head = b"OTTO" + struct.pack(">HHHH", 2, 0, 0, 0) + struct.pack(">4sIII", b"adj ", 0, start + len(table), 4) + struct.pack(">4sIII", b"name", 0, start, len(table))
    total = sum(row[0] for row in struct.iter_unpack(">I", head + table))
    return head + table + struct.pack(">I", (0xB1B0AFBA - total) & 0xffffffff)


class EpubTests(unittest.TestCase):
    def test_fonts_the_viewer_no_longer_sends_are_taken_from_its_plain_files(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "viewer-books/book/OEBPS"
            (source / "Fonts").mkdir(parents=True)
            plain, arrived = font("Plain"), font("Arrived")
            fonts = {"plain": plain, "arrived": arrived, "locked": struct.pack("<II", 90, 96) + b"\x5a" * 120}
            for name, data in fonts.items():
                (source / "Fonts" / f"{name}.otf").write_bytes(data)
            (root / "viewer-books/outside.otf").write_bytes(font("Outside"))
            links = [f"Fonts/{name}.otf" for name in fonts] + ["../../outside.otf"]
            items = "".join(f'<item id="f{i}" href="{link}" media-type="application/vnd.ms-opentype"/>' for i, link in enumerate(links))
            (source / "content.opf").write_text(f'<package xmlns="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>Test book</dc:title></metadata><manifest>{items}<item id="t" href="Text/chapter.xhtml" media-type="application/xhtml+xml"/></manifest><spine><itemref idref="t"/></spine></package>')
            css = "".join(f'@font-face {{ font-family: "{name}"; src: url("../Fonts/{name}.otf"); }}' for name in fonts).encode()
            capture = DiagnosticCapture(root / "captures")
            for index, data in enumerate([ncx(), css, arrived, xhtml("<h1>Chapter one</h1>")]):
                store(capture, index, data)
            report = build_epub(capture.directory, root / "output", book_root=root / "viewer-books")
            self.assertEqual(report["fonts"], 2)
            self.assertEqual([m["reference"] for m in report["missing_references"] if "Fonts" in m["reference"]], ["../Fonts/locked.otf"])
            with ZipFile(report["output"]) as archive:
                packed = sorted(archive.read(n) for n in archive.namelist() if "/Fonts/" in n)
                style = archive.read(next(n for n in archive.namelist() if n.endswith(".css"))).decode()
            self.assertEqual(packed, sorted([plain, arrived]))
            self.assertIn('"plain"', style)
            self.assertNotIn('"locked"', style)
            # A book that has since been removed from the viewer is built without them.
            (source / "Fonts/plain.otf").unlink()
            self.assertEqual(build_epub(capture.directory, root / "output", book_root=root / "viewer-books")["fonts"], 1)

    def test_source_opf_matches_out_of_order_images_and_sets_cover_and_spine(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            capture = DiagnosticCapture(root / "captures")
            book_root = root / "viewer-books"
            source = book_root / "book" / "OEBPS"
            (source / "Text").mkdir(parents=True)
            (source / "Images").mkdir()
            cover_doc = xhtml('<h1>Cover</h1><img src="../Images/cover.jpg"/>')
            chapter_doc = xhtml('<h1>Chapter one</h1><img src="../Images/line.jpg"/>')
            (source / "Text/cover.xhtml").write_bytes(cover_doc)
            (source / "Text/chapter.xhtml").write_bytes(chapter_doc)
            pictures = []
            for size, color in [((100, 2), "gray"), ((200, 300), "red")]:
                buffer = BytesIO()
                Image.new("RGB", size, color).save(buffer, format="JPEG")
                pictures.append(buffer.getvalue())
            self.assertNotEqual(len(pictures[0]), len(pictures[1]))
            for name, data in zip(("line.jpg", "cover.jpg"), pictures):
                cipher_size = (len(data) // 16 + 1) * 16
                (source / "Images" / name).write_bytes(struct.pack("<II", len(data), cipher_size) + b"\0" * (24 + cipher_size))
            (source / "content.opf").write_text('''<package xmlns="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>Test book</dc:title><dc:language>ko</dc:language><meta name="cover" content="ci"/></metadata><manifest><item id="cover" href="Text/cover.xhtml" media-type="application/xhtml+xml"/><item id="chapter" href="Text/chapter.xhtml" media-type="application/xhtml+xml"/><item id="ci" href="Images/cover.jpg" media-type="image/jpeg"/><item id="line" href="Images/line.jpg" media-type="image/jpeg"/></manifest><spine><itemref idref="cover"/><itemref idref="chapter"/></spine></package>''')
            # Capture the line image before the cover; capture the chapter before
            # its cover page. The source index must win over both sequences.
            for index, data in enumerate([pictures[0], pictures[1], ncx(), chapter_doc, cover_doc]):
                store(capture, index, data)
            report = build_epub(capture.directory, root / "output", book_root=book_root)
            self.assertEqual(report["cover_method"], "source_opf")
            self.assertEqual(report["reading_order"], "source_spine")
            self.assertEqual(report["missing_spine"], [])
            with ZipFile(report["output"]) as archive:
                package = ET.fromstring(archive.read("OEBPS/content.opf"))
                cover = package.xpath('//*[local-name()="item" and @properties="cover-image"]')[0]
                self.assertEqual(archive.read("OEBPS/" + cover.get("href")), pictures[1])
                self.assertEqual(package.xpath('//*[local-name()="meta" and @name="cover"]/@content'), [cover.get("id")])
                items = {el.get("id"): el.get("href") for el in package.xpath('//*[local-name()="manifest"]/*')}
                first = package.xpath('//*[local-name()="spine"]/*/@idref')[0]
                self.assertEqual(items[first], "Text/capture-0002.xhtml")
            self.assertTrue((capture.directory / "source-structure.json").exists())
            # Same size and a matching old navigation label cannot override a
            # known mismatch with the source's clear bytes.
            changed_chapter = chapter_doc.replace(b"Chapter one", b"Changed one")
            self.assertEqual(len(changed_chapter), len(chapter_doc))
            (source / "Text/chapter.xhtml").write_bytes(changed_chapter)
            report = build_epub(capture.directory, root / "output", book_root=book_root)
            self.assertFalse(any(mapping["original"] == "Text/chapter.xhtml"
                                 for mapping in report["inferred_mappings"]))
            self.assertIn("Text/chapter.xhtml", report["missing_spine"])

    def test_navigation_images_entities_backlinks_and_deduplication(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            output = Path(directory) / "output"
            picture = BytesIO()
            Image.new("RGB", (2, 2), "red").save(picture, format="JPEG")
            payloads = [picture.getvalue(), b'@charset "UTF-8"; body {margin: 0;}', ncx(),
                        xhtml('<h1>Chapter one</h1><p id="back">hello&nbsp;world</p><img src="../Images/front.jpg"/><a href="notes.xhtml#note">note</a>'),
                        xhtml('<h1>Notes</h1><p id="note">note</p><a href="chapter.xhtml#back">back</a>')]
            for index, data in enumerate(payloads + [payloads[-2]]):
                store(capture, index, data)
            report = build_epub(capture.directory, output)
            self.assertEqual(report["documents"], 2)
            self.assertEqual(report["images"], 1)
            self.assertEqual(report["missing_references"], [])
            self.assertEqual(report["missing_navigation"], [])
            with ZipFile(report["output"]) as archive:
                self.assertIsNone(archive.testzip())
                self.assertEqual(archive.infolist()[0].filename, "mimetype")
                self.assertEqual(archive.infolist()[0].compress_type, 0)
                body = ET.fromstring(archive.read("OEBPS/Text/capture-0001.xhtml"))
                self.assertIn("hello\u00a0world", "".join(body.itertext()))
                self.assertEqual(body.xpath('//*[local-name()="a"]/@href'), ["capture-0002.xhtml#note"])
                image_path = body.xpath('//*[local-name()="img"]/@src')[0]
                self.assertEqual(archive.read("OEBPS/" + str(Path("Text") / image_path).replace("Text/../", "")), picture.getvalue())

    def test_a_stylesheet_is_known_however_it_begins(self):
        for css in (b'@charset "UTF-8";', b"@font-face {", b"@import url(a.css);", b"/* a */ p{}", b"body {margin:0}", b"\xef\xbb\xbfbody{margin:0}",
                    b"*{\r\n\tmargin: 0;\r\n}", b"html, body > p.first:not(.x) {\n color: red }", b'p[lang="ko"]{/* a */}', b"#a{}"):
            self.assertTrue(is_css(css), css)
        for other in (b"", b'{"a": 1}', b"plain text: no rules", b"function f(a) { return a }", b"%PDF-1.4", b"\x00\x01\x00\x00", b"OTTO\x00", b"PK\x03\x04", b"GIF89a"):
            self.assertFalse(is_css(other), other)
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            for index, data in enumerate([ncx(), b"*{\r\n\tmargin: 0;\r\n}", xhtml("<h1>Chapter one</h1>")]):
                store(capture, index, data)
            report = build_epub(capture.directory, Path(directory) / "output")
            self.assertEqual(report["missing_references"], [])
            with ZipFile(report["output"]) as archive:
                self.assertIn("OEBPS/Styles/capture-0001.css", archive.namelist())

    def test_pages_of_the_same_size_are_told_apart_by_their_picture_or_left_open(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            cover, title = (xhtml(f'<img src="../Images/{name}.jpg"/>') for name in ("cover", "title"))
            twins = [xhtml(f"<p>{letter}</p>") for letter in "abc"]
            pages = {"cover": cover, "title": title, "one": twins[0], "two": twins[1]}
            self.assertEqual(len(cover), len(title))
            source = root / "viewer-books/book/OEBPS"
            (source / "Text").mkdir(parents=True)
            for name, data in pages.items():
                cipher_size = (len(data) // 16 + 1) * 16
                (source / "Text" / f"{name}.xhtml").write_bytes(struct.pack("<II", len(data), cipher_size) + b"\0" * (24 + cipher_size))
            items = "".join(f'<item id="{n}" href="Text/{n}.xhtml" media-type="application/xhtml+xml"/>' for n in pages)
            spine = "".join(f'<itemref idref="{n}"/>' for n in pages)
            (source / "content.opf").write_text(f'<package xmlns="http://www.idpf.org/2007/opf" xmlns:dc="http://purl.org/dc/elements/1.1/"><metadata><dc:title>Test book</dc:title></metadata><manifest>{items}</manifest><spine>{spine}</spine></package>')
            for number, (captured, missing) in enumerate([
                    ([title, cover], ["Text/one.xhtml", "Text/two.xhtml"]),
                    # Nothing tells these two apart, so neither gets a name.
                    ([twins[1], title, twins[0], cover], ["Text/one.xhtml", "Text/two.xhtml"]),
                    # One of two is there: it may be either.
                    ([title], list(f"Text/{n}.xhtml" for n in pages))]):
                capture = DiagnosticCapture(root / f"captures-{number}")
                for index, data in enumerate([ncx(), *captured]):
                    store(capture, index, data)
                report = build_epub(capture.directory, root / f"output-{number}", book_root=root / "viewer-books")
                self.assertEqual(report["missing_spine"], missing)
                methods = {m["original"]: m["method"] for m in report["inferred_mappings"]}
                if number < 2:
                    self.assertEqual(methods["Text/cover.xhtml"], "same_name_picture")
                    by_source = {m["original"]: (capture.directory / m["capture_source"]).read_bytes() for m in report["inferred_mappings"]}
                    self.assertEqual((by_source["Text/cover.xhtml"], by_source["Text/title.xhtml"]), (cover, title))

    def test_missing_chapters_are_named_in_their_place_but_unidentified_ones_are_not_claimed(self):
        contents = ('<?xml version="1.0"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><docTitle><text>Test book</text></docTitle><navMap>'
                    '<navPoint><navLabel><text>One</text></navLabel><content src="Text/1.xhtml"/>'
                    '<navPoint><navLabel><text>Two</text></navLabel><content src="Text/2.xhtml#a"/></navPoint></navPoint></navMap></ncx>').encode()
        pages = {f"Text/{n}.xhtml": xhtml(f"<p>{'x' * n}</p>") for n in (1, 2, 3)}
        pages["Text/4.xhtml"], pages["Text/5.xhtml"] = xhtml("<p>twin a</p>"), xhtml("<p>twin b</p>")
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "books/one/OEBPS"
            (source / "Text").mkdir(parents=True)
            for path, data in pages.items():         # as the viewer keeps them: two lengths, 24 more bytes, padded content
                padded = len(data) + 16 - len(data) % 16
                (source / path).write_bytes(struct.pack("<II", len(data), padded) + bytes(24 + padded))
            manifest = "".join(f'<item id="i{n}" href="Text/{n}.xhtml" media-type="application/xhtml+xml"/>' for n in range(1, 6))
            (source / "content.opf").write_text('<package xmlns="http://www.idpf.org/2007/opf"><metadata><title>Test book</title></metadata><manifest>'
                + manifest + '</manifest><spine>' + "".join(f'<itemref idref="i{n}"/>' for n in range(1, 6)) + '</spine></package>')
            capture = DiagnosticCapture(root / "captures")
            for index, data in enumerate([contents, pages["Text/3.xhtml"], pages["Text/4.xhtml"]]):
                store(capture, index, data)
            report = build_epub(capture.directory, root / "output", book_root=root / "books")
            self.assertEqual(report["missing_spine"], ["Text/1.xhtml", "Text/2.xhtml", "Text/4.xhtml", "Text/5.xhtml"])
            self.assertEqual(report["missing_chapters"], [
                {"path": "Text/1.xhtml", "before": "Text/capture-0001.xhtml", "label": "One", "depth": 0},
                {"path": "Text/2.xhtml", "before": "Text/capture-0001.xhtml", "label": "Two", "depth": 1}])

    def test_the_original_contents_keep_their_levels(self):
        def point(label, src, inside=""):
            return f'<navPoint><navLabel><text>{label}</text></navLabel><content src="Text/{src}"/>{inside}</navPoint>'
        contents = ('<?xml version="1.0"?><ncx xmlns="http://www.daisy.org/z3986/2005/ncx/"><docTitle><text>Test book</text></docTitle><navMap>'
                    + point("Part one", "p1.xhtml", point("Chapter one", "c1.xhtml", point("Section", "c1.xhtml#s") + point("Lost section", "x.xhtml")))
                    + point("Part two", "p2.xhtml", point("Chapter two", "c2.xhtml")) + '</navMap></ncx>').encode()
        pages = [xhtml("<h1>Part one</h1>"), xhtml('<h1>Chapter one</h1><p id="s">text</p>'), xhtml("<h1>Chapter two</h1>"), xhtml("<p>stray</p>")]

        def tree(ol):
            return [("".join(li[0].itertext()), li[0].get("href"), tree(li[1]) if len(li) > 1 else []) for li in ol]
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            for index, data in enumerate([contents] + pages):
                store(capture, index, data)
            report = build_epub(capture.directory, Path(directory) / "output")
            with ZipFile(report["output"]) as archive:
                nav = ET.fromstring(archive.read("OEBPS/nav.xhtml"))
                spine = ET.fromstring(archive.read("OEBPS/content.opf")).xpath('//*[local-name()="itemref"]')
            found = tree(nav.xpath('//*[local-name()="nav"][1]/*[local-name()="ol"]')[0])
            page = "Text/capture-000{}.xhtml".format
            self.assertEqual(found, [
                ("Part one", page(1), [("Chapter one", page(2), [("Section", page(2) + "#s", [])])]),
                ("Part two", None, [("Chapter two", page(3), [])])])     # its own page is missing, its chapter is not
            self.assertEqual(len(spine), 4)     # the stray page is no entry of the contents, but still in the book

    def test_partial_snapshot_reports_missing_resources_without_fabricating_text(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            store(capture, 0, ncx())
            store(capture, 1, xhtml('<h1>Chapter one</h1><p>captured text</p><img src="../Images/missing.jpg"/>'))
            report = build_epub(capture.directory, Path(directory) / "output")
            self.assertEqual(report["documents"], 1)
            self.assertIn("Text/notes.xhtml", report["missing_navigation"])
            self.assertTrue(report["missing_references"])
            with ZipFile(report["output"]) as archive:
                content = archive.read("OEBPS/Text/capture-0001.xhtml").decode()
                self.assertIn("captured text", content)
                self.assertIn("이미지 미수집", content)
                self.assertNotIn('src="../Images/missing.jpg"', content)

    def test_invalid_xhtml_is_reported_and_failed_final_is_not_exported(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            store(capture, 0, xhtml('<h1>Good</h1>'))
            store(capture, 1, b'<?xml version="1.0"?><html>truncated')
            record = store(capture, 2, xhtml('<h1>Failed</h1>'))
            records = capture.snapshot_resources()
            records[-1]["end_reason"] = "final_failed"
            report = build_epub(capture.directory, Path(directory) / "output", records)
            self.assertEqual(report["documents"], 1)
            self.assertEqual(len(report["skipped"]), 1)

    def test_two_books_are_not_silently_combined(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            store(capture, 0, xhtml('<h1>Text</h1>'))
            store(capture, 1, ncx("Book A"))
            store(capture, 2, ncx("Book B"))
            with self.assertRaises(NotReady):
                build_epub(capture.directory, Path(directory) / "output")

    def test_integrity_mismatch_preserves_previous_output(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            record = store(capture, 0, xhtml('<h1>Text</h1>'))
            report = build_epub(capture.directory, Path(directory) / "output")
            previous = Path(report["output"]).read_bytes()
            (capture.directory / record["file"]).write_bytes(b"corrupted")
            with self.assertRaises(ValueError):
                build_epub(capture.directory, Path(directory) / "output")
            self.assertEqual(Path(report["output"]).read_bytes(), previous)

    def test_live_exporter_flushes_on_close_and_ignores_duplicate_notifications(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            record = store(capture, 0, xhtml('<h1>Text</h1>'))
            exporter = LiveEpubExporter(capture, Path(directory) / "output", idle_seconds=60)
            exporter.notify(record)
            exporter.notify(record)
            capture.close()
            exporter.close()
            report_path = next((Path(directory) / "output").glob("*.report.json"))
            report = json.loads(report_path.read_text())
            self.assertEqual(report["documents"], 1)
            self.assertTrue(Path(report["output"]).exists())

    def test_title_arrival_renames_open_capture_and_retires_temporary_epub(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(Path(directory) / "captures")
            output = Path(directory) / "output"
            store(capture, 0, xhtml('<h1>Chapter one</h1>'))
            first = build_epub(capture.directory, output)
            with ZipFile(first["output"]) as archive:
                first_id = ET.fromstring(archive.read("OEBPS/content.opf")).xpath('string(//*[local-name()="identifier"])')
            # Keep a second operation open while the title arrives and the
            # directory is moved; subsequent bytes must go to the new folder.
            capture.receive({"event": "decrypted_data", "operation_id": "pending", "context": "ctx", "stage": "update", "chunk_index": 1, "size": 3}, b"one")
            old_directory = capture.directory
            store(capture, 1, ncx())
            capture.apply_book_title()
            self.assertEqual(capture.directory.name, "Test book")
            self.assertFalse(old_directory.exists())
            capture.receive({"event": "decrypted_data", "operation_id": "pending", "context": "ctx", "stage": "final", "chunk_index": 2, "size": 3}, b"two")
            saved = capture.receive({"event": "decryption_end", "operation_id": "pending", "context": "ctx", "success": True, "reason": "final_success", "chunks": 2})
            self.assertEqual((capture.directory / saved["file"]).read_bytes(), b"onetwo")
            second = build_epub(capture.directory, output)
            self.assertEqual(Path(second["output"]).name, "Test book.epub")
            self.assertFalse(Path(first["output"]).exists())
            self.assertEqual(second["session_id"], first["session_id"])
            with ZipFile(second["output"]) as archive:
                second_id = ET.fromstring(archive.read("OEBPS/content.opf")).xpath('string(//*[local-name()="identifier"])')
            self.assertEqual(second_id, first_id)

    def test_live_exporter_writes_after_idle_and_updates_when_more_content_arrives(self):
        with tempfile.TemporaryDirectory() as directory:
            capture = DiagnosticCapture(directory)
            first = store(capture, 0, xhtml('<h1>First</h1>'))
            written = Event()
            reports = []

            def export(*args):
                result = build_epub(*args)
                reports.append(result)
                written.set()
                return result

            with patch("utils.epub_live.build_epub", side_effect=export):
                exporter = LiveEpubExporter(capture, Path(directory) / "output", idle_seconds=0.02)
                try:
                    exporter.notify(first)
                    self.assertTrue(written.wait(3))
                    self.assertEqual(reports[-1]["documents"], 1)
                    written.clear()
                    second = store(capture, 1, xhtml('<h1>Second</h1>'))
                    exporter.notify(second)
                    self.assertTrue(written.wait(3))
                    self.assertEqual(reports[-1]["documents"], 2)
                    self.assertEqual(reports[0]["output"], reports[-1]["output"])
                    written.clear()
                    title = store(capture, 2, ncx())
                    exporter.notify(title)
                    self.assertTrue(written.wait(3))
                    self.assertEqual(capture.directory.name, "Test book")
                    self.assertEqual(Path(reports[-1]["output"]).name, "Test book.epub")
                    self.assertFalse(Path(reports[0]["output"]).exists())
                finally:
                    capture.close()
                    exporter.close()


if __name__ == "__main__":
    unittest.main()
