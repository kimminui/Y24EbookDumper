import subprocess
import platform
import logging

_logger = logging.getLogger(__name__)


def _find_pid_linux(name: str) -> int | None:
    try:
        result = subprocess.check_output(["ps", "aux"], text=True)
        for line in result.splitlines():
            if name in line and "grep" not in line:
                return int(line.split()[1])
    except Exception as e:
        _logger.error(f"[Linux] 프로세스 검색 오류: {e}")
    return None


def _find_pid_windows(name: str) -> int | None:
    try:
        result = subprocess.check_output(["tasklist"], text=True)
        for line in result.splitlines():
            if name.lower() in line.lower():
                parts = line.split()
                if len(parts) > 1 and parts[1].isdigit():
                    return int(parts[1])
    except Exception as e:
        _logger.error(f"[Windows] 프로세스 검색 오류: {e}")
    return None


def _find_pid_macos(name: str) -> int | None:
    try:
        result = subprocess.check_output(["ps", "aux"], text=True)
        for line in result.splitlines():
            if name in line and "grep" not in line:
                return int(line.split()[1])
    except Exception as e:
        _logger.error(f"[macOS] 프로세스 검색 오류: {e}")
    return None


def find_pid_by_name(name: str) -> int | None:
    system = platform.system()
    if system == "Linux":
        return _find_pid_linux(name)
    elif system == "Windows":
        return _find_pid_windows(name)
    elif system == "Darwin":  # macOS
        return _find_pid_macos(name)
    else:
        _logger.error(f"지원하지 않는 OS: {system}")
        return None
