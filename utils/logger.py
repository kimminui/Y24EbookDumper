import logging
import sys
from colorama import Fore, Back, Style, init as colorama_init

colorama_init(autoreset=True)


class _ColourFormatter(logging.Formatter):
    LEVEL_COLOURS = {
        logging.DEBUG: Back.BLACK + Style.BRIGHT,
        logging.INFO: Fore.BLUE + Style.BRIGHT,
        logging.WARNING: Fore.YELLOW + Style.BRIGHT,
        logging.ERROR: Fore.RED,
        logging.CRITICAL: Back.RED,
    }

    def __init__(self):
        super().__init__('%(asctime)s %(levelname)-8s %(name)s %(message)s', '%H:%M:%S')

    def format(self, record):
        colour = self.LEVEL_COLOURS.get(record.levelno, '')
        reset = Style.RESET_ALL

        # 기본 포맷 적용
        message = super().format(record)

        # 색상 입히기
        message = f'{Fore.LIGHTBLACK_EX}{record.asctime}{reset} {colour}{record.levelname:<8}{reset} {Fore.MAGENTA}{record.name}{reset} {record.getMessage()}'

        # 예외 정보 색상 처리
        if record.exc_info:
            record.exc_text = f'{Fore.RED}{self.formatException(record.exc_info)}{reset}'
            message += '\n' + record.exc_text

        return message


def stream_supports_colour(stream) -> bool:
    # 간단한 터미널 색 지원 확인 (Windows+Colorama 포함)
    return hasattr(stream, "isatty") and stream.isatty()


def setup_logging(
    *,
    handler: logging.Handler = None,
    formatter: logging.Formatter = None,
    level: int = logging.INFO,
    root: bool = True,
) -> None:
    if handler is None:
        handler = logging.StreamHandler(sys.stdout)

    if formatter is None:
        if isinstance(handler, logging.StreamHandler) and stream_supports_colour(handler.stream):
            formatter = _ColourFormatter()
        else:
            formatter = logging.Formatter(
                '[{asctime}] [{levelname:<8}] {name}: {message}', '%Y-%m-%d %H:%M:%S', style='{'
            )

    if root:
        logger = logging.getLogger()
    else:
        library, _, _ = __name__.partition('.')
        logger = logging.getLogger(library)

    handler.setFormatter(formatter)
    logger.setLevel(level)
    logger.addHandler(handler)