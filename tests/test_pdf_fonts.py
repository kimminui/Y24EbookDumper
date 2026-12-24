import os
import tempfile
import unittest

import pikepdf

from utils.pdf_fonts import OFFSETS, _dict, _index, merge_fonts, read_cid_cff, write_cid_cff


def num(n):
    return b"\x1d" + n.to_bytes(4, "big", signed=True)


FIXED = (((0x0C1E, num(391) + num(392) + num(0)),), (b"Adobe", b"Korea1"), ())
TOP = _dict(num(391) + num(392) + num(0) + b"\x0c\x1e" + num(9) + b"\x0c\x22" + num(0) + b"\x0f" + num(0) + b"\x0c\x25"
            + num(0) + b"\x11" + num(0) + b"\x0c\x24")
KIND = (num(0) + num(0) + b"\x12", num(5) + b"\x0a" + num(0) + b"\x13", (b"\x0b", b"shared" * 2000 + b"\x0b"))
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


class PdfFontTests(unittest.TestCase):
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

    def test_the_pieces_on_every_page_become_one_font(self):
        document(self.path, [subset([1, 2]), subset([2, 40]), subset([300], OTHER)])
        before = os.path.getsize(self.path)
        # 숫자 0의 모양은 조각마다 같아야 하므로 다른 글꼴 사전을 쓴 조각은 충돌로 남습니다.
        self.assertEqual(merge_fonts(self.path), 0)
        self.assertEqual(os.path.getsize(self.path), before)
        document(self.path, [subset([1, 2]), subset([2, 40]), subset([300])])
        self.assertEqual(merge_fonts(self.path), 1)
        count, data = programs(self.path)
        self.assertEqual(count, 1)
        self.assertEqual(sorted(read_cid_cff(data[0])[3]), [0, 1, 2, 40, 300])
        with pikepdf.open(self.path) as pdf:
            self.assertEqual(len({str(p.Resources.Font.F1.BaseFont) for p in pdf.pages}), 1)
        self.assertEqual(os.listdir(self.folder), ["a.pdf"])

    def test_fonts_that_disagree_or_cannot_be_read_stay_as_they_are(self):
        for pieces in ([subset([1]), subset([1], shapes=lambda c: b"\x8b\x8b\x0e" if c else shape(0))], [b"\1\0\4\4broken", b"\1\0\4\4"]):
            document(self.path, pieces)
            with open(self.path, "rb") as f:
                before = f.read()
            self.assertEqual(merge_fonts(self.path), 0)
            with open(self.path, "rb") as f:
                self.assertEqual(f.read(), before)


if __name__ == "__main__":
    unittest.main()
