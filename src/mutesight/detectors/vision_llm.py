"""Vision-language-model detector: "is this TV showing a commercial?"

Optional and expensive. Runs in a background thread so a slow network call
never stalls the frame loop; the latest answer is reused until it goes stale.

Providers:
  anthropic : Claude via the Messages API (set ANTHROPIC_API_KEY)
  ollama    : any local vision model served by Ollama (free, private)
"""

from __future__ import annotations

import base64
import json
import logging
import os
import re
from concurrent.futures import Future, ThreadPoolExecutor

import cv2
import numpy as np
import requests

from ..types import Verdict, Vote
from .base import Detector

log = logging.getLogger(__name__)

PROMPT = (
    "This is a photo of a TV screen taken by a camera in a living room. "
    "Is the TV currently showing a COMMERCIAL / advertisement (including promos for other shows), "
    "or regular PROGRAM content (show, movie, sports, news, a menu)? "
    'Reply with JSON only, like {"label": "ad", "confidence": 0.8}. '
    'label must be "ad", "program", or "unknown".'
)


def _jpeg_b64(img: np.ndarray, width: int = 512) -> str:
    h, w = img.shape[:2]
    if w > width:
        img = cv2.resize(img, (width, int(h * width / w)), interpolation=cv2.INTER_AREA)
    ok, buf = cv2.imencode(".jpg", img, [cv2.IMWRITE_JPEG_QUALITY, 80])
    return base64.b64encode(buf.tobytes()).decode("ascii")


def parse_answer(text: str) -> tuple[Verdict, float]:
    m = re.search(r"\{.*?\}", text or "", re.S)
    try:
        data = json.loads(m.group(0)) if m else {}
    except json.JSONDecodeError:
        data = {}
    label = str(data.get("label", "unknown")).lower()
    conf = float(data.get("confidence", 0.5) or 0.5)
    verdict = {"ad": Verdict.AD, "program": Verdict.PROGRAM}.get(label, Verdict.UNKNOWN)
    return verdict, max(0.0, min(1.0, conf))


class VisionLLMDetector(Detector):
    name = "vision_llm"
    expensive = True

    def __init__(self, provider="anthropic", model="claude-haiku-5-5", interval_s=5.0,
                 api_key_env="ANTHROPIC_API_KEY", ollama_host="http://localhost:11434", timeout=20):
        self.provider = provider
        self.model = model
        self.interval_s = float(interval_s)
        self.api_key = os.environ.get(api_key_env, "")
        self.ollama_host = ollama_host.rstrip("/")
        self.timeout = timeout
        if provider == "anthropic" and not self.api_key:
            raise ValueError(f"{api_key_env} is not set")
        self._pool = ThreadPoolExecutor(max_workers=1)
        self._future: Future | None = None
        self._last_submit = float("-inf")
        self._latest: tuple[float, Vote] | None = None

    @classmethod
    def from_config(cls, dcfg: dict) -> "VisionLLMDetector | None":
        try:
            return cls(dcfg.get("provider", "anthropic"), dcfg.get("model", "claude-haiku-5-5"),
                       dcfg.get("interval_s", 5.0), dcfg.get("api_key_env", "ANTHROPIC_API_KEY"),
                       dcfg.get("ollama_host", "http://localhost:11434"))
        except ValueError as e:
            log.error("Vision LLM disabled: %s", e)
            return None

    def _ask(self, img_b64: str) -> str:
        if self.provider == "ollama":
            r = requests.post(f"{self.ollama_host}/api/generate", timeout=self.timeout, json={
                "model": self.model, "prompt": PROMPT, "images": [img_b64],
                "stream": False, "format": "json",
            })
            r.raise_for_status()
            return r.json().get("response", "")
        r = requests.post("https://api.anthropic.com/v1/messages", timeout=self.timeout, headers={
            "x-api-key": self.api_key,
            "anthropic-version": "2023-06-01",
            "content-type": "application/json",
        }, json={
            "model": self.model,
            "max_tokens": 60,
            "messages": [{"role": "user", "content": [
                {"type": "image", "source": {"type": "base64", "media_type": "image/jpeg", "data": img_b64}},
                {"type": "text", "text": PROMPT},
            ]}],
        })
        r.raise_for_status()
        return "".join(b.get("text", "") for b in r.json().get("content", []))

    def analyze(self, screen: np.ndarray, now: float) -> Vote | None:
        # Collect a finished answer.
        if self._future is not None and self._future.done():
            submitted_at = self._last_submit
            try:
                verdict, conf = parse_answer(self._future.result())
                if verdict != Verdict.UNKNOWN:
                    self._latest = (submitted_at, Vote(self.name, verdict, conf * 0.9, f"{self.model} says {verdict.value}"))
            except Exception as e:
                log.warning("Vision LLM call failed: %s", e)
            self._future = None
        # Kick off a new one.
        if self._future is None and now - self._last_submit >= self.interval_s:
            self._last_submit = now
            self._future = self._pool.submit(self._ask, _jpeg_b64(screen))
        if self._latest and now - self._latest[0] <= self.interval_s * 2:
            return self._latest[1]
        return None

    def close(self) -> None:
        self._pool.shutdown(wait=False, cancel_futures=True)
