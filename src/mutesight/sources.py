"""Frame sources.

Anything OpenCV can open works:
  * webcam index:        0
  * video file (replay): recordings/game.mp4
  * MJPEG / RTSP stream: http://192.168.1.50:81/stream   (ESP32-CAM CameraWebServer)
                         rtsp://192.168.1.60:8554/live    (iPhone/IP-camera apps)
"""

from __future__ import annotations

import logging
import platform
import time
from pathlib import Path
from typing import Iterator

import cv2
import numpy as np

log = logging.getLogger(__name__)


def _parse(spec) -> tuple[str, object]:
    if isinstance(spec, int):
        return "webcam", spec
    s = str(spec).strip()
    if s.isdigit():
        return "webcam", int(s)
    if "://" in s:
        return "stream", s
    return "file", s


class FrameSource:
    """Yields (timestamp_seconds, BGR frame).

    Live sources are throttled to `fps` and use wall-clock time. Files yield
    at `fps` using video timestamps (as fast as possible), so a two-hour game
    replays in minutes.
    """

    def __init__(self, spec, fps: float = 5.0, reconnect: bool = True):
        self.kind, self.target = _parse(spec)
        self.fps = max(0.5, float(fps))
        self.reconnect = reconnect and self.kind == "stream"
        self.cap: cv2.VideoCapture | None = None
        if self.kind == "file" and not Path(str(self.target)).exists():
            raise FileNotFoundError(self.target)

    def _open(self) -> cv2.VideoCapture:
        if self.kind == "webcam" and platform.system() == "Windows":
            cap = cv2.VideoCapture(self.target, cv2.CAP_DSHOW)  # much faster startup on Windows
        else:
            cap = cv2.VideoCapture(self.target)
        if self.kind == "webcam":
            cap.set(cv2.CAP_PROP_BUFFERSIZE, 1)
        if not cap.isOpened():
            raise RuntimeError(f"Could not open video source: {self.target!r}")
        return cap

    def frames(self) -> Iterator[tuple[float, np.ndarray]]:
        if self.kind == "file":
            yield from self._file_frames()
        else:
            yield from self._live_frames()

    def _file_frames(self):
        cap = self.cap = self._open()
        src_fps = cap.get(cv2.CAP_PROP_FPS) or 30.0
        step = max(1, round(src_fps / self.fps))
        idx = 0
        try:
            while True:
                ok = cap.grab()
                if not ok:
                    return
                if idx % step == 0:
                    ok, frame = cap.retrieve()
                    if not ok:
                        return
                    yield idx / src_fps, frame
                idx += 1
        finally:
            cap.release()

    def _live_frames(self):
        period = 1.0 / self.fps
        backoff = 1.0
        while True:
            try:
                cap = self.cap = self._open()
                backoff = 1.0
                next_t = time.monotonic()
                while True:
                    ok, frame = cap.read()
                    if not ok:
                        raise RuntimeError("frame read failed")
                    now = time.monotonic()
                    if now >= next_t:
                        next_t = now + period
                        yield now, frame
            except RuntimeError as e:
                if self.cap is not None:
                    self.cap.release()
                if not self.reconnect:
                    raise
                log.warning("Source error (%s); reconnecting in %.0fs", e, backoff)
                time.sleep(backoff)
                backoff = min(backoff * 2, 30)

    def read_one(self) -> np.ndarray:
        for _, frame in self.frames():
            return frame
        raise RuntimeError("Source produced no frames")

    def close(self):
        if self.cap is not None:
            self.cap.release()
