"""On-screen text detector for streaming-app ad markers.

Reads "Ad 1 of 3", "Ad · 0:24", "Your program will resume shortly". It is an
instant mute and it also reads the countdown, so the engine can unmute the
moment the last ad's timer hits zero.

OCR takes tens to hundreds of ms, so it runs on a background thread and never
blocks the frame loop. For the fastest reaction, box the badge with
`mutesight calibrate --ad-badge`: the BadgeDetector catches it on the very
next frame and OCR only adds the countdown.

Backend: rapidocr-onnxruntime (pip install "mutesight[ocr]"), offline, CPU.
"""

from __future__ import annotations

import logging
import re
import time
from concurrent.futures import Future, ThreadPoolExecutor
from dataclasses import dataclass

import numpy as np

from ..types import Verdict, Vote
from .base import Detector

log = logging.getLogger(__name__)

DEFAULT_PATTERNS = [
    r"^ads?$",
    r"\bad\s*\d+\s*(of|/)\s*\d+\b",
    r"\bads?\s*[·•:|-]?\s*\d{1,2}:\d{2}\b",
    r"\badvertisement\b",
    r"\bcommercial break\b",
    r"\b(will|to) (resume|return|continue)\b",
    r"\bsponsored\b",
]
_OF = re.compile(r"\bad\s*(\d+)\s*(?:of|/)\s*(\d+)", re.I)
_TIME = re.compile(r"\b(\d{1,2}):(\d{2})\b")


@dataclass
class AdText:
    text: str
    index: int | None = None
    total: int | None = None
    remaining_s: float | None = None

    @property
    def final(self) -> bool | None:
        if self.index is None or self.total is None:
            return None
        return self.index >= self.total


class _RapidOCR:
    def __init__(self):
        from rapidocr_onnxruntime import RapidOCR  # type: ignore

        self.engine = RapidOCR()

    def __call__(self, img: np.ndarray) -> list[str]:
        result, _ = self.engine(img)
        return [r[1] for r in (result or [])]


def parse_ad_text(texts: list[str], patterns, countdown_anywhere: bool) -> AdText | None:
    texts = [t.strip() for t in texts if t and t.strip()]
    hit = next((t for t in texts if any(p.search(t) for p in patterns)), None)
    if hit is None:
        return None
    out = AdText(hit)
    joined = " ".join(texts)
    m = _OF.search(hit) or _OF.search(joined)
    if m:
        out.index, out.total = int(m.group(1)), int(m.group(2))
    # Only trust a clock in the same text as the ad marker, or anywhere when OCR is
    # restricted to the badge area (otherwise a game clock "2:31" would be misread).
    m = _TIME.search(hit) or (_TIME.search(joined) if countdown_anywhere else None)
    if m:
        out.remaining_s = int(m.group(1)) * 60 + int(m.group(2))
    return out


class OCRDetector(Detector):
    name = "ocr"

    def __init__(self, rects=None, patterns=None, interval_s: float = 0.25, backend=None, threaded: bool = True):
        self.rects = [tuple(int(v) for v in r) for r in (rects or [])]
        self.patterns = [re.compile(p, re.I) for p in (patterns or DEFAULT_PATTERNS)]
        self.interval_s = float(interval_s)
        self.backend = backend or _RapidOCR()
        self.threaded = threaded
        self._pool = ThreadPoolExecutor(max_workers=1) if threaded else None
        self._future: Future | None = None
        self._submitted_at = float("-inf")
        self._last_run_s = 0.1
        self._latest: tuple[float, AdText | None] | None = None

    @classmethod
    def from_config(cls, dcfg: dict) -> "OCRDetector | None":
        try:
            return cls(dcfg.get("rects"), dcfg.get("patterns"), dcfg.get("interval_s", 0.25))
        except ImportError:
            log.error('OCR enabled but rapidocr is not installed: pip install "mutesight[ocr]"')
            return None

    def _read(self, crops: list[np.ndarray]) -> AdText | None:
        t0 = time.perf_counter()
        texts: list[str] = []
        for crop in crops:
            try:
                texts.extend(self.backend(crop))
            except Exception as e:  # never let OCR crash the loop
                log.debug("OCR failed: %s", e)
        self._last_run_s = time.perf_counter() - t0
        return parse_ad_text(texts, self.patterns, countdown_anywhere=bool(self.rects))

    def _crops(self, screen):
        if not self.rects:
            return [screen.copy()]
        return [screen[y:y + h, x:x + w].copy() for x, y, w, h in self.rects]

    def analyze(self, screen: np.ndarray, now: float) -> Vote | None:
        if self.threaded:
            if self._future is not None and self._future.done():
                try:
                    self._latest = (self._submitted_at, self._future.result())
                except Exception as e:
                    log.debug("OCR thread failed: %s", e)
                self._future = None
            if self._future is None and now - self._submitted_at >= self.interval_s:
                self._submitted_at = now
                self._future = self._pool.submit(self._read, self._crops(screen))
        elif now - self._submitted_at >= self.interval_s:
            self._submitted_at = now
            self._latest = (now, self._read(self._crops(screen)))

        if not self._latest or self._latest[1] is None:
            return None
        observed, ad = self._latest
        if now - observed > max(self.interval_s, self._last_run_s) * 2 + 0.2:
            return None  # stale
        detail = f'text "{ad.text}"' + (f", {ad.remaining_s:.0f}s left" if ad.remaining_s is not None else "")
        return Vote(self.name, Verdict.AD, 0.95, detail, instant=True,
                    remaining_s=ad.remaining_s, final=ad.final, observed_at=observed)

    def close(self) -> None:
        if self._pool:
            self._pool.shutdown(wait=False, cancel_futures=True)
