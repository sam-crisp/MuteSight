"""Synthetic 'camera pointed at a TV' video for tests and demos.

Program segments carry a semi-transparent network logo in the bottom-right
with moving content passing behind it; ad segments have no logo. The screen
is then warped into a larger camera frame with noise, blur and an exposure
shift, so the test exercises the whole pipeline including rectification.
"""

from __future__ import annotations

import cv2
import numpy as np

W, H = 960, 540
CAM_W, CAM_H = 1280, 720
CORNERS = [[210, 120], [1090, 140], [1070, 610], [230, 630]]  # TL, TR, BR, BL in camera pixels
LOGO_RECT = (830, 455, 100, 55)  # x, y, w, h on the flat screen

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


def kind_at(t: float) -> str:
    for a, b, k in TIMELINE:
        if a <= t < b:
            return k
    return "program"


def draw_logo(img: np.ndarray, alpha: float = 0.6) -> None:
    x, y, w, h = LOGO_RECT
    overlay = img.copy()
    cv2.rectangle(overlay, (x + 4, y + 4), (x + w - 4, y + h - 4), (255, 255, 255), 2)
    cv2.putText(overlay, "WXYZ", (x + 12, y + 37), cv2.FONT_HERSHEY_DUPLEX, 0.85, (255, 255, 255), 2)
    cv2.circle(overlay, (x + w - 14, y + 14), 5, (255, 255, 255), -1)
    cv2.addWeighted(overlay, alpha, img, 1 - alpha, 0, dst=img)


def make_screen(t: float, kind: str | None = None) -> np.ndarray:
    kind = kind or kind_at(t)
    img = np.zeros((H, W, 3), np.uint8)
    if kind == "black":
        return img
    if kind == "program":
        base = np.linspace(40, 120, W, dtype=np.uint8)[None, :, None]
        img[:] = np.concatenate([base, base * 0 + 70, 160 - base], axis=2)
        for i in range(6):
            cx = int((t * 90 + i * 170) % (W + 200)) - 100
            cy = int(H / 2 + 180 * np.sin(t * 0.7 + i))
            cv2.circle(img, (cx, cy), 40 + 10 * i, (60 + 30 * i, 200 - 20 * i, 90), -1)
        cv2.putText(img, f"PLAY {int(t)}", (60, 90), cv2.FONT_HERSHEY_SIMPLEX, 1.6, (230, 230, 230), 3)
        draw_logo(img)
    else:  # ad
        img[:] = (30, 160, 230)
        off = int(t * 120) % W
        cv2.rectangle(img, (off - 200, 150), (off, 380), (240, 240, 240), -1)
        cv2.putText(img, "BUY NOW", (200, 300), cv2.FONT_HERSHEY_SIMPLEX, 3, (20, 20, 120), 8)
        cv2.putText(img, "Limited time offer", (230, 470), cv2.FONT_HERSHEY_SIMPLEX, 1.2, (255, 255, 255), 2)
    return img


def to_camera(screen: np.ndarray, rng: np.random.Generator) -> np.ndarray:
    src = np.array([[0, 0], [W - 1, 0], [W - 1, H - 1], [0, H - 1]], np.float32)
    M = cv2.getPerspectiveTransform(src, np.array(CORNERS, np.float32))
    room = np.full((CAM_H, CAM_W, 3), (35, 45, 55), np.uint8)
    warped = cv2.warpPerspective(screen, M, (CAM_W, CAM_H))
    mask = cv2.warpPerspective(np.full((H, W), 255, np.uint8), M, (CAM_W, CAM_H))
    room[mask > 0] = warped[mask > 0]
    room = cv2.GaussianBlur(room, (3, 3), 0)
    noisy = room.astype(np.int16) + rng.normal(0, 6, room.shape).astype(np.int16) - 8
    return np.clip(noisy, 0, 255).astype(np.uint8)


def write_video(path: str, fps: float = 10.0, duration: float | None = None, seed: int = 1) -> str:
    rng = np.random.default_rng(seed)
    duration = duration or TIMELINE[-1][1]
    vw = cv2.VideoWriter(path, cv2.VideoWriter_fourcc(*"MJPG"), fps, (CAM_W, CAM_H))
    assert vw.isOpened(), "VideoWriter failed"
    n = int(duration * fps)
    for i in range(n):
        vw.write(to_camera(make_screen(i / fps), rng))
    vw.release()
    return path
