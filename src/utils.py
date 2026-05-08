# Package imports --------------------------------------------------------------
from pathlib import Path
import logging
import logging.config
from zoneinfo import ZoneInfo
import datetime
import json


# Filepaths --------------------------------------------------------------------
def find_root(marker="renv.lock"):
    path = Path.cwd()
    while path != path.parent:
        if (path / marker).exists():
            return path
        path = path.parent
    raise FileNotFoundError("Project root not found")


ROOT_DIR = find_root()


# JSON config files ------------------------------------------------------------
def read_json(file_path: str, required_fields: list | None) -> dict:
    """Load config from a JSON file."""
    with open(file_path, "r") as f:
        config = json.load(f)

    if required_fields:
        missing = [field for field in required_fields if field not in config]
        if missing:
            logging.error(f"Missing required config fields: {missing}")
            raise KeyError(f"Missing required config fields: {missing}")

    return config


LOG_CFIG = read_json(
    file_path=ROOT_DIR / "logging_config.json",
    required_fields=["level_emojis", "time_format", "time_zone"],
)

# Timezones --------------------------------------------------------------------
TZ = ZoneInfo(LOG_CFIG["time_zone"])


def get_current_year() -> str:
    """
    Return the current calendar year as a 4-character string.

    Returns
    -------
    str
        e.g. "2026"
    """
    return str(datetime.datetime.now(tz=TZ).year)


# Logging ----------------------------------------------------------------------
LEVEL_EMOJIS = {
    logging.DEBUG: LOG_CFIG["level_emojis"]["debug"],
    logging.INFO: LOG_CFIG["level_emojis"]["info"],
    logging.WARNING: LOG_CFIG["level_emojis"]["warning"],
    logging.ERROR: LOG_CFIG["level_emojis"]["error"],
    logging.CRITICAL: LOG_CFIG["level_emojis"]["fatal"],
}


class EmojiFormatter(logging.Formatter):
    def formatTime(self, record, datefmt=None):
        dt = datetime.datetime.fromtimestamp(record.created, tz=TZ)
        if datefmt:
            return dt.strftime(datefmt)
        return dt.isoformat()

    def format(self, record):
        record.levelname = LEVEL_EMOJIS.get(record.levelno, "")
        return super().format(record)


def init_logging(
    script_id,
    consolelevel=logging.DEBUG,
):
    """
    Configure application-wide logging

    Notes
    -----
    This function configures the root logger. It should be called once, early
    in program startup, before any logging calls are made.
    """

    handlers = {
        "console": {
            "class": "logging.StreamHandler",
            "level": consolelevel,
            "formatter": "console_fmt",
        },
    }

    logging_config = {
        "version": 1,
        "disable_existing_loggers": False,
        "formatters": {
            "console_fmt": {
                "()": EmojiFormatter,
                "format": f"%(asctime)s %(levelname)s [{script_id}] %(message)s",
                "datefmt": LOG_CFIG["time_format"],
            },
        },
        "handlers": handlers,
        "root": {
            "level": consolelevel,
            "handlers": list(handlers.keys()),
        },
    }

    logging.config.dictConfig(logging_config)
