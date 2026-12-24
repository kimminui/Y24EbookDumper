import logging

import config
from utils.file import has_pdf_header, save_bytes_to_pdf

_logger = logging.getLogger(__name__)


def on_message(message: dict, data: bytes | None, capture=None, epub_exporter=None, output_dir=None):
    if message["type"] == "error":
        _logger.error("후킹 스크립트 오류: %s", message.get("stack", message))
        return
    if message["type"] != "send":
        return

    payload = message.get("payload")
    if not isinstance(payload, dict):
        return
    if payload.get("event") == "hook_status":
        _logger.info("후킹 상태: %s", payload.get("message"))
        return
    if capture is not None:
        try:
            record = capture.receive(payload, data)
            if record and "decryption_complete" in record:
                _logger.info("리소스 저장: %s (%s, %d bytes, Final=%d bytes)", record["file"], record["kind"], record["size"], record["final_bytes"])
                if epub_exporter is not None:
                    epub_exporter.notify(record)
                else:
                    previous = capture.directory
                    capture.apply_book_title()
                    if previous != capture.directory:
                        _logger.info("수집 폴더 이름 변경: %s", capture.directory)
            elif record:
                _logger.info("진단 저장: %s (%s, %d bytes)", record["file"], record["kind"], record["size"])
        except Exception:
            _logger.exception("진단 데이터 저장 실패")
        return

    if payload.get("event") != "decrypted_data" or not data:
        return

    bytes_to_read = min(len(data), config.PREVIEW_LEN)
    preview_data = data[:bytes_to_read]
    hex_string = "".join(f"{b:02x}" for b in preview_data)
    ascii_string = "".join(chr(b) if 32 <= b <= 126 else "." for b in preview_data)

    _logger.info(f"복호화 데이터 수신 ({len(data)} bytes)")
    _logger.info(f"복호화 데이터 HEX   : {hex_string}" f"{'...' if len(data) > bytes_to_read else ''}")
    _logger.info(f"복호화 데이터 ASCII : {ascii_string}" f"{'...' if len(data) > bytes_to_read else ''}")

    if has_pdf_header(data):
        saved_path = save_bytes_to_pdf(data, output_dir or config.OUTPUT_DIR)
        if saved_path:
            _logger.info(f"PDF 저장 완료: {saved_path}")
        else:
            _logger.info("PDF 저장 실패")
        return saved_path
