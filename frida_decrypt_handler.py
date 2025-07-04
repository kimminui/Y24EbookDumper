import os
import sys
import uuid
import frida
import pikepdf
import subprocess
from io import BytesIO
from datetime import datetime

from colorama import Fore, Style, init

init(autoreset=True)

# 출력용 상수
TIME_COLOR = Fore.LIGHTBLACK_EX
TARGET_PROCESS_NAME = "YES24_eBook"
HOOK_SCRIPT_PATH = "hook.js"
OUTPUT_DIR = "decrypted"
PREVIEW_LEN = 32  # 미리보기 출력 길이 (바이트 단위)


def log(msg: str, color: str = Fore.WHITE):
    timestamp = datetime.now().strftime("%H:%M:%S")
    print(f"{TIME_COLOR}[{timestamp}] {color}{msg}{Style.RESET_ALL}")


def find_pid_by_name(name: str) -> int | None:
    try:
        result = subprocess.check_output(["ps", "aux"], text=True)
        for line in result.splitlines():
            if name in line and "grep" not in line:
                return int(line.split()[1])
    except Exception as e:
        log(f"프로세스 검색 오류: {e}", Fore.RED)
    return None


def has_pdf_header(data: bytes) -> bool:
    return data.startswith(b"%PDF")


def save_pdf(data: bytes) -> str | None:
    try:
        os.makedirs(OUTPUT_DIR, exist_ok=True)
        with pikepdf.open(BytesIO(data)) as pdf:
            log("PDF 감지됨", Fore.GREEN)
            log(f"├─ PDF 버전: {pdf.pdf_version}", Fore.GREEN)
            log(f"└─ 페이지 수: {len(pdf.pages)}", Fore.GREEN)

            path = f"{OUTPUT_DIR}/{uuid.uuid4()}.pdf"
            pdf.save(path)
            return path
    except Exception as e:
        log(f"PDF 저장 실패: {e}", Fore.RED)
        return None


def on_message(message, data):
    if message["type"] != "send":
        return

    if message["payload"].get("event") != "decrypted_data" or not data:
        return

    bytes_to_read = min(len(data), PREVIEW_LEN)
    preview_data = data[:bytes_to_read]
    hex_string = "".join(f"{b:02x}" for b in preview_data)
    ascii_string = "".join(
        chr(b) if 32 <= b <= 126 else "." for b in preview_data
    )

    log(f"복호화 데이터 수신 ({len(data)} bytes)", Fore.CYAN)
    log(f"복호화 데이터 HEX   : {hex_string}"
        f"{'...' if len(data) > PREVIEW_LEN else ''}", Fore.CYAN)
    log(f"복호화 데이터 ASCII : {ascii_string}"
        f"{'...' if len(data) > PREVIEW_LEN else ''}", Fore.CYAN)

    if has_pdf_header(data):
        saved_path = save_pdf(data)
        if saved_path:
            log(f"PDF 저장 완료: {saved_path}", Fore.MAGENTA)
        else:
            log("PDF 저장 실패", Fore.RED)

    log("=" * 80, Fore.LIGHTBLACK_EX)


def load_hook_script(path: str) -> str:
    try:
        with open(path, "r") as f:
            return f.read()
    except Exception as e:
        log(f"후킹 스크립트 로드 실패: {e}", Fore.RED)
        sys.exit(1)


def main():
    log(f"{TARGET_PROCESS_NAME} 후킹 시작", Fore.LIGHTMAGENTA_EX)

    pid = find_pid_by_name(TARGET_PROCESS_NAME)
    if pid is None:
        log(f"'{TARGET_PROCESS_NAME}' 프로세스를 찾을 수 없습니다.", Fore.RED)
        sys.exit(1)

    log(f"PID: {pid}", Fore.LIGHTBLUE_EX)

    script_code = load_hook_script(HOOK_SCRIPT_PATH)

    try:
        session = frida.attach(pid)
        script = session.create_script(script_code)
        script.on("message", on_message)
        script.load()

        log("후킹 시작됨. Ctrl+C 로 종료.", Fore.LIGHTMAGENTA_EX)
        sys.stdin.read()

    except KeyboardInterrupt:
        log("사용자에 의해 종료됨", Fore.YELLOW)
    finally:
        session.detach()
        log("후킹 종료됨", Fore.LIGHTMAGENTA_EX)


if __name__ == "__main__":
    main()