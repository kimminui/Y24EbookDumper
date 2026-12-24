"""서가 앱이 쪽마다 따로 만든 PDF 조각을 책 한 권으로 묶습니다.

그림과 글꼴을 풀었다 다시 압축하지 않고 받은 그대로 옮기므로 빠르고, 화질도 그대로입니다.
"""
import json
import resource
from pathlib import Path

import pikepdf

from utils.pdf_fonts import merge_fonts


def _allow_open_files(count):
    """조각은 저장이 끝날 때까지 모두 열려 있어야 합니다."""
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    wanted = count + 256
    if soft != resource.RLIM_INFINITY and soft < wanted:
        resource.setrlimit(resource.RLIMIT_NOFILE, (wanted if hard == resource.RLIM_INFINITY else min(wanted, hard), hard))


def bind_pdf(folder, output):
    """folder의 frame.pdf(쪽 번호와 책갈피)에 plan.json이 말하는 자리마다 조각을 얹어 output에 씁니다."""
    folder = Path(folder)
    plan = json.loads((folder / "plan.json").read_text("utf-8"))
    _allow_open_files(len(plan))
    pieces = []
    try:
        with pikepdf.open(folder / "frame.pdf") as pdf:
            if len(pdf.pages) != len(plan):
                raise ValueError("쪽 수가 맞지 않습니다")
            for page, item in zip(pdf.pages, plan):
                piece = pikepdf.open(folder / Path(item["file"]).name)
                pieces.append(piece)
                form = pdf.copy_foreign(piece.pages[0].as_form_xobject())
                left, bottom, right, top = (float(v) for v in form.BBox)
                x0, y0, x1, y1 = item["area"]
                width, height = right - left, top - bottom
                scale = min((x1 - x0) / width, (y1 - y0) / height, item.get("scale") or float("inf"))
                x = x0 + (x1 - x0 - width * scale) / 2 - left * scale
                y = (y0 + (y1 - y0 - height * scale) / 2 if item["middle"] else y1 - height * scale) - bottom * scale
                page.obj["/Resources"] = pikepdf.Dictionary(page.obj.get("/Resources", {}))     # 쪽끼리 같은 사전을 쓰지 않게
                name = page.add_resource(form, pikepdf.Name.XObject)
                page.contents_add(f"q {scale:.6f} 0 0 {scale:.6f} {x:.4f} {y:.4f} cm {name} Do Q".encode(), prepend=True)
            merge_fonts(pdf)
            pdf.save(output, object_stream_mode=pikepdf.ObjectStreamMode.generate)
    finally:
        for piece in pieces:
            piece.close()
