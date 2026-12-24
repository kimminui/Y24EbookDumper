"""Build a readable EPUB snapshot from captured resources, without book-specific IDs."""

from collections import defaultdict
from datetime import datetime, timezone
from hashlib import sha256
import html.entities
from io import BytesIO
import json
from pathlib import Path
import posixpath
import re
import struct
from urllib.parse import unquote, urlsplit
from uuid import NAMESPACE_URL, uuid5
from zipfile import ZipFile, ZIP_DEFLATED, ZIP_STORED

from lxml import etree as ET
from PIL import Image
from utils.epub_source import discover_structure
from utils.book_names import output_path, retire_previous, session_info

XHTML = "http://www.w3.org/1999/xhtml"
EPUB = "http://www.idpf.org/2007/ops"
OPF = "http://www.idpf.org/2007/opf"
DC = "http://purl.org/dc/elements/1.1/"
FONT_MAGIC = (b"\x00\x01\x00\x00", b"OTTO")
# A comment, an at-rule, or a selector followed by its first declaration.
_CSS_START = re.compile(rb"""(?:\xef\xbb\xbf)?\s*(?:/\*|@[a-z-]+[\s"']|[\w*.#:\[][\w\s*.#:,>+~()\[\]="'-]{0,500}\{\s*(?:[\w-]+\s*:|/\*|\}))""", re.I)


class NotReady(ValueError):
    """More resources or a separate single-book capture are needed."""


def _xml(data):
    def entity(match):
        name = match.group(1)
        if name in ("amp", "lt", "gt", "quot", "apos"):
            return match.group(0)
        return chr(html.entities.name2codepoint[name])

    text = re.sub(r"&([A-Za-z][A-Za-z0-9]+);", entity, data.decode("utf-8-sig"))
    return ET.fromstring(text.encode("utf-8"), ET.XMLParser(load_dtd=False, resolve_entities=False, no_network=True))


def _serialized(root):
    return ET.tostring(root, encoding="utf-8", xml_declaration=True)


def is_css(data):
    """Captured files have no names, so a stylesheet is known only by how it begins."""
    return _CSS_START.match(data) is not None


def _norm(text):
    return " ".join(text.split()).casefold()


def _path(base, reference):
    path = unquote(urlsplit(reference).path).replace("\\", "/")
    return posixpath.normpath(posixpath.join(posixpath.dirname(base), path)) if path else base


def _font(data):
    """Find a valid SFNT even after unrelated bytes merged by context reuse."""
    for signature in FONT_MAGIC:
        offset = data.find(signature)
        # Only scan a small leading region; never guess font boundaries in body data.
        for _ in range(32):
            if offset < 0 or offset > 65536:
                break
            font = data[offset:]
            try:
                count = struct.unpack_from(">H", font, 4)[0]
                if not 1 <= count <= 128:
                    raise ValueError("Invalid table count")
                tables = [struct.unpack_from(">4sIII", font, 12 + 16 * i) for i in range(count)]
                if any(start + size > len(font) for _, _, start, size in tables):
                    raise ValueError("Truncated font")
                padded = font + b"\0" * (-len(font) % 4)
                checksum = sum(row[0] for row in struct.iter_unpack(">I", padded)) & 0xffffffff
                if checksum != 0xB1B0AFBA:
                    raise ValueError("Font checksum mismatch")
                names = set()
                for tag, _, start, _ in tables:
                    if tag != b"name":
                        continue
                    _, entries, strings = struct.unpack_from(">HHH", font, start)
                    for i in range(entries):
                        platform, _, _, name_id, size, location = struct.unpack_from(">6H", font, start + 6 + 12 * i)
                        if name_id == 6:
                            name = font[start + strings + location:start + strings + location + size]
                            names.add(name.decode("utf-16-be" if platform in (0, 3) else "mac_roman"))
                return font, names, offset
            except (ValueError, UnicodeError, struct.error):
                offset = data.find(signature, offset + 1)
    return None


def read_records(directory):
    path = Path(directory) / "resources.jsonl"
    if not path.exists():
        return []
    return [json.loads(line) for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]


def _toc_items(node, link):
    """The original table of contents below ``node`` as nested <li>, without entries that lead nowhere."""
    items = []
    for point in node.xpath('*[local-name()="navPoint"]'):
        label = " ".join(point.xpath('string(*[local-name()="navLabel"])').split())
        href, fallback = link(point.xpath('string(*[local-name()="content"]/@src)'))
        children = _toc_items(point, link)
        label = label or fallback
        if not label or not (href or children):
            items += children
            continue
        item = ET.Element("{" + XHTML + "}li")
        if href:
            ET.SubElement(item, "{" + XHTML + "}a", href=href).text = label
        else:  # A heading whose own page was not captured still holds its chapters together.
            ET.SubElement(item, "{" + XHTML + "}span").text = label
        if children:
            ET.SubElement(item, "{" + XHTML + "}ol").extend(children)
        items.append(item)
    return items


def _add_font(fonts, item):
    found = _font(item["data"])
    if not found:
        return False
    item["data"], item["names"], item["offset"] = found
    kind = "otf" if found[0].startswith(b"OTTO") else "ttf"
    item.update(type="font/" + kind, path=f"Fonts/capture-{len(fonts) + 1:04d}.{kind}")
    fonts.append(item)
    return True


def _source_fonts(structure, fonts):
    """The viewer passes a book's fonts on only while downloading it, and keeps them as plain, readable files.
    Take those that did not arrive from there; every other file of the book is left alone."""
    book_dir = Path(structure["opf_path"]).parent.parent.resolve()
    captured = {sha256(font["data"]).hexdigest() for font in fonts}
    for entry in structure["items"]:
        digest = entry.get("clear_sha256")
        if not digest or digest in captured or Path(entry["href"]).suffix.lower() not in (".otf", ".ttf"):
            continue
        source = (Path(structure["opf_path"]).parent / entry["href"]).resolve()
        try:
            if not source.is_relative_to(book_dir):
                continue
            data = source.read_bytes()
        except OSError:     # the book was removed from the viewer
            continue
        if sha256(data).hexdigest() == digest:
            item = {"source": "viewer:" + entry["href"], "data": data, "hash": digest}
            if _add_font(fonts, item):
                captured.add(digest)
                yield entry["href"], item


def build_epub(capture_dir, output_dir, records=None, book_root=None):
    """Export captured content; report missing links and every inferred mapping."""
    directory = Path(capture_dir).resolve()
    records = read_records(directory) if records is None else records
    documents, navigation, assets, fonts = [], [], [], []
    seen, skipped = set(), []
    for record in records:
        if record.get("end_reason") != "final_success" or not record.get("sequence_valid", False):
            continue
        source = (directory / record["file"]).resolve()
        if not source.is_relative_to(directory):
            raise ValueError("Capture resource path escapes its directory")
        data = source.read_bytes()
        digest = sha256(data).hexdigest()
        if digest != record.get("sha256") or len(data) != record.get("size"):
            raise ValueError(f"Resource integrity mismatch: {record['file']}")
        if digest in seen:
            continue
        seen.add(digest)
        item = {"source": record["file"], "data": data, "hash": digest}
        if data.lstrip().startswith((b"<?xml", b"<html", b"<!DOCTYPE")):
            try:
                root = _xml(data)
                local = ET.QName(root).localname
                item["root"] = root
                if local == "html":
                    if root.find("{" + XHTML + "}body") is None:
                        raise ValueError("Missing XHTML body")
                    item["path"] = f"Text/capture-{len(documents) + 1:04d}.xhtml"
                    item["type"] = "application/xhtml+xml"
                    item["ids"] = set(root.xpath("//@id | //@name"))
                    item["labels"] = {_norm("".join(el.itertext())) for el in root.xpath('//*[local-name()="h1" or local-name()="h2" or local-name()="h3" or local-name()="title"]')}
                    documents.append(item)
                elif local == "ncx":
                    navigation.append(item)
            except (ET.XMLSyntaxError, UnicodeError, ValueError, KeyError) as exc:
                skipped.append({"source": record["file"], "reason": str(exc)})
        elif data.startswith((b"\xff\xd8\xff", b"\x89PNG\r\n\x1a\n")):
            try:
                with Image.open(BytesIO(data)) as image:
                    image.load()
                item["type"] = "image/png" if data.startswith(b"\x89PNG") else "image/jpeg"
                item["path"] = f"Images/capture-{len(assets) + 1:04d}." + ("png" if item["type"] == "image/png" else "jpg")
                assets.append(item)
            except (OSError, ValueError) as exc:
                skipped.append({"source": record["file"], "reason": str(exc)})
        elif is_css(data):
            try:
                data.decode("utf-8-sig")
                item.update(type="text/css", path=f"Styles/capture-{len(assets) + 1:04d}.css")
                assets.append(item)
            except UnicodeError:
                skipped.append({"source": record["file"], "reason": "Invalid CSS encoding"})
        else:
            _add_font(fonts, item)
    if len(navigation) > 1:
        raise NotReady("서로 다른 목차가 수집됐습니다. 책마다 새 실행으로 수집해 주세요.")
    if not documents:
        raise NotReady("아직 유효한 XHTML 본문이 수집되지 않았습니다.")

    nav_items = []
    title = "수집한 전자책"
    if navigation:
        root = navigation[0]["root"]
        title = root.xpath('string(//*[local-name()="docTitle"]/*[local-name()="text"])').strip() or title
        for node in root.xpath('//*[local-name()="navPoint"]'):
            nav_items.append((node.xpath('string(*[local-name()="navLabel"])').strip(), node.xpath('string(*[local-name()="content"]/@src)')))
    default_dir = posixpath.dirname(urlsplit(nav_items[0][1]).path) if nav_items else "Text"
    structure = discover_structure(title, directory, book_root) if navigation else None
    aliases, original_paths, inferences = {}, {}, []
    source_hashes = {posixpath.normpath(item["href"]): item["clear_sha256"]
                     for item in (structure or {}).get("items", []) if item.get("clear_sha256")}

    def bind(original, item, method):
        expected_hash = source_hashes.get(posixpath.normpath(original))
        if expected_hash:
            # A known byte mismatch outweighs later size, label, anchor, and
            # order guesses. Fonts may have a verified leading prefix removed.
            actual_hash = sha256(item["data"]).hexdigest() if item.get("offset") else item["hash"]
            if actual_hash != expected_hash:
                return False
        if original in aliases and aliases[original] != item["path"]:
            return False
        aliases[original] = item["path"]
        if item in documents:
            original_paths.setdefault(item["path"], original)
        inferences.append({"original": original, "target": item["path"], "method": method, "capture_source": item["source"]})
        return True

    if structure:
        available = documents + assets
        expected = defaultdict(list)
        captured = defaultdict(list)
        for source_item in structure["items"]:
            if "expected_size" in source_item:
                expected[(source_item["media_type"], source_item["expected_size"])].append(source_item)
        for item in available:
            captured[(item["type"], len(item["data"]))].append(item)
        for source_item in structure["items"]:
            exact = [item for item in available if item["hash"] == source_item.get("clear_sha256")]
            if len(exact) == 1:
                bind(source_item["href"], exact[0], "source_clear_sha256")
        for href, item in _source_fonts(structure, fonts):
            bind(href, item, "source_clear_file")
        for key, source_items in expected.items():
            matches = captured.get(key, [])
            if len(source_items) == len(matches) == 1 and not source_items[0].get("clear_sha256"):
                bind(source_items[0]["href"], matches[0], "source_type_size_unique")

    for label, reference in nav_items:
        target = unquote(urlsplit(reference).path)
        fragment = unquote(urlsplit(reference).fragment)
        matches = [doc for doc in documents if (fragment in doc["ids"] if fragment else _norm(label) in doc["labels"])]
        if len(matches) == 1:
            if bind(target, matches[0], "unique_anchor" if fragment else "navigation_label"):
                matches[0].setdefault("label", label)

    if structure:
        # Pages of the same size, such as a cover and a title page that only show one picture each: a page belongs to
        # the picture of its own name, and when a single page and a single place are left, they belong together.
        for (media, size), source_items in expected.items():
            places = [i["href"] for i in source_items if i["href"] not in aliases]
            pages = [d for d in documents if d["path"] not in original_paths and (d["type"], len(d["data"])) == (media, size)]
            if len(source_items) < 2 or len(places) != len(pages):
                continue
            pictures = {d["path"]: {Path(unquote(urlsplit(ref).path)).stem.casefold() for ref in d["root"].xpath(
                '//*[local-name()="img"]/@src | //*[local-name()="image"]/@*[local-name()="href"]')} for d in pages}
            for place in list(places):
                named = [d for d in pages if pictures[d["path"]] == {Path(place).stem.casefold()}]
                if len(named) == 1 and bind(place, named[0], "same_name_picture"):
                    places.remove(place)
                    pages.remove(named[0])
            if len(places) == len(pages) == 1:
                bind(places[0], pages[0], "source_type_size_last")

    if structure and len(documents) == len(structure["spine"]):
        # Fill only size-compatible gaps when every established match agrees
        # with the captured sequence. A reader jumping around fails this check.
        aligned = all(original_paths.get(doc["path"], expected) == expected
                      for doc, expected in zip(documents, structure["spine"]))
        expected_items = {item["href"]: item for item in structure["items"]}
        if aligned:
            for doc, expected in zip(documents, structure["spine"]):
                if doc["path"] not in original_paths and expected_items[expected].get("expected_size") == len(doc["data"]):
                    bind(expected, doc, "source_spine_aligned_gap")

    anchors = defaultdict(list)
    for doc in documents:
        for anchor in doc["ids"]:
            anchors[anchor].append(doc)
    image_refs, css_refs = [], []
    for doc in documents:
        original = original_paths.get(doc["path"], posixpath.join(default_dir, "unknown.xhtml"))
        for element in doc["root"].iter():
            for attribute in ("src", "href", "{http://www.w3.org/1999/xlink}href"):
                ref = element.get(attribute)
                if not ref or urlsplit(ref).scheme or urlsplit(ref).netloc:
                    continue
                destination = _path(original, ref)
                fragment = unquote(urlsplit(ref).fragment)
                if destination.lower().endswith((".xhtml", ".html", ".htm")) and fragment:
                    matches = anchors.get(fragment, [])
                    if len(matches) == 1:
                        bind(destination, matches[0], "unique_anchor")
                refs = image_refs if destination.lower().endswith((".jpg", ".jpeg", ".png")) else css_refs if destination.lower().endswith(".css") else None
                if refs is not None and destination not in refs:
                    refs.append(destination)
    # Only infer order-based asset names when the counts agree. Partial counts
    # cannot establish which named resource is missing.
    order_candidates = [] if structure else [
        (image_refs, [a for a in assets if a["type"].startswith("image/")]),
        (css_refs, [a for a in assets if a["type"] == "text/css"]),
    ]
    for references, candidates in order_candidates:
        if len(references) == len(candidates):
            for reference, candidate in zip(references, candidates):
                bind(reference, candidate, "capture_reference_order")

    missing_spine, missing_chapters = [], []
    reading_order = "first_unique_capture"
    if structure:
        document_paths = {doc["path"]: doc for doc in documents}
        ordered = []
        for reference in structure["spine"]:
            target = aliases.get(reference)
            if target in document_paths and document_paths[target] not in ordered:
                ordered.append(document_paths[target])
            else:
                missing_spine.append(reference)
        remaining = [doc for doc in documents if doc not in ordered]
        # Name what is missing and where it belongs. A page that may be one of the
        # captured but unidentified documents is not claimed to be missing.
        entries = {}
        for node in navigation[0]["root"].xpath('//*[local-name()="navPoint"]') if navigation else []:
            path = unquote(urlsplit(node.xpath('string(*[local-name()="content"]/@src)')).path)
            label = " ".join(node.xpath('string(*[local-name()="navLabel"])').split())
            entries.setdefault(path, {"label": label, "depth": len(node.xpath('ancestor::*[local-name()="navPoint"]'))})
        sizes = {item["href"]: item.get("expected_size") for item in structure["items"]}
        unidentified, following = {len(doc["data"]) for doc in remaining}, None
        for reference in reversed(structure["spine"]):
            if aliases.get(reference) in document_paths:
                following = aliases[reference]
            elif sizes.get(reference) not in unidentified:
                missing_chapters.insert(0, {"path": reference, "before": following, **entries.get(reference, {})})
        documents = ordered + remaining
        reading_order = "source_spine" if not remaining else "source_spine_with_unmapped_captures"

    cover_image = aliases.get(structure.get("cover_image")) if structure else None
    cover_page = aliases.get(structure.get("cover_page")) if structure else None
    cover_method = "source_opf" if cover_image else None
    if not structure:
        cover_image = next((target for path, target in aliases.items()
                            if re.fullmatch(r"cover1?|front[-_]?cover", Path(path).stem, flags=re.I)
                            and target.startswith("Images/")), None)
        cover_page = next((target for path, target in aliases.items()
                           if Path(path).stem.casefold() == "cover" and target.startswith("Text/")), None)
        cover_method = "filename_inference" if cover_image else None

    missing = []
    files = {}
    for asset in assets:
        if asset["type"] != "text/css":
            files[asset["path"]] = asset["data"]
            continue
        original = next((p for p, target in aliases.items() if target == asset["path"]), "Styles/unknown.css")
        css = asset["data"].decode("utf-8-sig")

        def css_url(match):
            reference = match.group(1).strip(" \t\r\n\"'")
            if urlsplit(reference).scheme or reference.startswith("#"):
                return match.group(0)
            path = _path(original, reference)
            key = re.sub(r"[^a-z0-9]", "", Path(path).stem.casefold())
            matches = [f for f in fonts if key in {re.sub(r"[^a-z0-9]", "", n.casefold()) for n in f["names"]}]
            if len(matches) == 1:
                bind(path, matches[0], "font_postscript_name")
            if path not in aliases:
                missing.append({"source": asset["source"], "reference": reference})
                return "url('')"
            return "url('" + posixpath.relpath(aliases[path], posixpath.dirname(asset["path"])) + "')"

        css = re.sub(r"url\((.*?)\)", css_url, css)
        css = re.sub(r"@font-face\s*\{[^}]*url\(''\)[^}]*\}", "", css)
        css = css.replace("url('')", "none")
        files[asset["path"]] = css.encode("utf-8")
    for font in fonts:
        files[font["path"]] = font["data"]

    for index, doc in enumerate(documents):
        root = doc["root"]
        original = original_paths.get(doc["path"], posixpath.join(default_dir, "unknown.xhtml"))
        head = root.find("{" + XHTML + "}head")
        if head is None:
            head = ET.Element("{" + XHTML + "}head")
            root.insert(0, head)
        title_node = head.find("{" + XHTML + "}title")
        if title_node is None:
            title_node = ET.SubElement(head, "{" + XHTML + "}title")
        if not title_node.text:
            title_node.text = doc.get("label", f"본문 {index + 1}")
        doc.setdefault("label", title_node.text)
        if doc["path"] == cover_page:
            root.find("{" + XHTML + "}body").set("{" + EPUB + "}type", "cover")
        for element in list(root.iter()):
            if not isinstance(element.tag, str):
                continue
            for attribute in ("src", "href", "{http://www.w3.org/1999/xlink}href"):
                reference = element.get(attribute)
                if not reference or urlsplit(reference).scheme or urlsplit(reference).netloc:
                    continue
                url = urlsplit(reference)
                destination = _path(original, reference)
                if not url.path:
                    target = doc["path"]
                else:
                    target = aliases.get(destination)
                if target:
                    element.set(attribute, posixpath.relpath(target, posixpath.dirname(doc["path"])) + ("#" + url.fragment if url.fragment else ""))
                else:
                    missing.append({"source": doc["source"], "reference": reference})
                    del element.attrib[attribute]
                    if ET.QName(element).localname == "img":
                        element.tag = "{" + XHTML + "}span"
                        element.text = "[이미지 미수집]"
        files[doc["path"]] = _serialized(root)

    missing_nav = [reference for _, reference in nav_items if unquote(urlsplit(reference).path) not in aliases]
    uid = "urn:uuid:" + str(uuid5(NAMESPACE_URL, session_info(directory)["id"]))
    nav = ET.Element("{" + XHTML + "}html", nsmap={None: XHTML, "epub": EPUB}, lang="ko")
    head = ET.SubElement(nav, "{" + XHTML + "}head")
    ET.SubElement(head, "{" + XHTML + "}title").text = title
    body = ET.SubElement(nav, "{" + XHTML + "}body")
    toc = ET.SubElement(body, "{" + XHTML + "}nav", attrib={"{" + EPUB + "}type": "toc"})
    ET.SubElement(toc, "{" + XHTML + "}h1").text = "목차"
    ol = ET.SubElement(toc, "{" + XHTML + "}ol")
    by_path = {doc["path"]: doc for doc in documents}

    def link(reference):
        url = urlsplit(reference)
        doc = by_path.get(aliases.get(unquote(url.path)))
        if not doc:
            return None, ""
        return doc["path"] + ("#" + url.fragment if unquote(url.fragment) in doc["ids"] else ""), doc["label"]

    for nav_map in navigation[0]["root"].xpath('//*[local-name()="navMap"]') if navigation else []:
        ol.extend(_toc_items(nav_map, link))
    # Pages the original leaves out of its contents stay out; they keep their place in the reading order.
    for doc in [] if len(ol) else documents:
        li = ET.SubElement(ol, "{" + XHTML + "}li")
        ET.SubElement(li, "{" + XHTML + "}a", href=doc["path"]).text = doc["label"]
    if cover_page:
        landmarks = ET.SubElement(body, "{" + XHTML + "}nav", attrib={"{" + EPUB + "}type": "landmarks", "hidden": "hidden"})
        li = ET.SubElement(ET.SubElement(landmarks, "{" + XHTML + "}ol"), "{" + XHTML + "}li")
        ET.SubElement(li, "{" + XHTML + "}a", href=cover_page, attrib={"{" + EPUB + "}type": "cover"}).text = "표지"
    files["nav.xhtml"] = _serialized(nav)
    package = ET.Element("{" + OPF + "}package", nsmap={None: OPF}, version="3.0", attrib={"unique-identifier": "book-id"})
    metadata = ET.SubElement(package, "{" + OPF + "}metadata", nsmap={"dc": DC})
    ET.SubElement(metadata, "{" + DC + "}identifier", id="book-id").text = uid
    ET.SubElement(metadata, "{" + DC + "}title").text = title
    ET.SubElement(metadata, "{" + DC + "}language").text = structure["language"] if structure else "ko"
    if structure and structure.get("creator"):
        ET.SubElement(metadata, "{" + DC + "}creator").text = structure["creator"]
    ET.SubElement(metadata, "{" + OPF + "}meta", property="dcterms:modified").text = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    manifest = ET.SubElement(package, "{" + OPF + "}manifest")
    ids = {}
    media = {".xhtml": "application/xhtml+xml", ".jpg": "image/jpeg", ".png": "image/png", ".css": "text/css", ".ttf": "font/ttf", ".otf": "font/otf"}
    for index, path in enumerate(files):
        ids[path] = f"item{index}"
        item = ET.SubElement(manifest, "{" + OPF + "}item", id=ids[path], href=path, attrib={"media-type": media[Path(path).suffix]})
        if path == "nav.xhtml":
            item.set("properties", "nav")
        elif path == cover_image:
            item.set("properties", "cover-image")
    if cover_image in ids:
        ET.SubElement(metadata, "{" + OPF + "}meta", name="cover", content=ids[cover_image])
    spine = ET.SubElement(package, "{" + OPF + "}spine")
    for doc in documents:
        ET.SubElement(spine, "{" + OPF + "}itemref", idref=ids[doc["path"]])
    if cover_page:
        guide = ET.SubElement(package, "{" + OPF + "}guide")
        ET.SubElement(guide, "{" + OPF + "}reference", type="cover", title="표지", href=cover_page)
    files["content.opf"] = _serialized(package)
    container = b'<?xml version="1.0"?><container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/></rootfiles></container>'
    output, previous_outputs, session_id = output_path(directory, output_dir, title)
    temporary = output.with_suffix(".epub.tmp")
    try:
        with ZipFile(temporary, "w", compression=ZIP_DEFLATED) as archive:
            archive.writestr("mimetype", b"application/epub+zip", compress_type=ZIP_STORED)
            archive.writestr("META-INF/container.xml", container)
            for path, data in files.items():
                archive.writestr("OEBPS/" + path, data)
        temporary.replace(output)
    finally:
        temporary.unlink(missing_ok=True)
    report = {"output": str(output), "capture": str(directory), "title": title, "session_id": session_id,
              "documents": len(documents), "images": sum(a["type"].startswith("image/") for a in assets),
              "fonts": len(fonts), "missing_references": missing, "missing_navigation": missing_nav,
              "skipped": skipped, "inferred_mappings": inferences,
              "reading_order": reading_order, "missing_spine": missing_spine, "missing_chapters": missing_chapters,
              "expected_documents": len(structure["spine"]) if structure else None,
              "source_opf": structure["opf_path"] if structure else None,
              "cover_image": cover_image, "cover_page": cover_page, "cover_method": cover_method,
              "coverage": "captured_snapshot_not_full_book_verified"}
    output.with_suffix(".report.json").write_text(json.dumps(report, ensure_ascii=False, indent=2), encoding="utf-8")
    retire_previous(output, previous_outputs, session_id)
    return report
