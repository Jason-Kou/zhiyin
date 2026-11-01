"""Bounded local timing logs. Records metadata only, never speech or prompts."""

import json
import logging
from logging.handlers import RotatingFileHandler
import os
import threading
import time

_logger = None
_lock = threading.Lock()


def record_performance(fields: dict):
    global _logger
    try:
        with _lock:
            if _logger is None:
                path = os.environ.get("ZHIYIN_PERFORMANCE_LOG", os.path.expanduser("~/.zhiyin/logs/server-latency.jsonl"))
                os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
                handler = RotatingFileHandler(path, maxBytes=1024 * 1024, backupCount=2, encoding="utf-8")
                handler.setFormatter(logging.Formatter("%(message)s"))
                _logger = logging.getLogger("zhiyin.performance")
                _logger.propagate = False
                _logger.setLevel(logging.INFO)
                _logger.addHandler(handler)
        _logger.info(json.dumps({"timestamp": time.time(), **fields}, ensure_ascii=False))
    except Exception:
        # Diagnostics must never turn a successful transcription into an error.
        pass
