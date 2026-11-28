"""Template detectors: network logo / score bug (program) and ad badge (ad).

LogoDetector  Networks keep a logo ("bug") in a corner during programs and
              drop it for commercials; sports do the same with the score bug.
                any template found -> PROGRAM (instant if clearly matched)
                none found         -> AD
BadgeDetector Streaming apps put an "Ad" pill on screen during ads. Box it
              once during calibration and it is matched every frame (~1 ms).
                badge found        -> AD, instant
                badge gone         -> weak PROGRAM

"edges" mode (default) matches Canny edge maps instead of raw pixels, which
copes with semi-transparent logos and with the picture behind them changing.
"""

from __future__ import annotations

import logging
from collections import deque
from dataclasses import dataclass

import cv2
import numpy as np

from ..types import Verdict, Vote
from .base import Detector

log = logging.getLogger(__name__)


def preprocess(img: np.ndarray, mode: str) -> np.ndarray:
    gray = img if img.ndim == 2 else cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    blur = cv2.GaussianBlur(gray, (3, 3), 0)
    if mode == "gray":
        return blur
    edges = cv2.Canny(blur, 50, 150)
    # Thicken edges slightly so 1-2px camera jitter doesn't kill the match.
    return cv2.dilate(edges, np.ones((3, 3), np.uint8))


def texture_score(img: np.ndarray) -> float:
    """Low values mean a flat template that can't be matched reliably."""
    gray = img if img.ndim == 2 else cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    return float(cv2.Laplacian(gray, cv2.CV_64F).var())


@dataclass
class Region:
    name: str
    rect: tuple[int, int, int, int]  # x, y, w, h in rectified screen pixels
    template: np.ndarray               # preprocessed
    pad: int = 12
    threshold: float | None = None


def load_regions(dcfg: dict, resolve, mode: str) -> list[Region]:
    regions = []
    for r in dcfg.get("regions", []) or []:
        path = resolve(r["template"])
        tpl = cv2.imread(str(path), cv2.IMREAD_GRAYSCALE)
        if tpl is None:
            log.error("Template not found or unreadable: %s", path)
            continue
        regions.append(Region(
            name=r.get("name", path.stem),
            rect=tuple(int(v) for v in r["rect"]),
            template=preprocess(tpl, mode),
            pad=int(r.get("pad", 12)),
            threshold=r.get("threshold"),
        ))
    return regions


class TemplateDetector(Detector):
    default_threshold = 0.55

    def __init__(self, regions: list[Region], threshold: float | None = None, mode: str = "edges"):
        self.regions = regions
        self.threshold = float(threshold if threshold is not None else self.default_threshold)
        self.mode = mode

    @classmethod
    def from_config(cls, dcfg: dict, resolve):
        mode = dcfg.get("mode", "edges")
        regions = load_regions(dcfg, resolve, mode)
        if not regions:
            log.warning("%s detector enabled but has no regions; run `mutesight calibrate`.", cls.name)
            return None
        return cls(regions, dcfg.get("threshold"), mode)

    def score_region(self, screen: np.ndarray, region: Region) -> float:
        x, y, w, h = region.rect
        H, W = screen.shape[:2]
        p = region.pad
        x0, y0 = max(0, x - p), max(0, y - p)
        x1, y1 = min(W, x + w + p), min(H, y + h + p)
        window = preprocess(screen[y0:y1, x0:x1], self.mode)
        th, tw = region.template.shape[:2]
        if window.shape[0] < th or window.shape[1] < tw:
            return 0.0
        if not window.any():  # blank window: definitely nothing there
            return 0.0
        res = cv2.matchTemplate(window, region.template, cv2.TM_CCOEFF_NORMED)
        return float(np.nan_to_num(res).max())

    def best_match(self, screen: np.ndarray) -> tuple[Region | None, float, Region, float]:
        """Returns (matched region or None, its score, best region overall, best score)."""
        best_r, best = self.regions[0], -1.0
        for r in self.regions:
            s = self.score_region(screen, r)
            thr = r.threshold if r.threshold is not None else self.threshold
            if s >= thr:
                return r, s, r, s
            if s > best:
                best_r, best = r, s
        return None, 0.0, best_r, max(best, 0.0)

    def _thr(self, r: Region) -> float:
        return r.threshold if r.threshold is not None else self.threshold


class LogoDetector(TemplateDetector):
    """Also tells a network fade-to-break from a scene fade inside the show:
    in a break fade the logo dims *with* the picture; in a scene fade the logo is
    an overlay and stays bright while the picture goes dark."""

    name = "logo"
    instant_confidence = 0.9
    fade_history = 6

    def __init__(self, *a, **kw):
        super().__init__(*a, **kw)
        self._hist: deque[tuple[float, float]] = deque(maxlen=self.fade_history)

    def _logo_fading_with_picture(self, screen: np.ndarray, region: Region) -> bool:
        x, y, w, h = region.rect
        gray = cv2.cvtColor(screen, cv2.COLOR_BGR2GRAY)
        screen_l = float(cv2.resize(gray, (96, 54), interpolation=cv2.INTER_AREA).mean())
        logo_l = float(gray[y:y + h, x:x + w].mean())
        self._hist.append((screen_l, logo_l))
        s0, l0 = self._hist[0]
        if s0 <= 0 or l0 <= 0:
            return False
        screen_drop = (s0 - screen_l) / s0
        logo_drop = (l0 - logo_l) / l0
        return screen_drop >= 0.1 and logo_drop >= 0.6 * screen_drop

    def analyze(self, screen: np.ndarray, now: float) -> Vote:
        hit, s, best_r, best = self.best_match(screen)
        if hit is None:
            self._hist.clear()  # only compare frames where the logo was actually on screen
        fading_with = hit is not None and self._logo_fading_with_picture(screen, hit)
        if hit is not None:
            thr = self._thr(hit)
            conf = 0.75 + 0.25 * min(1.0, (s - thr) / max(1e-6, 1.0 - thr))
            if fading_with:  # still visible, but going away with the picture: don't vouch for "program"
                return Vote(self.name, Verdict.PROGRAM, min(conf, 0.8), f"{hit.name} fading ({s:.2f})")
            return Vote(self.name, Verdict.PROGRAM, conf, f"{hit.name} present ({s:.2f})",
                        instant=conf >= self.instant_confidence)
        # Far below threshold is stronger evidence than a near-miss.
        conf = 0.6 + 0.3 * min(1.0, (self.threshold - best) / max(1e-6, self.threshold))
        return Vote(self.name, Verdict.AD, conf, f"no logo (best {best_r.name} {best:.2f})")


class BadgeDetector(TemplateDetector):
    name = "badge"
    default_threshold = 0.6

    def analyze(self, screen: np.ndarray, now: float) -> Vote:
        hit, s, best_r, best = self.best_match(screen)
        if hit is not None:
            return Vote(self.name, Verdict.AD, 0.97, f"{hit.name} on screen ({s:.2f})", instant=True)
        # Weaker than any "no logo" vote, so on broadcast TV the logo detector decides;
        # on streaming (no logo regions) badge-gone is what unmutes.
        return Vote(self.name, Verdict.PROGRAM, 0.55, f"no badge (best {best:.2f})")
