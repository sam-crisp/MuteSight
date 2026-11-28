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
import threading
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
        """A grabber thread reads continuously and keeps only the newest frame,
        so we never analyze a stale, buffered frame (OpenCV/MJPEG buffers can add
        hundreds of ms). Timestamps are taken when the frame arrived."""
        period = 1.0 / self.fps
        backoff = 1.0
        while True:
            latest: dict = {}
            cond = threading.Condition()
            stop = threading.Event()

            def grab(cap):
                while not stop.is_set():
                    ok, frame = cap.read()
                    t = time.monotonic()
                    with cond:
                        latest["item"] = (t, frame) if ok else None
                        latest["seq"] = latest.get("seq", 0) + 1
                        cond.notify_all()
                    if not ok:
                        return

            try:
                cap = self.cap = self._open()
                th = threading.Thread(target=grab, args=(cap,), daemon=True)
                th.start()
                backoff, seen, next_t = 1.0, 0, 0.0
                while True:
                    with cond:
                        cond.wait_for(lambda: latest.get("seq", 0) > seen, timeout=5)
                        if latest.get("seq", 0) == seen:
                            raise RuntimeError("no frames for 5s")
                        seen = latest["seq"]
                        item = latest["item"]
                    if item is None:
                        raise RuntimeError("frame read failed")
                    t, frame = item
                    if t >= next_t:
                        next_t = t + period * 0.9  # small slack so we don't skip a frame on jitter
                        yield t, frame
            except RuntimeError as e:
                stop.set()
                if self.cap is not None:
                    self.cap.release()
                if not self.reconnect:
                    raise
                log.warning("Source error (%s); reconnecting in %.0fs", e, backoff)
                time.sleep(backoff)
                backoff = min(backoff * 2, 30)
            finally:
                stop.set()

    def read_one(self) -> np.ndarray:
        for _, frame in self.frames():
            return frame
        raise RuntimeError("Source produced no frames")

    def close(self):
        if self.cap is not None:
            self.cap.release()
