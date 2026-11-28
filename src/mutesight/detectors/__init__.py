from __future__ import annotations

from ..config import resolve_path
from .base import Detector
from .logo import BadgeDetector, LogoDetector
from .ocr import OCRDetector
from .vision_llm import VisionLLMDetector

__all__ = ["Detector", "LogoDetector", "BadgeDetector", "OCRDetector", "VisionLLMDetector", "build_detectors"]


def build_detectors(cfg: dict) -> list[Detector]:
    d = cfg.get("detectors", {})
    resolve = lambda p: resolve_path(cfg, p)  # noqa: E731
    out: list[Detector] = []
    for key, cls in (("badge", BadgeDetector), ("logo", LogoDetector)):
        if d.get(key, {}).get("enabled"):
            det = cls.from_config(d[key], resolve)
            if det:
                out.append(det)
    if d.get("ocr", {}).get("enabled"):
        det = OCRDetector.from_config(d["ocr"])
        if det:
            out.append(det)
    if d.get("vision_llm", {}).get("enabled"):
        det = VisionLLMDetector.from_config(d["vision_llm"])
        if det:
            out.append(det)
    return out
