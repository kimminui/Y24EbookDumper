from extractors.yes24 import start_yes_24_hooking
from utils.logger import setup_logging


if __name__ == "__main__":
    setup_logging(root=True)
    start_yes_24_hooking()
