import json
import os
import tempfile
import unittest

import pikepdf

from utils.pdf_book import bind_pdf
from utils.pdf_fonts import OFFSETS, _dict, _index, _write_index, merge_fonts, read_cid_cff, write_cid_cff


def num(n):
    return b"\x1d" + n.to_bytes(4, "big", signed=True)


FIXED = (((0x0C1E, num(391) + num(392) + num(0)),), _write_index([b"Adobe", b"Korea1"]), _write_index([]))
TOP = _dict(num(391) + num(392) + num(0) + b"\x0c\x1e" + num(9) + b"\x0c\x22" + num(0) + b"\x0f" + num(0) + b"\x0c\x25"
            + num(0) + b"\x11" + num(0) + b"\x0c\x24")
KIND = (num(0) + num(0) + b"\x12", num(5) + b"\x0a" + num(0) + b"\x13", _write_index([b"\x0b", b"shared" * 2000 + b"\x0b"]))
OTHER = (num(0) + num(0) + b"\x12", num(7) + b"\x0a", None)


def shape(n):
    return bytes([139 + n % 50, 14])


def subset(cids, kind=KIND, shapes=shape):
    return write_cid_cff(b"AAAAAA+Test", TOP, FIXED, {c: (shapes(c), kind) for c in {0, *cids}})


def document(path, programs):
    pdf = pikepdf.new()
    for n, data in enumerate(programs):
        name = pikepdf.Name(f"/AAAAA{chr(65 + n)}+Test")
        program = pdf.make_indirect(pdf.make_stream(data, Subtype=pikepdf.Name.CIDFontType0C))
        descriptor = pdf.make_indirect(pikepdf.Dictionary(Type=pikepdf.Name.FontDescriptor, FontName=name, FontFile3=program))
        inner = pdf.make_indirect(pikepdf.Dictionary(Type=pikepdf.Name.Font, Subtype=pikepdf.Name.CIDFontType0, BaseFont=name, FontDescriptor=descriptor))
        font = pdf.make_indirect(pikepdf.Dictionary(Type=pikepdf.Name.Font, Subtype=pikepdf.Name.Type0, BaseFont=name,
                                                    Encoding=pikepdf.Name("/Identity-H"), DescendantFonts=pikepdf.Array([inner])))
        page = pdf.add_blank_page()
        page.Resources = pikepdf.Dictionary(Font=pikepdf.Dictionary(F1=font))
        page.Contents = pdf.make_stream(b"BT /F1 9 Tf ET")
    pdf.save(path)


def programs(path):
    with pikepdf.open(path) as pdf:
        fonts = [p.Resources.Font.F1.DescendantFonts[0].FontDescriptor.FontFile3 for p in pdf.pages]
        return len({f.objgen for f in fonts}), [f.read_bytes() for f in fonts]


class FontTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder, self.path = folder.name, os.path.join(folder.name, "a.pdf")

    def test_a_written_font_reads_back_the_same(self):
        glyphs = {0: (shape(0), KIND), 7: (shape(7), OTHER), 300: (shape(300), KIND)}
        data = write_cid_cff(b"AAAAAA+Test", TOP, FIXED, glyphs)
        name, top, fixed, back = read_cid_cff(data)
        self.assertEqual((name, fixed, back), (b"AAAAAA+Test", FIXED, glyphs))
        self.assertEqual(next(n for op, _, n in top if op == 0x0C22), [301])
        self.assertTrue(all(0 < n[-1] < len(data) for op, _, n in top if op in OFFSETS))
        with self.assertRaises(ValueError):
            _index(b"\0\2\1\1\9\3", 0)

    def merge(self):
        with pikepdf.open(self.path, allow_overwriting_input=True) as pdf:
            count = merge_fonts(pdf)
            pdf.save(self.path)
        return count

    def test_the_pieces_on_every_page_become_one_font(self):
        document(self.path, [subset([1, 2]), subset([2, 40]), subset([300])])
        self.assertEqual(self.merge(), 1)
        count, data = programs(self.path)
        self.assertEqual(count, 1)
        self.assertEqual(sorted(read_cid_cff(data[0])[3]), [0, 1, 2, 40, 300])
        with pikepdf.open(self.path) as pdf:
            self.assertEqual(len({str(p.Resources.Font.F1.BaseFont) for p in pdf.pages}), 1)

    def test_fonts_that_disagree_or_cannot_be_read_stay_as_they_are(self):
        for pieces in ([subset([1]), subset([1], shapes=lambda c: b"\x8b\x8b\x0e" if c else shape(0))], [subset([1]), subset([2], OTHER)],
                       [b"\1\0\4\4broken", b"\1\0\4\4"]):
            document(self.path, pieces)
            self.assertEqual(self.merge(), 0)
            self.assertEqual(programs(self.path), (2, pieces))


class BindTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = folder.name

    def write(self, name, sizes, draw=b""):
        pdf = pikepdf.new()
        for size in sizes:
            pdf.add_blank_page(page_size=size).Contents = pdf.make_stream(draw)
        pdf.save(os.path.join(self.folder, name))

    def bind(self, plan):
        with open(os.path.join(self.folder, "plan.json"), "w") as f:
            json.dump(plan, f)
        out = os.path.join(self.folder, "book.pdf")
        bind_pdf(self.folder, out)
        return out

    def test_every_piece_is_laid_on_its_own_page(self):
        self.write("frame.pdf", [(100, 200)] * 3, b"BT ET")
        self.write("a.pdf", [(50, 80)], b"1 0 0 rg 0 0 50 80 re f")
        self.write("b.pdf", [(200, 200)])
        self.write("c.pdf", [(100, 400)])
        area = [0, 20, 100, 180]
        out = self.bind([{"file": "b.pdf", "area": [0, 0, 100, 200], "middle": True},           # 표지: 쪽을 채우고 가운데
                         {"file": "a.pdf", "area": area, "scale": .5, "middle": False},         # 본문: 정한 배율로 위에서부터
                         {"file": "c.pdf", "area": area, "scale": 1, "middle": False}])         # 쪽보다 긴 조각은 줄입니다
        with pikepdf.open(out) as pdf:
            placed = []
            for page in pdf.pages:
                ops = [(str(op), [float(v) if op == pikepdf.Operator("cm") else str(v) for v in args]) for args, op in pikepdf.parse_content_stream(page)]
                self.assertEqual([op for op, _ in ops], ["q", "cm", "Do", "Q", "BT", "ET"])
                self.assertEqual(list(page.Resources.XObject.keys()), ops[2][1])
                placed.append([ops[1][1][n] for n in (0, 4, 5)])
            self.assertEqual(placed, [[.5, 0, 50], [.5, 37.5, 140], [.4, 30, 20]])
            self.assertIn(b"50 80 re", next(v for _, v in pdf.pages[1].Resources.XObject.items()).read_bytes())

    def test_a_piece_that_is_not_there_is_an_error(self):
        self.write("frame.pdf", [(100, 200)])
        with self.assertRaises(ValueError):
            self.bind([])
        with self.assertRaises(FileNotFoundError):
            self.bind([{"file": "x.pdf", "area": [0, 0, 1, 1], "middle": False}])
        self.assertFalse(os.path.exists(os.path.join(self.folder, "book.pdf")))


if __name__ == "__main__":
    unittest.main()
