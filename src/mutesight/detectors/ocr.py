"""On-screen text detector for streaming-app ad markers.

Most ad-supported streaming apps show something like "Ad 1 of 3", "Ad · 0:24"
or "Your program will resume shortly". OCR finds that; absence proves nothing,
so this detector only ever votes AD (or stays silent).

Backend: rapidocr-onnxruntime (pip install "mutesight[ocr]"), runs offline on CPU.
OCR is slow-ish, so it runs every `interval_s` and its last positive result is
held for 1.5x that interval.
"""

from __future__ import annotations

import logging
import re

import numpy as np

from ..types import Verdict, Vote
from .base import Detector

log = logging.getLogger(__name__)

DEFAULT_PATTERNS = [
    r"^ad$",
    r"\bad\s*\d+\s*(of|/)\s*\d+\b",
    r"\bads?\s*[·•:|-]?\s*\d{1,2}:\d{2}\b",
    r"\badvertisement\b",
    r"\bcommercial break\b",
    r"\b(will|to) (resume|return|continue)\b",
    r"\bsponsored\b",
]


class _RapidOCR:
    def __init__(self):
        from rapidocr_onnxruntime import RapidOCR  # type: ignore

        self.engine = RapidOCR()

    def __call__(self, img: np.ndarray) -> list[str]:
        result, _ = self.engine(img)
        return [r[1] for r in (result or [])]


class OCRDetector(Detector):
    name = "ocr"

    def __init__(self, rects=None, patterns=None, interval_s: float = 1.0, backend=None):
        self.rects = [tuple(int(v) for v in r) for r in (rects or [])]
        self.patterns = [re.compile(p, re.I) for p in (patterns or DEFAULT_PATTERNS)]
        self.interval_s = float(interval_s)
        self.backend = backend or _RapidOCR()
        self._last_run = float("-inf")
        self._last_hit: tuple[float, Vote] | None = None

    @classmethod
    def from_config(cls, dcfg: dict) -> "OCRDetector | None":
        try:
            return cls(dcfg.get("rects"), dcfg.get("patterns"), dcfg.get("interval_s", 1.0))
        except ImportError:
            log.error('OCR enabled but rapidocr is not installed: pip install "mutesight[ocr]"')
            return None

    def _crops(self, screen):
        if not self.rects:
            return [screen]
        return [screen[y:y + h, x:x + w] for x, y, w, h in self.rects]

    def match(self, texts: list[str]) -> str | None:
        for t in texts:
            t = t.strip()
            for p in self.patterns:
                if p.search(t):
                    return t
        return None

    def analyze(self, screen: np.ndarray, now: float) -> Vote | None:
        if now - self._last_run >= self.interval_s:
            self._last_run = now
            texts: list[str] = []
            for crop in self._crops(screen):
                try:
                    texts.extend(self.backend(crop))
                except Exception as e:  # never let OCR crash the loop
                    log.debug("OCR failed: %s", e)
            hit = self.match(texts)
            self._last_hit = (now, Vote(self.name, Verdict.AD, 0.95, f'text "{hit}"')) if hit else None
        if self._last_hit and now - self._last_hit[0] <= self.interval_s * 1.5:
            return self._last_hit[1]
        return None
