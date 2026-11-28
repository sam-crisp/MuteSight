import cv2
import numpy as np
import pytest

from mutesight.controllers.base import ToggleController
from mutesight.detectors.logo import LogoDetector, Region, preprocess
from mutesight.detectors.ocr import DEFAULT_PATTERNS, OCRDetector, parse_ad_text
import re
import time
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
    det = OCRDetector(interval_s=1.0, backend=lambda img: texts[state["k"]], threaded=False)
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
    det = OCRDetector(interval_s=0, threaded=False)
    t0 = time.perf_counter()
    v = det.analyze(img, 0.0)
    print(f"\nOCR full-screen read: {(time.perf_counter() - t0) * 1000:.0f} ms (first call includes model load)")
    assert v is not None and v.verdict == Verdict.AD and v.instant


def test_ocr_runs_off_the_frame_loop():
    def slow(img):
        time.sleep(0.2)
        return ["Ad 2 of 2", "0:12"]
    det = OCRDetector(interval_s=0.1, backend=slow, rects=[(0, 0, 100, 50)])
    img = np.zeros((540, 960, 3), np.uint8)
    t0 = time.perf_counter()
    assert det.analyze(img, 0.0) is None
    assert (time.perf_counter() - t0) < 0.05      # did not block
    time.sleep(0.3)
    v = det.analyze(img, 0.3)
    assert v.verdict == Verdict.AD and v.remaining_s == 12 and v.final is True and v.observed_at == 0.0
    det.close()


PATS = [re.compile(p, re.I) for p in DEFAULT_PATTERNS]


def test_parse_countdown_and_pod_position():
    a = parse_ad_text(["Ad 1 of 3 · 0:24"], PATS, countdown_anywhere=False)
    assert (a.index, a.total, a.remaining_s, a.final) == (1, 3, 24, False)
    b = parse_ad_text(["Ad", "1:05"], PATS, countdown_anywhere=True)
    assert b.remaining_s == 65 and b.final is None
    # A game clock elsewhere on a full-screen read is not an ad countdown.
    c = parse_ad_text(["Ad", "Q4 2:31"], PATS, countdown_anywhere=False)
    assert c.remaining_s is None
    assert parse_ad_text(["Q4 2:31", "NFL"], PATS, countdown_anywhere=True) is None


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


def test_logo_tells_break_fade_from_scene_fade():
    det = _logo_detector()
    # Break fade: whole picture (logo included) dims.
    votes = [det.analyze((make_screen(5.0, "program") * f).astype(np.uint8), 0) for f in (1, .9, .8, .7, .6)]
    assert votes[-1].verdict == Verdict.PROGRAM and not votes[-1].instant and votes[-1].confidence <= 0.8
    # Scene fade: picture dims under a full-brightness logo overlay.
    from synth import draw_logo, _program
    det = _logo_detector()
    for f in (1, .9, .8, .7, .6):
        img = np.zeros((540, 960, 3), np.uint8)
        _program(img, 5.0, logo=False)
        img = (img * f).astype(np.uint8)
        draw_logo(img)
        v = det.analyze(img, 0)
    assert v.verdict == Verdict.PROGRAM and v.instant
