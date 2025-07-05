import os
import uuid
from io import BytesIO

import pikepdf


def has_pdf_header(data: bytes) -> bool:
    return data.startswith(b"%PDF")


def save_bytes_to_pdf(data: bytes, output_dir: str) -> str | None:
    os.makedirs(output_dir, exist_ok=True)
    with pikepdf.open(BytesIO(data)) as pdf:
        path = f"{output_dir}/{uuid.uuid4()}.pdf"
        pdf.save(path)

    return path


def load_hook_script(path: str) -> str:
    with open(path, "r") as f:
        return f.read()
