"""Synthetic 'camera pointed at a TV' footage for tests and demos.

Broadcast program segments carry a semi-transparent network logo in the
bottom-right with moving content behind it; ads have no logo. Streaming
segments have no logo; streaming ads show an "Ad" pill plus a countdown.
Fades scale the whole picture (logo included), like a network fade to break.
The screen is warped into a larger camera frame with noise, blur and an
exposure shift, so tests exercise the full pipeline including rectification.
"""

from __future__ import annotations

import cv2
import numpy as np

W, H = 960, 540
CAM_W, CAM_H = 1280, 720
CORNERS = [[210, 120], [1090, 140], [1070, 610], [230, 630]]  # TL, TR, BR, BL in camera pixels
LOGO_RECT = (830, 455, 100, 55)    # x, y, w, h on the flat screen
BADGE_RECT = (40, 30, 70, 44)      # the "Ad" pill only, not the countdown

# (start, end, kind)
TIMELINE = [
    (0.0, 20.0, "program"),
    (20.0, 20.5, "black"),
    (20.5, 50.0, "ad"),
    (50.0, 50.5, "black"),
    (50.5, 80.0, "program"),
    (80.0, 95.0, "ad"),      # hard cut, no black frames
    (95.0, 120.0, "program"),
]
AD_LABELS = [(20.0, 50.5), (80.0, 95.0)]

# Predictive scenario: ~60s program segments. Run with engine prior_segment_s=60.
PREDICT_TIMELINE = [
    (0.0, 57.0, "program"),
    (57.0, 58.0, "program_fadeout"),
    (58.0, 58.4, "black"),
    (58.4, 88.0, "ad"),
    (88.0, 88.4, "black"),
    (88.4, 115.0, "program"),
    (115.0, 115.8, "program_fadeout"),   # scene fade inside the show: must NOT mute (break not due)
    (115.8, 116.2, "black"),
    (116.2, 117.0, "program_fadein"),
    (117.0, 147.0, "program"),
    (147.0, 148.0, "program_fadeout"),   # break due -> predictive mute mid-fade
    (148.0, 148.4, "black"),
    (148.4, 178.0, "ad"),
    (178.0, 178.4, "black"),
    (178.4, 195.0, "program"),
]
PREDICT_LABELS = [(57.0, 88.4), (147.0, 178.4)]
SCENE_FADE = (115.0, 117.0)

# Streaming scenario: no network logo; ad pod with "Ad" badge + countdown.
STREAM_TIMELINE = [
    (0.0, 30.0, "stream_program"),
    (30.0, 50.0, "stream_ad"),
    (50.0, 70.0, "stream_program"),
]
STREAM_LABELS = [(30.0, 50.0)]


def kind_at(t: float, timeline=TIMELINE) -> tuple[str, float]:
    """Returns (kind, progress 0..1 through the segment)."""
    for a, b, k in timeline:
        if a <= t < b:
            return k, (t - a) / (b - a)
    return timeline[-1][2], 1.0


def draw_logo(img: np.ndarray, alpha: float = 0.6) -> None:
    x, y, w, h = LOGO_RECT
    overlay = img.copy()
    cv2.rectangle(overlay, (x + 4, y + 4), (x + w - 4, y + h - 4), (255, 255, 255), 2)
    cv2.putText(overlay, "WXYZ", (x + 12, y + 37), cv2.FONT_HERSHEY_DUPLEX, 0.85, (255, 255, 255), 2)
    cv2.circle(overlay, (x + w - 14, y + 14), 5, (255, 255, 255), -1)
    cv2.addWeighted(overlay, alpha, img, 1 - alpha, 0, dst=img)


def draw_badge(img: np.ndarray, remaining: int) -> None:
    x, y, w, h = BADGE_RECT
    cv2.rectangle(img, (x, y), (x + w, y + h), (0, 210, 255), -1)
    cv2.putText(img, "Ad", (x + 14, y + 32), cv2.FONT_HERSHEY_DUPLEX, 1.0, (0, 0, 0), 2)
    cv2.putText(img, f"1 of 1  0:{remaining:02d}", (x + w + 12, y + 31),
                cv2.FONT_HERSHEY_SIMPLEX, 0.9, (255, 255, 255), 2)


def _program(img, t, logo=True):
    base = np.linspace(40, 120, W, dtype=np.uint8)[None, :, None]
    img[:] = np.concatenate([base, base * 0 + 70, 160 - base], axis=2)
    for i in range(6):
        cx = int((t * 90 + i * 170) % (W + 200)) - 100
        cy = int(H / 2 + 180 * np.sin(t * 0.7 + i))
        cv2.circle(img, (cx, cy), 40 + 10 * i, (60 + 30 * i, 200 - 20 * i, 90), -1)
    cv2.putText(img, f"PLAY {int(t)}", (60, 120), cv2.FONT_HERSHEY_SIMPLEX, 1.6, (230, 230, 230), 3)
    if logo:
        draw_logo(img)


def _ad(img, t):
    img[:] = (30, 160, 230)
    off = int(t * 120) % W
    cv2.rectangle(img, (off - 200, 150), (off, 380), (240, 240, 240), -1)
    cv2.putText(img, "BUY NOW", (200, 300), cv2.FONT_HERSHEY_SIMPLEX, 3, (20, 20, 120), 8)
    cv2.putText(img, "Limited time offer", (230, 470), cv2.FONT_HERSHEY_SIMPLEX, 1.2, (255, 255, 255), 2)


def make_screen(t: float, kind: str | None = None, timeline=TIMELINE) -> np.ndarray:
    progress = 0.0
    if kind is None:
        kind, progress = kind_at(t, timeline)
    img = np.zeros((H, W, 3), np.uint8)
    if kind == "black":
        return img
    if kind.startswith("program"):
        _program(img, t)
        if kind == "program_fadeout":
            img = (img * (1 - progress)).astype(np.uint8)
        elif kind == "program_fadein":
            img = (img * progress).astype(np.uint8)
    elif kind == "stream_program":
        _program(img, t, logo=False)
    elif kind == "stream_ad":
        _ad(img, t)
        seg_end = next(b for a, b, k in timeline if a <= t < b) if timeline else t
        draw_badge(img, max(0, int(np.ceil(seg_end - t))))
    else:
        _ad(img, t)
    return img


_SRC = np.array([[0, 0], [W - 1, 0], [W - 1, H - 1], [0, H - 1]], np.float32)
_M = cv2.getPerspectiveTransform(_SRC, np.array(CORNERS, np.float32))
_MASK = cv2.warpPerspective(np.full((H, W), 255, np.uint8), _M, (CAM_W, CAM_H)) > 0
_NOISE: list[np.ndarray] = []


def to_camera(screen: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    if not _NOISE:
        _NOISE.extend(rng.normal(-8, 6, (CAM_H, CAM_W, 3)).astype(np.int16) for _ in range(6))
    room = np.full((CAM_H, CAM_W, 3), (35, 45, 55), np.uint8)
    warped = cv2.warpPerspective(screen, _M, (CAM_W, CAM_H))
    room[_MASK] = warped[_MASK]
    room = cv2.GaussianBlur(room, (3, 3), 0)
    noisy = room.astype(np.int16) + _NOISE[int(rng.integers(len(_NOISE)))]
    return np.clip(noisy, 0, 255).astype(np.uint8)


class SyntheticSource:
    """In-memory FrameSource stand-in: renders frames on the fly, no video encoding."""

    def __init__(self, timeline, fps: float = 15.0, seed: int = 1):
        self.timeline, self.fps, self.rng = timeline, fps, np.random.default_rng(seed)
        self.target = "synthetic"

    def frames(self):
        n = int(self.timeline[-1][1] * self.fps)
        for i in range(n):
            t = i / self.fps
            yield t, to_camera(make_screen(t, timeline=self.timeline), self.rng)

    def close(self):
        pass


def write_video(path: str, fps: float = 10.0, timeline=TIMELINE, seed: int = 1) -> str:
    vw = cv2.VideoWriter(path, cv2.VideoWriter_fourcc(*"MJPG"), fps, (CAM_W, CAM_H))
    assert vw.isOpened(), "VideoWriter failed"
    for _, frame in SyntheticSource(timeline, fps, seed).frames():
        vw.write(frame)
    vw.release()
    return path
