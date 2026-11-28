import cv2
import numpy as np
import pytest

from mutesight.controllers.base import ToggleController
from mutesight.detectors.logo import LogoDetector, Region, preprocess
from mutesight.detectors.ocr import OCRDetector
from mutesight.detectors.vision_llm import parse_answer
from mutesight.types import Verdict

from synth import LOGO_RECT, make_screen


def _logo_detector():
    x, y, w, h = LOGO_RECT
    tpl = cv2.cvtColor(make_screen(3.0, "program")[y:y + h, x:x + w], cv2.COLOR_BGR2GRAY)
    return LogoDetector([Region("wxyz", LOGO_RECT, preprocess(tpl, "edges"))])


@pytest.mark.parametrize("t", [0.0, 7.3, 15.9, 61.2])
def test_logo_present_on_program_even_with_moving_background(t):
    v = _logo_detector().analyze(make_screen(t, "program"), t)
    assert v.verdict == Verdict.PROGRAM, v


@pytest.mark.parametrize("t", [21.0, 33.3, 47.0])
def test_logo_absent_on_ads(t):
    v = _logo_detector().analyze(make_screen(t, "ad"), t)
    assert v.verdict == Verdict.AD, v


def test_logo_tolerates_small_shift():
    shifted = np.roll(make_screen(9.0, "program"), (5, -6), axis=(0, 1))
    assert _logo_detector().analyze(shifted, 9.0).verdict == Verdict.PROGRAM


def test_ocr_patterns_with_fake_backend():
    texts = {"hit": ["Ad 1 of 3", "0:24"], "miss": ["Q4 2:31", "NFL"]}
    state = {"k": "miss"}
    det = OCRDetector(interval_s=1.0, backend=lambda img: texts[state["k"]])
    img = np.zeros((540, 960, 3), np.uint8)
    assert det.analyze(img, 0.0) is None
    state["k"] = "hit"
    assert det.analyze(img, 1.0).verdict == Verdict.AD
    assert det.analyze(img, 1.5).verdict == Verdict.AD  # held between runs
    state["k"] = "miss"
    assert det.analyze(img, 2.0) is None


def test_ocr_real_backend_reads_ad_badge():
    pytest.importorskip("rapidocr_onnxruntime")
    img = np.full((540, 960, 3), 40, np.uint8)
    cv2.rectangle(img, (40, 40), (300, 95), (0, 200, 255), -1)
    cv2.putText(img, "Ad 1 of 3", (55, 82), cv2.FONT_HERSHEY_SIMPLEX, 1.2, (0, 0, 0), 3)
    v = OCRDetector(interval_s=0).analyze(img, 0.0)
    assert v is not None and v.verdict == Verdict.AD


@pytest.mark.parametrize("text,expected", [
    ('{"label": "ad", "confidence": 0.92}', (Verdict.AD, 0.92)),
    ('Sure! {"label":"program","confidence":0.7}', (Verdict.PROGRAM, 0.7)),
    ("no idea", (Verdict.UNKNOWN, 0.5)),
])
def test_parse_llm_answer(text, expected):
    assert parse_answer(text) == expected


def test_toggle_controller_is_idempotent():
    class Fake(ToggleController):
        presses = 0

        def toggle(self):
            self.presses += 1

    c = Fake()
    c.set_muted(True); c.set_muted(True); c.set_muted(False); c.set_muted(False)
    assert c.presses == 2
