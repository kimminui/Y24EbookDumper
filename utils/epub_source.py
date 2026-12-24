"""Read the viewer's clear OPF index; never modify its book files."""

from hashlib import sha256
import json
from pathlib import Path
import posixpath
import struct
from urllib.parse import unquote, urlsplit

from lxml import etree as ET

DEFAULT_BOOK_ROOT = Path.home() / "Library/Containers/com.yes24.macEBook/Data/Documents/YES24eBook"


def _parse(path):
    return ET.fromstring(path.read_bytes(), ET.XMLParser(load_dtd=False, resolve_entities=False, no_network=True))


def _title(root):
    return root.xpath('string(//*[local-name()="metadata"]/*[local-name()="title"])').strip()


def _index(opf, root):
    book_dir = opf.parent.parent.resolve()
    items = []
    for element in root.xpath('//*[local-name()="manifest"]/*[local-name()="item"]'):
        href = element.get("href", "")
        url = urlsplit(href)
        item = {"id": element.get("id"), "href": posixpath.normpath(unquote(url.path)),
                "media_type": element.get("media-type"), "properties": element.get("properties", "")}
        source = (opf.parent / unquote(url.path)).resolve()
        if not url.scheme and not url.netloc and source.is_relative_to(book_dir) and source.is_file():
            size = source.stat().st_size
            with source.open("rb") as file:
                prefix = file.read(32)
            if len(prefix) == 32:
                plain_size, cipher_size = struct.unpack_from("<II", prefix)
                # Observed YES24 resource header: two lengths and 32 bytes overhead.
                # Use it only when all length constraints agree; no decryption here.
                if cipher_size + 32 == size and 0 <= cipher_size - plain_size <= 16 and cipher_size % 16 == 0:
                    item.update(expected_size=plain_size, size_source="viewer_header")
            if "expected_size" not in item:
                item.update(expected_size=size, clear_sha256=sha256(source.read_bytes()).hexdigest(), size_source="clear_file")
        items.append(item)
    by_id = {item["id"]: item for item in items}
    spine = [by_id[node.get("idref")]["href"] for node in root.xpath('//*[local-name()="spine"]/*[local-name()="itemref"]') if node.get("idref") in by_id]
    cover = next((item["href"] for item in items if "cover-image" in item["properties"].split()), None)
    if not cover:
        cover_id = root.xpath('string(//*[local-name()="metadata"]/*[local-name()="meta" and @name="cover"]/@content)')
        cover = by_id.get(cover_id, {}).get("href")
    cover_page = root.xpath('string(//*[local-name()="guide"]/*[local-name()="reference" and @type="cover"]/@href)')
    if not cover_page:
        cover_page = next((path for path in spine if Path(path).stem.casefold() == "cover"), None)
    return {"title": _title(root), "opf_path": str(opf), "items": items, "spine": spine,
            "cover_image": cover, "cover_page": unquote(urlsplit(cover_page).path) if cover_page else None,
            "creator": root.xpath('string(//*[local-name()="metadata"]/*[local-name()="creator"])').strip(),
            "language": root.xpath('string(//*[local-name()="metadata"]/*[local-name()="language"])').strip() or "ko"}


def discover_structure(title, capture_dir, book_root=None):
    """Pin a uniquely title-matched source; refresh sizes as download fills it."""
    book_root = Path(book_root) if book_root is not None else DEFAULT_BOOK_ROOT
    snapshot = Path(capture_dir) / "source-structure.json"
    existing = None
    if snapshot.is_file():
        existing = json.loads(snapshot.read_text(encoding="utf-8"))
        if existing.get("title") != title:
            existing = None
    candidates = []
    if existing:
        pinned = Path(existing["opf_path"])
        if pinned.is_relative_to(book_root) and pinned.is_file():
            candidates = [pinned]
        else:
            return existing
    else:
        for opf in book_root.glob("*/OEBPS/*.opf"):
            try:
                if _title(_parse(opf)) == title:
                    candidates.append(opf)
            except (OSError, ET.XMLSyntaxError):
                continue
    if len(candidates) != 1:
        return None
    try:
        structure = _index(candidates[0], _parse(candidates[0]))
    except (OSError, ValueError, ET.XMLSyntaxError):
        return existing
    temporary = snapshot.with_suffix(".json.tmp")
    temporary.write_text(json.dumps(structure, ensure_ascii=False, indent=2), encoding="utf-8")
    temporary.replace(snapshot)
    return structure
