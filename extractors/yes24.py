import sys
import logging
import frida

import config
from utils.process import find_pid_by_name
from utils.file import has_pdf_header, save_bytes_to_pdf, load_hook_script

_logger = logging.getLogger(__name__)


TARGET_PROCESS_NAME = "YES24_eBook"
HOOK_SCRIPT_PATH = "hooks/yes24.js"


def on_message(message: dict, data: bytes | None):
    if message["type"] != "send":
        return

    if message["payload"].get("event") != "decrypted_data" or not data:
        return

    bytes_to_read = min(len(data), config.PREVIEW_LEN)
    preview_data = data[:bytes_to_read]
    hex_string = "".join(f"{b:02x}" for b in preview_data)
    ascii_string = "".join(chr(b) if 32 <= b <= 126 else "." for b in preview_data)

    _logger.info(f"복호화 데이터 수신 ({len(data)} bytes)")
    _logger.info(f"복호화 데이터 HEX   : {hex_string}" f"{'...' if len(data) > bytes_to_read else ''}")
    _logger.info(f"복호화 데이터 ASCII : {ascii_string}" f"{'...' if len(data) > bytes_to_read else ''}")

    if has_pdf_header(data):
        saved_path = save_bytes_to_pdf(data, config.OUTPUT_DIR)
        if saved_path:
            _logger.info(f"PDF 저장 완료: {saved_path}")
        else:
            _logger.info("PDF 저장 실패")


def start_yes_24_hooking():
    pid = find_pid_by_name(TARGET_PROCESS_NAME)
    if pid is None:
        _logger.error(f"'{TARGET_PROCESS_NAME}' 프로세스를 찾을 수 없습니다.")
        sys.exit(1)

    _logger.info(f"{TARGET_PROCESS_NAME} (PID: {pid}) 후킹 시작")

    script_code = load_hook_script(HOOK_SCRIPT_PATH)
    if not script_code:
        _logger.error(f"후킹 스크립트 '{HOOK_SCRIPT_PATH}'를 로드할 수 없습니다.")
        sys.exit(1)

    try:
        session = frida.attach(pid)
        script = session.create_script(script_code)
        script.on("message", on_message)
        script.load()

        _logger.info("후킹 시작됨. Ctrl+C 로 종료.")
        sys.stdin.read()

    except KeyboardInterrupt:
        _logger.info("사용자에 의해 종료됨")
    finally:
        session.detach()
        _logger.info("후킹 종료됨")
