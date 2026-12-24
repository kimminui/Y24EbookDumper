"""Read-only EPUB inventory backed by source files and captured bytes.

An OPF is an expected inventory, not proof that its resources were captured.
Snapshots deliberately keep uncollected entries pending. Exporter name guesses
are retained as evidence, so the UI can explain how an original path was bound.
"""

from collections import Counter, defaultdict
from hashlib import sha256
from io import BytesIO
import json
import mimetypes
from pathlib import Path
import posixpath
import struct
from time import monotonic
from urllib.parse import unquote, urlsplit
from zipfile import BadZipFile, ZipFile

from lxml import etree as ET
from PIL import Image, ImageOps

import config
from utils.epub import _font, _xml, is_css
from utils.epub_source import DEFAULT_BOOK_ROOT, _index


STATUSES = ("loaded", "loading", "pending", "missing", "error", "unknown")
_FAILED_END_REASONS = {"update_failed", "final_failed", "update_output_read_failed",
                       "final_output_read_failed", "queue_overflow"}
_MEDIA = {".xhtml": "application/xhtml+xml", ".html": "application/xhtml+xml",
          ".ncx": "application/x-dtbncx+xml", ".opf": "application/oebps-package+xml",
          ".css": "text/css", ".ttf": "font/ttf", ".otf": "font/otf"}
_MAPPING_LABELS = {"source_clear_sha256": "원본과 SHA-256 일치 확인",
                   "source_clear_file": "뷰어 폴더의 읽을 수 있는 파일",
                   "source_type_size_unique": "형식과 크기의 유일한 조합으로 추정 연결",
                   "same_name_picture": "같은 이름의 이미지로 추정 연결",
                   "source_type_size_last": "형식과 크기가 같은 것 중 마지막 하나로 추정 연결",
                   "unique_anchor": "유일한 본문 앵커로 추정 연결",
                   "navigation_label": "목차 제목으로 추정 연결",
                   "source_spine_aligned_gap": "원본 Spine과 수집 순서로 추정 연결",
                   "capture_reference_order": "참조와 수집 순서로 추정 연결",
                   "font_postscript_name": "폰트 내부 이름으로 추정 연결"}


def _media(path):
    suffix = Path(path).suffix.lower()
    return _MEDIA.get(suffix) or mimetypes.guess_type(path)[0] or "application/octet-stream"


def _canonical_media(media):
    return {"application/x-font-ttf": "font/ttf", "application/x-font-opentype": "font/otf",
            "application/font-sfnt": "font/ttf", "image/jpg": "image/jpeg"}.get(media, media)


def _group(media, properties=""):
    if "nav" in properties.split() or media == "application/x-dtbncx+xml":
        return "navigation"
    if media == "application/oebps-package+xml":
        return "package"
    if media in ("application/xhtml+xml", "text/html"):
        return "document"
    if media == "text/css":
        return "stylesheet"
    if media.startswith("image/"):
        return "image"
    if _canonical_media(media).startswith("font/"):
        return "font"
    return "other"


def _item(path, media=None, status="unknown", detail="", **extra):
    media = media or _media(path)
    return {"path": path, "media_type": media, "size": None, "status": status,
            "detail": detail, "group": _group(media), "order": None, "expected": False, **extra}


def _reference(base, href):
    url = urlsplit(href)
    if url.scheme or url.netloc:
        return None
    path = unquote(url.path).replace("\\", "/")
    result = posixpath.normpath(posixpath.join(posixpath.dirname(base), path))
    if path.startswith("/") or result == ".." or result.startswith("../"):
        raise ValueError("패키지 폴더 밖을 참조하는 경로")
    return result


def _snapshot(title, directory, items, known_total, warnings=None, **extra):
    counts = {status: 0 for status in STATUSES}
    counts.update(Counter(item["status"] for item in items))
    counts["total"] = len(items)
    progress = (100.0 * counts["loaded"] / len(items)) if known_total and items else None
    return {"title": title, "capture_dir": str(directory), "known_total": bool(known_total),
            "items": items, "counts": counts, "progress": progress,
            "warnings": warnings or [], **extra}


def _captured_package(root):
    """Index an OPF whose original filename has not been identified."""
    items = [{"id": node.get("id"), "href": node.get("href", ""),
              "media_type": node.get("media-type"), "properties": node.get("properties", "")}
             for node in root.xpath('//*[local-name()="manifest"]/*[local-name()="item"]')]
    by_id = {item["id"]: item for item in items}
    spine = [by_id[node.get("idref")]["href"]
             for node in root.xpath('//*[local-name()="spine"]/*[local-name()="itemref"]')
             if node.get("idref") in by_id]
    cover = next((item["href"] for item in items if "cover-image" in item["properties"].split()), None)
    if not cover:
        cover_id = root.xpath('string(//*[local-name()="metadata"]/*[local-name()="meta" and @name="cover"]/@content)')
        cover = by_id.get(cover_id, {}).get("href")
    return {"items": items, "spine": spine,
            "title": root.xpath('string(//*[local-name()="metadata"]/*[local-name()="title"])').strip(),
            "creator": root.xpath('string(//*[local-name()="metadata"]/*[local-name()="creator"])').strip(),
            "language": root.xpath('string(//*[local-name()="metadata"]/*[local-name()="language"])').strip(),
            "cover_image": cover}


def _document_label(root):
    if root is None:
        return ""
    return (root.xpath('string(//*[local-name()="head"]/*[local-name()="title"])').strip()
            or root.xpath('string(//*[local-name()="body"]//*[local-name()="h1"][1])').strip())


class StructureAnalyzer:
    """Create plain dictionaries, safe to pass from worker threads to a GUI.

    ``loading_operations`` may be a list of stream dictionaries or the capture
    writer's operation-id -> stream mapping copied while holding its lock.
    ``report`` may be the existing build_epub report. New reports can include a
    ``capture_source`` on each inferred mapping for unambiguous byte validation.
    When omitted, a saved report is reused only after its session ID and exact
    capture path are verified. An explicit empty dictionary disables discovery.
    """

    def __init__(self, book_root=None, output_dir=None):
        self.book_root = Path(book_root) if book_root is not None else DEFAULT_BOOK_ROOT
        default_output = Path(config.OUTPUT_DIR)
        if not default_output.is_absolute():
            default_output = Path(__file__).resolve().parents[1] / default_output
        self.output_dir = Path(output_dir) if output_dir is not None else default_output
        self._cache = {}
        self._discovery_at = {}
        self._source_cache = {}
        self._thumbnails = {}
        self._reports = {}
        self._report_warnings = set()

    def _saved_report(self, directory, warnings):
        """Reuse only mappings tied to this session and an exact capture path."""
        session_path = directory / ".session.json"
        try:
            session = json.loads(session_path.read_text(encoding="utf-8"))
            session_id = session.get("id") if isinstance(session, dict) else None
            if not isinstance(session_id, str) or not session_id:
                return {}, None
        except (OSError, ValueError):
            return {}, None
        allowed_captures = {directory}
        original = session.get("original_directory")
        if isinstance(original, str) and Path(original).is_absolute():
            try:
                allowed_captures.add(Path(original).resolve())
            except (OSError, ValueError):
                pass
        local = directory / "epub-build-report.json"
        candidates = [local]
        try:
            candidates.extend(Path(self.output_dir).glob("*.report.json"))
        except OSError:
            pass
        matching = []
        for path in candidates:
            try:
                if not path.is_file():
                    continue
                stat = path.stat()
                key = (str(path.resolve()), stat.st_size, stat.st_mtime_ns)
                if key not in self._reports:
                    self._reports[key] = json.loads(path.read_text(encoding="utf-8"))
                    if len(self._reports) > 128:
                        self._reports = {key: self._reports[key]}
                report = self._reports[key]
                if not isinstance(report, dict) or report.get("session_id") != session_id:
                    continue
                captured = report.get("capture")
                if (not isinstance(captured, str) or not Path(captured).is_absolute()
                        or Path(captured).resolve() not in allowed_captures):
                    continue
                mappings = report.get("inferred_mappings", [])
                if (not isinstance(mappings, list)
                        or any(not isinstance(mapping, dict) or not isinstance(mapping.get("original"), str)
                               or (mapping.get("capture_source") is not None and not isinstance(mapping["capture_source"], str))
                               or (mapping.get("method") is not None and not isinstance(mapping["method"], str))
                               for mapping in mappings)
                        or (report.get("title") is not None and not isinstance(report["title"], str))
                        or (report.get("source_opf") is not None and not isinstance(report["source_opf"], str))):
                    continue
                matching.append((stat.st_mtime_ns, str(path.resolve()), report))
            except (OSError, ValueError):
                if path == local and str(path) not in self._report_warnings:
                    warnings.append("기존 수집 폴더의 EPUB 보고서를 읽지 못해 저장된 연결 근거를 사용하지 않았습니다")
                    self._report_warnings.add(str(path))
        if not matching:
            return {}, None
        _, source, report = max(matching, key=lambda candidate: candidate[:2])
        return report, source

    def _cover(self, path, entries, read_bytes):
        """Preview only the image explicitly designated by package metadata."""
        result = {"path": path, "status": "unknown", "detail": "OPF의 표지 이미지 지정이 확인되지 않았습니다", "preview": None}
        if not path:
            return result
        item = entries.get(path)
        if item is None:
            result.update(status="pending", detail="OPF가 지정한 표지 이미지의 내용 확보 또는 수집 자료와의 연결 대기")
            return result
        result.update(status=item["status"], detail="OPF가 지정한 표지; " + item["detail"])
        if item["status"] != "loaded":
            return result
        if item["media_type"] == "image/svg+xml":
            result["detail"] += "; SVG 표지의 PNG 미리보기는 지원하지 않습니다"
            return result
        try:
            raw = read_bytes(item)
            if raw is None:
                result.update(status="unknown", detail="표지의 원본 바이트 경로를 확인할 수 없습니다")
                return result
            digest = sha256(raw).hexdigest()
            if digest not in self._thumbnails:
                with Image.open(BytesIO(raw)) as image:
                    image = ImageOps.exif_transpose(image)
                    image.thumbnail((480, 640))
                    output = BytesIO()
                    image.convert("RGBA" if "A" in image.getbands() else "RGB").save(output, format="PNG")
                self._thumbnails[digest] = output.getvalue()
                if len(self._thumbnails) > 64:
                    del self._thumbnails[next(iter(self._thumbnails))]
            result["preview"] = self._thumbnails[digest]
        except (OSError, ValueError, RuntimeError, KeyError, BadZipFile, Image.DecompressionBombError) as exc:
            result.update(status="error", detail=f"표지 이미지 읽기 실패: {exc}")
            item.update(status="error", detail=result["detail"])
        return result

    def _navigation_labels(self, entries, captured, archive_roots=None):
        """Use known navigation file paths; never guess anonymous bases."""
        captured_roots = {candidate["item"]["captured_path"]: candidate["content"]["root"]
                          for candidate in captured if candidate["content"]}
        for navigation in list(entries.values()):
            if navigation["media_type"] != "application/x-dtbncx+xml" or navigation["status"] != "loaded":
                continue
            root = captured_roots.get(navigation.get("captured_path"))
            if root is None and archive_roots:
                root = archive_roots.get(navigation["path"])
            if root is None and navigation.get("source_path"):
                try:
                    root = self._content(Path(navigation["source_path"]))["root"]
                except OSError:
                    continue
            if root is None or not navigation.get("expected"):
                continue
            for node in root.xpath('//*[local-name()="navPoint"]'):
                label = node.xpath('string(*[local-name()="navLabel"]/*[local-name()="text"])').strip()
                reference = node.xpath('string(*[local-name()="content"]/@src)')
                try:
                    destination = _reference(navigation["path"], reference)
                except ValueError:
                    continue
                if label and destination in entries:
                    item = entries[destination]
                    if "navigation_label" not in item:
                        item["navigation_label"] = label
                        item["depth"] = len(node.xpath('ancestor::*[local-name()="navPoint"]'))
                    item["label"] = item["navigation_label"]

    def _content(self, path, record=None):
        record = record or {}
        stat = path.stat()
        key = (str(path), stat.st_size, stat.st_mtime_ns)
        if key not in self._cache:
            data = path.read_bytes()
            description = {"size": len(data), "sha256": sha256(data).hexdigest(),
                           "media_type": "application/octet-stream", "root": None,
                           "error": None}
            try:
                trimmed = data.lstrip()
                suffix = path.suffix.lower()
                if (trimmed.startswith((b"<?xml", b"<html", b"<!DOCTYPE", b"<package", b"<container", b"<ncx", b"<svg"))
                        or suffix in (".xml", ".xhtml", ".html", ".opf", ".ncx", ".svg")):
                    root = _xml(data)
                    local = ET.QName(root).localname
                    description.update(root=root, media_type={"html": "application/xhtml+xml",
                        "ncx": "application/x-dtbncx+xml", "package": "application/oebps-package+xml",
                        "container": "application/xml", "svg": "image/svg+xml"}.get(local, "application/xml"))
                    if local == "html" and not root.xpath('//*[local-name()="body"]'):
                        raise ValueError("XHTML body가 없습니다")
                elif (data.startswith((b"\xff\xd8\xff", b"\x89PNG\r\n\x1a\n", b"GIF87a", b"GIF89a"))
                      or suffix in (".jpg", ".jpeg", ".png", ".gif", ".webp")):
                    with Image.open(BytesIO(data)) as image:
                        image.load()
                        description["media_type"] = Image.MIME.get(image.format, "application/octet-stream")
                elif is_css(data) or suffix == ".css":
                    data.decode("utf-8-sig")
                    description["media_type"] = "text/css"
                elif data.startswith((b"\x00\x01\x00\x00", b"OTTO")) or suffix in (".ttf", ".otf"):
                    if not _font(data):
                        raise ValueError("폰트 구조 또는 체크섬 오류")
                    description["media_type"] = "font/otf" if data.startswith(b"OTTO") else "font/ttf"
                elif data.startswith(b"%PDF"):
                    description["media_type"] = "application/pdf"
            except (ET.XMLSyntaxError, OSError, ValueError, UnicodeError, KeyError, struct.error) as exc:
                description["error"] = str(exc)
                if description["media_type"] == "application/octet-stream":
                    description["media_type"] = _media(path.name)
            self._cache[key] = description
            # A long-running viewer may create many versions of an active file.
            if len(self._cache) > 2000:
                self._cache = {key: description}
        description = dict(self._cache[key])
        description["integrity_error"] = False
        if record.get("size") is not None and record["size"] != description["size"]:
            description["error"] = "기록된 크기와 실제 파일 크기가 다릅니다"
            description["integrity_error"] = True
        if record.get("sha256") and record["sha256"] != description["sha256"]:
            description["error"] = "SHA-256 검증 실패"
            description["integrity_error"] = True
        if record.get("sequence_valid") is False:
            description["error"] = "수집 조각의 순서 또는 크기 검증 실패"
            description["integrity_error"] = True
        return description

    def _records(self, directory, warnings):
        path = directory / "resources.jsonl"
        fragments_only = not path.is_file()
        if fragments_only:
            path = directory / "manifest.jsonl"
        if not path.is_file():
            return []
        records = []
        for number, line in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
            if not line.strip():
                continue
            try:
                record = json.loads(line)
                if not isinstance(record, dict) or not isinstance(record.get("file"), str):
                    raise ValueError("리소스 파일 경로가 없습니다")
                if fragments_only:
                    # Legacy captures contain raw update chunks. Their XML is
                    # expected to be incomplete until a grouping is established.
                    record = {**record, "end_reason": "raw_fragment_without_assembly"}
                records.append(record)
            except ValueError as exc:
                warnings.append(f"{path.name} {number}행: {exc}")
        return records

    def _structure(self, title, directory, report, warnings):
        path = directory / "source-structure.json"
        existing = None
        if path.is_file():
            try:
                existing = json.loads(path.read_text(encoding="utf-8"))
                if (not isinstance(existing, dict) or not isinstance(existing.get("items"), list)
                        or any(not isinstance(item, dict) or not isinstance(item.get("href"), str)
                               for item in existing["items"])):
                    raise ValueError("잘못된 원본 구조 스냅샷")
                if title and existing.get("title") != title:
                    warnings.append("현재 책 제목과 다른 원본 구조 스냅샷을 무시했습니다")
                    existing = None
            except (OSError, ValueError) as exc:
                warnings.append(f"원본 구조 스냅샷 읽기 실패: {exc}")
                existing = None
        title = title or (existing or {}).get("title")
        key = (str(directory), title)
        previous = self._source_cache.get(key)
        if monotonic() - self._discovery_at.get(key, -10) < 3:
            return previous or existing
        self._discovery_at[key] = monotonic()
        candidates = []
        pinned = report.get("source_opf") or (existing or {}).get("opf_path")
        try:
            if pinned:
                source = Path(pinned).resolve()
                if source.is_relative_to(self.book_root.resolve()) and source.is_file():
                    root = _xml(source.read_bytes())
                    source_title = root.xpath('string(//*[local-name()="metadata"]/*[local-name()="title"])').strip()
                    if not title or source_title == title:
                        candidates = [source]
                    else:
                        warnings.append("현재 책 제목과 다른 원본 OPF 연결을 무시했습니다")
                elif existing:
                    return existing
            if not candidates and title:
                for source in self.book_root.glob("*/OEBPS/*.opf"):
                    try:
                        root = _xml(source.read_bytes())
                        if root.xpath('string(//*[local-name()="metadata"]/*[local-name()="title"])').strip() == title:
                            candidates.append(source)
                    except (OSError, ValueError, KeyError, UnicodeError, ET.XMLSyntaxError):
                        continue
            if len(candidates) == 1:
                source = candidates[0]
                root = _xml(source.read_bytes())
                if ET.QName(root).localname != "package":
                    raise ValueError("OPF package 루트가 아닙니다")
                structure = _index(source, root)
                self._source_cache[key] = structure
                return structure
        except (OSError, ValueError, KeyError, UnicodeError, ET.XMLSyntaxError) as exc:
            warnings.append(f"원본 OPF 분석 실패: {exc}")
        return previous or existing

    def analyze(self, capture_dir, records=None, report=None, loading_operations=None):
        directory = Path(capture_dir).resolve()
        warnings = []
        report_source = None
        if report is None:
            report, report_source = self._saved_report(directory, warnings)
        else:
            report = report or {}
        records = self._records(directory, warnings) if records is None else records
        captured, seen, capture_aliases = [], {}, {}
        title = report.get("title") or ""
        for record in records:
            name = record.get("file", "")
            path = (directory / name).resolve()
            if not name or not path.is_relative_to(directory):
                warnings.append("수집 폴더 밖의 리소스 경로를 무시했습니다")
                continue
            try:
                content = self._content(path, record)
                if content["media_type"] == "application/pdf":
                    continue
                capture_aliases[name] = content["sha256"]
                status = "error" if content["error"] else "loaded"
                detail = content["error"] or "수집한 파일 내용 확인"
                reason = record.get("end_reason")
                if reason in _FAILED_END_REASONS:
                    status = "error"
                    detail = (detail + "; " if content["integrity_error"] else "") + f"수집 작업 실패 ({reason})"
                elif not content["integrity_error"] and reason not in (None, "final_success"):
                    status, detail = "pending", "수집이 종료됐지만 최종 출력은 확인되지 않았습니다"
                    if record.get("end_reason") == "raw_fragment_without_assembly":
                        detail = "조립 정보가 없는 원본 조각; 리소스 완결성 확인 대기"
                elif status == "loaded" and content["media_type"] == "application/octet-stream":
                    status, detail = "unknown", "바이트 수집됨; EPUB 리소스 형식은 확인 불가"
                item = _item(name, content["media_type"], status, detail,
                             size=content["size"], captured_path=name, sha256=content["sha256"])
                label = _document_label(content["root"])
                if label:
                    item["label"] = label
                candidate = {"item": item, "content": content, "record": record}
                previous = seen.get(content["sha256"])
                quality = {"loaded": 4, "pending": 3, "unknown": 2, "error": 1}
                if previous is not None:
                    if quality[status] <= quality[captured[previous]["item"]["status"]]:
                        continue
                    captured[previous] = candidate
                else:
                    seen[content["sha256"]] = len(captured)
                    captured.append(candidate)
                root = content["root"]
                if not title and status == "loaded" and root is not None and ET.QName(root).localname == "ncx":
                    title = root.xpath('string(//*[local-name()="docTitle"]/*[local-name()="text"])').strip()
            except OSError as exc:
                captured.append({"item": _item(name, status="error", detail=f"수집 파일 읽기 실패: {exc}", captured_path=name),
                                 "content": None, "record": record})

        structure = self._structure(title, directory, report, warnings)
        captured_package_source = None
        if not structure:
            packages = [candidate for candidate in captured
                        if candidate["item"]["status"] == "loaded"
                        and candidate["item"]["media_type"] == "application/oebps-package+xml"]
            if len(packages) == 1:
                structure = _captured_package(packages[0]["content"]["root"])
                captured_package_source = packages[0]["item"]["captured_path"]
            elif len(packages) > 1:
                warnings.append("서로 다른 OPF가 수집되어 책별 구조를 확정할 수 없습니다")
        if structure:
            title = structure.get("title") or title
        creator = (structure or {}).get("creator", "")
        language = (structure or {}).get("language", "")
        entries, assigned = {}, set()
        source_opf = (structure or {}).get("opf_path")
        source_accessible = False
        source_root = None
        # Captured anonymous OPFs expose only package-relative references. Do
        # not invent an OEBPS directory or pretend a filename was observed.
        opf_relative = ""
        if source_opf:
            opf = Path(source_opf)
            source_root = opf.parent.parent
            opf_relative = opf.relative_to(source_root).as_posix()
            try:
                source_accessible = (opf.resolve().is_relative_to(self.book_root.resolve())
                                     and opf.is_file() and source_root.is_dir())
                content = self._content(opf) if source_accessible else None
                if content and content["root"] is not None:
                    current_title = content["root"].xpath('string(//*[local-name()="metadata"]/*[local-name()="title"])').strip()
                    if current_title != structure.get("title"):
                        source_accessible = False
                        warnings.append("원본 OPF의 책 제목이 변경되어 이전 경로의 리소스를 읽지 않았습니다")
                    elif source_accessible:
                        creator = content["root"].xpath('string(//*[local-name()="metadata"]/*[local-name()="creator"])').strip()
                        language = content["root"].xpath('string(//*[local-name()="metadata"]/*[local-name()="language"])').strip()
                if source_accessible:
                    entries[opf_relative] = _item(opf_relative, "application/oebps-package+xml",
                        "error" if content["error"] else "loaded", content["error"] or "원본 OPF 읽기 완료",
                        size=content["size"], source_path=str(opf), group="package", expected=True)
                else:
                    entries[opf_relative] = _item(opf_relative, "application/oebps-package+xml", "unknown",
                        "이전 구조 스냅샷; 현재 원본 OPF에 접근할 수 없습니다", group="package", expected=True)
                for relative in (("mimetype", "META-INF/container.xml") if source_accessible else ()):
                    metadata = source_root / relative
                    if metadata.is_file():
                        raw = metadata.read_bytes()
                        error = None
                        try:
                            if relative == "mimetype":
                                if raw != b"application/epub+zip":
                                    raise ValueError("EPUB mimetype 값이 다릅니다")
                            elif ET.QName(_xml(raw)).localname != "container":
                                raise ValueError("container.xml 루트가 다릅니다")
                        except (ValueError, KeyError, UnicodeError, ET.XMLSyntaxError) as exc:
                            error = str(exc)
                        entries[relative] = _item(relative, "application/xml" if relative.endswith(".xml") else "text/plain",
                            "error" if error else "loaded", error or "원본 메타데이터 읽기 완료",
                            size=len(raw), source_path=str(metadata), group="package", expected=True)
            except OSError as exc:
                warnings.append(f"원본 폴더 조회 실패: {exc}")

        expected = (structure or {}).get("items", [])
        captured_by_type_size, expected_by_type_size = defaultdict(list), defaultdict(list)
        by_digest = {candidate["item"].get("sha256"): candidate for candidate in captured}
        by_capture_path = {name: by_digest[digest] for name, digest in capture_aliases.items() if digest in by_digest}
        for candidate in captured:
            item = candidate["item"]
            if item["status"] == "loaded":
                captured_by_type_size[(_canonical_media(item["media_type"]), item["size"])].append(candidate)
        for original in expected:
            if original.get("expected_size") is not None:
                expected_by_type_size[(_canonical_media(original.get("media_type") or _media(original["href"])), original["expected_size"])].append(original)
        mappings = {mapping.get("original"): mapping for mapping in report.get("inferred_mappings", [])}
        spine = {href: number for number, href in enumerate((structure or {}).get("spine", []), 1)}

        for original in expected:
            href = original.get("href", "")
            media = original.get("media_type") or _media(href)
            try:
                relative = _reference(opf_relative, href)
            except ValueError as exc:
                entries[href] = _item(href, media, "error", str(exc), expected=True)
                continue
            if relative is None:
                entries[href] = _item(href, media, "unknown", "외부 리소스; 로컬에서 존재를 확인하지 않았습니다", expected=True)
                continue
            item = _item(relative, media, "pending", "OPF에 정의됨; 내용 확보 또는 수집 자료와의 연결 대기",
                         expected_size=original.get("expected_size"), manifest_id=original.get("id"),
                         properties=original.get("properties", ""), order=spine.get(href),
                         group=_group(media, original.get("properties", "")), expected=True)
            candidate, method = None, None
            matches = [candidate for candidate in captured if candidate["item"].get("sha256") == original.get("clear_sha256") and original.get("clear_sha256")]
            if len(matches) == 1:
                candidate, method = matches[0], "source_clear_sha256"
            if candidate is None and not original.get("clear_sha256"):
                key = (_canonical_media(media), original.get("expected_size"))
                matches = captured_by_type_size.get(key, [])
                if len(matches) == len(expected_by_type_size.get(key, [])) == 1:
                    candidate, method = matches[0], "source_type_size_unique"
            mapping = mappings.get(href, {})
            if candidate is None and mapping.get("capture_source"):
                candidate = by_capture_path.get(mapping["capture_source"])
                if (candidate and candidate["item"]["status"] == "loaded"
                        and _canonical_media(candidate["item"]["media_type"]) == _canonical_media(media)
                        and (original.get("expected_size") is None
                             or candidate["item"]["size"] == original["expected_size"])
                        and (not original.get("clear_sha256")
                             or candidate["item"].get("sha256") == original["clear_sha256"])):
                    method = mapping.get("method", "export_report")
                else:
                    candidate = None
            if candidate is not None:
                info = candidate["item"]
                evidence = _MAPPING_LABELS.get(method, f"내보내기 보고서 연결 ({method})")
                item.update(status=info["status"], size=info["size"], captured_path=info["captured_path"],
                            mapping_method=method,
                            detail=evidence if info["status"] == "loaded" else info["detail"] + "; " + evidence)
                assigned.add(info["captured_path"])
                if info.get("label"):
                    item["label"] = info["label"]
            elif source_root is not None and source_accessible:
                source = (source_root / relative).resolve()
                if not source.is_relative_to(source_root.resolve()):
                    item.update(status="error", detail="원본 폴더 밖을 참조하는 경로")
                else:
                    try:
                        if source.is_file():
                            # Only known clear files are considered acquired. The
                            # viewer's encrypted resource files remain pending.
                            if original.get("size_source") == "clear_file":
                                content = self._content(source)
                                item.update(status="error" if content["error"] else "loaded", size=content["size"],
                                    detail=content["error"] or "원본 폴더의 읽을 수 있는 파일 확인", source_path=str(source))
                                label = _document_label(content["root"])
                                if label:
                                    item["label"] = label
                        else:
                            # A viewer download may create its OPF first. An
                            # absent live file is not evidence of permanent loss.
                            item.update(status="pending", detail="OPF에 정의됨; 원본 폴더에도 아직 파일이 없습니다")
                    except OSError as exc:
                        item.update(status="unknown", detail=f"원본 파일 존재 여부 확인 불가: {exc}")
            entries[relative] = item

        if not structure:
            # NCX and content references prove that a resource is expected, but
            # anonymous .bin filenames do not establish an original base path.
            # Preserve the observed URL path instead of inventing that base.
            references = {}
            for candidate in captured:
                content = candidate["content"]
                if candidate["item"]["status"] != "loaded" or not content or content["root"] is None:
                    continue
                root = content["root"]
                if ET.QName(root).localname not in ("html", "ncx", "svg"):
                    continue
                for node in root.iter():
                    if not isinstance(node.tag, str):
                        continue
                    for attribute, reference in node.attrib.items():
                        if attribute.rsplit("}", 1)[-1] not in ("src", "href"):
                            continue
                        try:
                            url = urlsplit(reference)
                        except ValueError:
                            continue
                        if url.scheme or url.netloc or not url.path:
                            continue
                        observed = url.path
                        evidence = {"capture_source": candidate["item"]["captured_path"],
                                    "reference": reference, "attribute": attribute}
                        if observed not in references:
                            references[observed] = _item(observed, status="pending",
                                detail="수집 문서에서 참조 확인; 원본 기준 경로 미확인, 내용 미연결",
                                reference_only=True, reference_sources=[], expected=True)
                        label = node.get("alt") or node.xpath('string(../*[local-name()="navLabel"]/*[local-name()="text"])').strip()
                        if label:
                            references[observed].setdefault("label", label)
                        if evidence not in references[observed]["reference_sources"]:
                            references[observed]["reference_sources"].append(evidence)
            for observed, item in references.items():
                source_names = list(dict.fromkeys(source["capture_source"] for source in item["reference_sources"]))
                item["detail"] += "; 관측 파일: " + ", ".join(source_names[:3])
                if len(source_names) > 3:
                    item["detail"] += f" 외 {len(source_names) - 3}개"
                mapping = mappings.get(observed, {})
                candidate = by_capture_path.get(mapping.get("capture_source"))
                if candidate is not None and candidate["item"]["status"] == "loaded":
                    info = candidate["item"]
                    method = mapping.get("method", "export_report")
                    item.update(status="loaded", size=info["size"], captured_path=info["captured_path"],
                                media_type=info["media_type"], mapping_method=method,
                                detail=_MAPPING_LABELS.get(method, f"내보내기 보고서 연결 ({method})"))
                    item["group"] = _group(item["media_type"])
                    assigned.add(info["captured_path"])
                entries[("observed_reference", observed)] = item

        for candidate in captured:
            item = candidate["item"]
            if item["captured_path"] not in assigned:
                if structure:
                    item["detail"] += "; 원본 경로 미연결"
                if item["media_type"] == "application/octet-stream":
                    item["group"] = "unmapped"
                if item["captured_path"] == captured_package_source:
                    item["expected"] = True
                entries[item["path"]] = item

        streams = loading_operations or []
        if isinstance(streams, dict):
            streams = list(streams.values())
        for stream in streams:
            if not isinstance(stream, dict) or not stream.get("file"):
                continue
            name = stream["file"]
            path = (directory / name).resolve()
            if not path.is_relative_to(directory) or not path.is_file():
                continue
            try:
                entries[name] = _item(name, status="loading", detail="리소스 조각을 수집하는 중입니다",
                                      size=path.stat().st_size, captured_path=name, group="unmapped")
            except OSError as exc:
                warnings.append(f"수집 중 파일 조회 실패: {exc}")
        self._navigation_labels(entries, captured)
        cover_path = None
        if (structure or {}).get("cover_image"):
            try:
                cover_path = _reference(opf_relative, structure["cover_image"])
            except ValueError:
                warnings.append("OPF의 표지 이미지 경로가 패키지 폴더 밖을 참조합니다")

        def read_cover(item):
            if item.get("captured_path"):
                return (directory / item["captured_path"]).read_bytes()
            if item.get("source_path"):
                return Path(item["source_path"]).read_bytes()
            return None

        cover = self._cover(cover_path, entries, read_cover)
        return _snapshot(title or directory.name, directory, list(entries.values()), bool(structure),
                         warnings, source_opf=source_opf, creator=creator, language=language, cover=cover,
                         report_source=report_source)

    def analyze_epub(self, path):
        """Inspect actual ZIP members and manifest references without extracting."""
        path = Path(path).resolve()
        entries, warnings, title, known_total = {}, [], path.stem, False
        creator, language, cover_path, archive_roots = "", "", None, {}
        cover = self._cover(None, entries, None)
        try:
            with ZipFile(path) as archive:
                names = {info.filename for info in archive.infolist() if not info.is_dir()}
                for name in sorted(names):
                    info = archive.getinfo(name)
                    status, detail = "loaded", "EPUB 안의 실제 파일 확인"
                    root = None
                    try:
                        data = archive.read(info)  # Includes CRC validation.
                        media = _media(name)
                        if name == "mimetype" and data != b"application/epub+zip":
                            raise ValueError("EPUB mimetype 값이 다릅니다")
                        if media.endswith("+xml") or media == "application/xml":
                            root = _xml(data)
                    except (OSError, ValueError, RuntimeError, KeyError, UnicodeError, BadZipFile, ET.XMLSyntaxError) as exc:
                        status, detail = "error", str(exc)
                    entries[name] = _item(name, "text/plain" if name == "mimetype" else _media(name),
                        status=status, detail=detail, size=info.file_size,
                        group="package" if name in ("mimetype", "META-INF/container.xml") else _group(_media(name)),
                        expected=True)
                    if root is not None:
                        archive_roots[name] = root
                        label = _document_label(root)
                        if label:
                            entries[name]["label"] = label
                if "META-INF/container.xml" not in names:
                    warnings.append("META-INF/container.xml이 실제 ZIP에 없습니다")
                else:
                    container = _xml(archive.read("META-INF/container.xml"))
                    opfs = container.xpath('//*[local-name()="rootfile"]/@full-path')
                    for opf in opfs:
                        if opf not in names:
                            entries[opf] = _item(opf, "application/oebps-package+xml", "missing", "container.xml이 참조하지만 ZIP 안에 없습니다", expected=True)
                            continue
                        root = _xml(archive.read(opf))
                        if ET.QName(root).localname != "package":
                            raise ValueError("OPF package 루트가 아닙니다")
                        title = root.xpath('string(//*[local-name()="metadata"]/*[local-name()="title"])').strip() or title
                        package = _captured_package(root)
                        creator, language = package["creator"], package["language"]
                        if package["cover_image"]:
                            cover_path = _reference(opf, package["cover_image"])
                        manifest = root.xpath('//*[local-name()="manifest"]/*[local-name()="item"]')
                        ids = {}
                        for original in manifest:
                            href = original.get("href", "")
                            target = _reference(opf, href)
                            if target is None:
                                entries[href] = _item(href, original.get("media-type"), "unknown", "외부 리소스; 원격 파일을 읽지 않았습니다", expected=True)
                                continue
                            ids[original.get("id")] = target
                            if target not in entries:
                                entries[target] = _item(target, original.get("media-type"), "missing", "Manifest가 참조하지만 ZIP 안에 없습니다", expected=True)
                            item = entries[target]
                            item.update(media_type=original.get("media-type") or item["media_type"],
                                manifest_id=original.get("id"), properties=original.get("properties", ""))
                            item["group"] = _group(item["media_type"], item["properties"])
                        for order, node in enumerate(root.xpath('//*[local-name()="spine"]/*[local-name()="itemref"]'), 1):
                            target = ids.get(node.get("idref"))
                            if target:
                                entries[target]["order"] = order
                            else:
                                warnings.append(f"Spine의 idref가 Manifest에 없습니다: {node.get('idref')}")
                        known_total = True
                self._navigation_labels(entries, [], archive_roots)
                cover = self._cover(cover_path, entries, lambda item: archive.read(item["path"]))
        except (OSError, ValueError, RuntimeError, KeyError, UnicodeError, BadZipFile, ET.XMLSyntaxError) as exc:
            warnings.append(f"EPUB 구조 분석 실패: {exc}")
        return _snapshot(title, path, list(entries.values()), known_total, warnings,
                         source_opf=None, creator=creator, language=language, cover=cover)
