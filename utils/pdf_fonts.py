"""PDF 안에 쪽마다 흩어진 글꼴 조각을 하나로 합칩니다.

맥의 PDF 기능은 쪽마다 글꼴 조각을 따로 넣습니다. OpenType(CFF) 글꼴은 조각마다 공통 부분이 통째로 들어 있어
책 한 권이면 수백 MB가 됩니다. 조각들은 같은 글자 번호(CID)를 쓰므로, 글자 모양을 모아 하나로 만들어 함께 쓰게 합니다.
"""
import os
import tempfile

import pikepdf

CHARSTRINGS, CHARSET, CID_COUNT, FD_ARRAY, FD_SELECT, PRIVATE, SUBRS = 17, 15, 0x0C22, 0x0C24, 0x0C25, 18, 19
OFFSETS = (CHARSET, FD_SELECT, CHARSTRINGS, FD_ARRAY)


def _index(data, at):
    """CFF INDEX의 항목들과 그 끝 위치."""
    count = int.from_bytes(data[at:at + 2], "big")
    if not count:
        return [], at + 2
    size = data[at + 2]
    if not 1 <= size <= 4:
        raise ValueError("CFF INDEX")
    ends = [int.from_bytes(data[at + 3 + n * size:at + 3 + (n + 1) * size], "big") for n in range(count + 1)]
    base = at + 2 + (count + 1) * size
    if ends != sorted(ends) or base + ends[-1] > len(data):
        raise ValueError("CFF INDEX")
    return [data[base + a:base + b] for a, b in zip(ends, ends[1:])], base + ends[-1]


def _write_index(items):
    if not items:
        return b"\0\0"
    ends = [1]
    for item in items:
        ends.append(ends[-1] + len(item))
    size = (ends[-1].bit_length() + 7) // 8
    return len(items).to_bytes(2, "big") + bytes([size]) + b"".join(e.to_bytes(size, "big") for e in ends) + b"".join(items)


def _dict(data):
    """CFF DICT를 (연산자, 피연산자 원문, 정수 피연산자) 목록으로."""
    out, at, start, numbers = [], 0, 0, []
    while at < len(data):
        b = data[at]
        if b <= 21:
            op, size = (0x0C00 | data[at + 1], 2) if b == 12 else (b, 1)
            out.append((op, data[start:at], numbers))
            at += size
            start, numbers = at, []
        elif b == 28:
            numbers.append(int.from_bytes(data[at + 1:at + 3], "big", signed=True)); at += 3
        elif b == 29:
            numbers.append(int.from_bytes(data[at + 1:at + 5], "big", signed=True)); at += 5
        elif b == 30:
            at += 1
            while data[at] & 15 != 15 and data[at] >> 4 != 15:
                at += 1
            numbers.append(None); at += 1
        elif 32 <= b <= 246:
            numbers.append(b - 139); at += 1
        elif 247 <= b <= 250:
            numbers.append((b - 247) * 256 + data[at + 1] + 108); at += 2
        elif 251 <= b <= 254:
            numbers.append(-(b - 251) * 256 - data[at + 1] - 108); at += 2
        else:
            raise ValueError("CFF DICT")
    return out


def _write_dict(entries, values):
    out = b""
    for op, raw, _ in entries:
        if op in values:
            raw = b"".join(b"\x1d" + v.to_bytes(4, "big") for v in values[op])
        out += raw + (bytes([12, op & 255]) if op > 255 else bytes([op]))
    return out


def read_cid_cff(data):
    """CID 글꼴의 공통 부분과 {CID: (글자 모양, 글꼴 사전)}."""
    names, at = _index(data, data[2])
    tops, at = _index(data, at)
    strings, at = _index(data, at)
    shared, _ = _index(data, at)
    top = _dict(tops[0])
    where = {op: n[-1] for op, _, n in top if n}
    if len(names) != 1 or any(op not in where for op in OFFSETS):
        raise ValueError("CID 글꼴이 아닙니다")
    shapes, _ = _index(data, where[CHARSTRINGS])
    count = len(shapes)

    kinds = []
    for item in _index(data, where[FD_ARRAY])[0]:
        entries = _dict(item)
        size, offset = next(n for op, _, n in entries if op == PRIVATE)
        private = data[offset:offset + size]
        local = next((n[0] for op, _, n in _dict(private) if op == SUBRS), None)
        subrs = tuple(_index(data, offset + local)[0]) if local else None
        # 위치는 조각마다 다르므로 비교하지 않게 0으로 둡니다. 쓸 때 다시 정합니다.
        kinds.append((_write_dict(entries, {PRIVATE: [0, 0]}), _write_dict(_dict(private), {SUBRS: [0]}), subrs))

    at, cids = where[CHARSET], [0]
    form, at = data[at], at + 1
    if where[CHARSET] <= 2 or form > 2:
        raise ValueError("CFF charset")
    while len(cids) < count:
        first, at = int.from_bytes(data[at:at + 2], "big"), at + 2
        left = 0
        if form:
            left, at = int.from_bytes(data[at:at + form], "big"), at + form
        cids.extend(range(first, first + left + 1))
    at = where[FD_SELECT]
    if data[at] == 0:
        select = list(data[at + 1:at + 1 + count])
    elif data[at] == 3:
        ranges, select = int.from_bytes(data[at + 1:at + 3], "big"), []
        for n in range(ranges):
            p = at + 3 + 3 * n
            select += [data[p + 2]] * (int.from_bytes(data[p + 3:p + 5], "big") - int.from_bytes(data[p:p + 2], "big"))
    else:
        raise ValueError("CFF FDSelect")
    if len(cids) != count or len(select) != count:
        raise ValueError("CFF 글자 수")
    fixed = (tuple((op, raw) for op, raw, _ in top if op not in OFFSETS and op != CID_COUNT), tuple(strings), tuple(shared))
    return names[0], top, fixed, {c: (shape, kinds[k]) for c, shape, k in zip(cids, shapes, select)}


def write_cid_cff(name, top, fixed, glyphs):
    """read_cid_cff가 돌려준 조각으로 글꼴 하나를 씁니다."""
    cids = sorted(glyphs)
    kinds = list(dict.fromkeys(kind for _, kind in glyphs.values()))
    if cids[0] != 0 or len(kinds) > 255:
        raise ValueError("CFF 합치기")
    number = {k: n for n, k in enumerate(kinds)}
    head = bytes([1, 0, 4, 4]) + _write_index([name])
    middle = _write_index(list(fixed[1])) + _write_index(list(fixed[2]))
    values = {op: [0] for op in OFFSETS} | {CID_COUNT: [cids[-1] + 1]}
    size = len(head) + len(_write_index([_write_dict(top, values)])) + len(middle)

    body = b""
    values[CHARSET] = [size]
    body += b"\0" + b"".join(c.to_bytes(2, "big") for c in cids[1:])
    values[FD_SELECT] = [size + len(body)]
    body += b"\0" + bytes(number[glyphs[c][1]] for c in cids)
    values[CHARSTRINGS] = [size + len(body)]
    body += _write_index([glyphs[c][0] for c in cids])
    fonts = []
    for item, private, subrs in kinds:
        entries = _dict(private)
        if subrs is not None:
            length = len(_write_dict(entries, {SUBRS: [0]}))
            private = _write_dict(entries, {SUBRS: [length]})
        fonts.append(_write_dict(_dict(item), {PRIVATE: [len(private), size + len(body)]}))
        body += private + (_write_index(list(subrs)) if subrs is not None else b"")
    values[FD_ARRAY] = [size + len(body)]
    body += _write_index(fonts)
    return head + _write_index([_write_dict(top, values)]) + middle + body


def merge_fonts(path):
    """같은 글꼴의 조각을 합쳐 파일을 다시 씁니다. 합치지 못하는 글꼴은 그대로 둡니다. 합친 글꼴 수를 돌려줍니다."""
    with pikepdf.open(path) as pdf:
        groups, parsed = {}, {}
        for font in pdf.objects:
            if not isinstance(font, pikepdf.Dictionary) or font.get("/Type") != "/Font" or font.get("/Subtype") != "/Type0":
                continue
            inner = font["/DescendantFonts"][0]
            program = inner.get("/FontDescriptor", {}).get("/FontFile3")
            if program is None or program.get("/Subtype") != "/CIDFontType0C" or "+" not in str(font["/BaseFont"]):
                continue
            key = program.objgen
            try:
                if key not in parsed:
                    parsed[key] = read_cid_cff(program.read_bytes())
            except (ValueError, IndexError, StopIteration, TypeError):
                continue
            name = str(font["/BaseFont"]).split("+", 1)[1]
            groups.setdefault((name, str(font["/Encoding"]), parsed[key][2]), []).append((font, key))
        merged = 0
        for (name, _, fixed), members in groups.items():
            if len({key for _, key in members}) < 2:
                continue
            glyphs, clash = {}, False
            for key in {key for _, key in members}:
                for cid, glyph in parsed[key][3].items():
                    clash |= glyphs.setdefault(cid, glyph) != glyph
            if clash:
                continue
            first, key = members[0]
            try:
                data = write_cid_cff(parsed[key][0], parsed[key][1], fixed, glyphs)
                if read_cid_cff(data)[3].keys() != glyphs.keys():
                    continue
            except (ValueError, IndexError, StopIteration, OverflowError):
                continue
            program = pdf.make_stream(data, Subtype=pikepdf.Name.CIDFontType0C)
            called = first["/BaseFont"]
            for font, _ in members:
                inner = font["/DescendantFonts"][0]
                inner["/FontDescriptor"]["/FontFile3"] = program
                inner["/FontDescriptor"]["/FontName"] = called
                inner["/BaseFont"] = called
                font["/BaseFont"] = called
                if "/CIDSet" in inner["/FontDescriptor"]:
                    del inner["/FontDescriptor"]["/CIDSet"]
            merged += 1
        if not merged:
            return 0
        handle, temporary = tempfile.mkstemp(suffix=".pdf", dir=os.path.dirname(os.path.abspath(path)))
        os.close(handle)
        try:
            pdf.remove_unreferenced_resources()
            pdf.save(temporary, object_stream_mode=pikepdf.ObjectStreamMode.generate, compress_streams=True)
        except BaseException:
            os.unlink(temporary)
            raise
    os.replace(temporary, path)
    return merged
