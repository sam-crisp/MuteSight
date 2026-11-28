"""Turn a camera's angled view of the TV into a flat, fixed-size image.

Calibration stores the TV's four corners in camera pixels (TL, TR, BR, BL).
Every frame is warped to `width` x `height`, so detector regions are stable
even if you later swap cameras: just re-click the corners.
"""

from __future__ import annotations

import cv2
import numpy as np


class ScreenRectifier:
    def __init__(self, width: int = 960, height: int = 540, corners=None):
        self.size = (int(width), int(height))
        self.corners = corners
        self.M = None
        if corners:
            src = np.array(corners, dtype=np.float32).reshape(4, 2)
            w, h = self.size
            dst = np.array([[0, 0], [w - 1, 0], [w - 1, h - 1], [0, h - 1]], dtype=np.float32)
            self.M = cv2.getPerspectiveTransform(src, dst)

    @classmethod
    def from_config(cls, cfg: dict) -> "ScreenRectifier":
        s = cfg.get("screen", {})
        return cls(s.get("width", 960), s.get("height", 540), s.get("corners"))

    def warp(self, frame: np.ndarray) -> np.ndarray:
        if self.M is None:
            return cv2.resize(frame, self.size, interpolation=cv2.INTER_AREA)
        return cv2.warpPerspective(frame, self.M, self.size, flags=cv2.INTER_LINEAR)


def is_dark(img: np.ndarray, threshold: float) -> bool:
    gray = img if img.ndim == 2 else cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    return float(gray.mean()) < threshold
