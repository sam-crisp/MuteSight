# Architecture

```
┌──────────────┐   frame   ┌────────────────┐  960x540  ┌───────────┐  votes  ┌──────────────┐  mute?  ┌────────────┐
│ FrameSource  │──────────▶│ ScreenRectifier│──────────▶│ Detectors │────────▶│DecisionEngine│────────▶│TVController│
│ webcam/file/ │           │ 4-corner warp  │           │ logo, ocr,│         │ hysteresis,  │         │ samsung,   │
│ MJPEG/RTSP   │           └────────────────┘           │ vision_llm│         │ safety valve │         │ smartthings│
└──────────────┘                                        └───────────┘         └──────────────┘         │ IR, dryrun │
                                                                                                        └────────────┘
```

Each box is small and swappable. The same pipeline runs live (`run`) and on
recordings (`replay`), so a recorded clip is a faithful test.

## Why a camera?

Streams and HDMI carry HDCP encryption. Capturing HDMI to analyze it means
working around that encryption, which is legally and technically messy.
Analyzing the TV's audio output only lets you mute a downstream speaker, and
once you mute you can't tell when the show is back. A camera sidesteps both
problems: it sees what you see, and muting the TV doesn't blind it.

## Components

| Module | Responsibility |
|---|---|
| `sources.py` | Yields `(timestamp, BGR frame)`. Live sources are throttled to `fps`; files replay as fast as possible using video time. Streams reconnect with backoff. |
| `screen.py` | Perspective-warps the TV quad to a fixed 960×540 image, so detector coordinates don't depend on the camera. |
| `detectors/` | Each returns a `Vote(verdict, confidence, detail)` or `None`. |
| `engine.py` | Combines votes and decides mute state. Pure Python, no dependencies. |
| `controllers/` | `set_muted(bool)`, which must be idempotent. `ToggleController` tracks state for toggle-only devices. |
| `runner.py` | The loop, preview window, CSV timeline. |
| `evaluate.py` | Scores a replay against labeled ad breaks. |

## Decision engine spec

Ports to other platforms (ESP32, iOS) must implement exactly this, so behavior
and test results are comparable.

State: `state ∈ {PROGRAM, AD}` (starts PROGRAM), `state_since`, `pending`, `pending_since`, `no_mute_until`.

Each frame:

1. `evidence = UNKNOWN` if the frame is dark (mean gray < `dark_threshold`).
2. Else `ad = max conf of AD votes`, `prog = max conf of PROGRAM votes` (0 if none).
   Both 0 → `UNKNOWN`; `ad > prog` → `AD`; otherwise `PROGRAM` (ties go to PROGRAM).
3. If `state == AD` and muted for `max_mute_s`: switch to PROGRAM, set `no_mute_until = now + cooldown`.
4. `UNKNOWN` → no change (doesn't reset `pending`).
5. `evidence == state` → clear `pending`.
6. `evidence == AD` and `now < no_mute_until` → no change.
7. If `pending != evidence`: `pending = evidence`, `pending_since = now`.
8. Switch when `now - pending_since ≥ mute_after_s` (to AD) or `unmute_after_s` (to PROGRAM).

Expensive detectors (`vision_llm`) run only when no cheap vote reaches
`decisive_confidence`, if `only_when_uncertain` is true.

## Logo detector spec

- Template: grayscale crop of the logo from a calibrated frame.
- Preprocess (template and window): 3×3 Gaussian blur → Canny(50, 150) → 3×3 dilate. (`gray` mode: blur only.)
- Search window: the region expanded by `pad` px (default 12) on each side.
- Score: max of normalized cross-correlation (`TM_CCOEFF_NORMED`). An all-zero window scores 0.
- Any template ≥ threshold → `PROGRAM`, confidence `0.75 + 0.25·(s−thr)/(1−thr)`.
- None → `AD`, confidence `0.6 + 0.3·(thr−best)/thr`.

## Adding a detector

```python
from mutesight.detectors.base import Detector
from mutesight.types import Verdict, Vote

class BlueScreenDetector(Detector):
    name = "blue"
    def analyze(self, screen, now):
        if screen[..., 0].mean() > 200:
            return Vote(self.name, Verdict.AD, 0.7, "very blue")
        return None   # no opinion
```
Register it in `detectors/__init__.py:build_detectors` and add a config block.
Return `None` rather than `PROGRAM` when absence of your signal proves nothing.

## Adding a controller

```python
import requests
from mutesight.controllers.base import ToggleController

class RokuController(ToggleController):   # Roku ECP only has a mute toggle
    name = "roku"
    def __init__(self, host):
        super().__init__()
        self.host = host
    def toggle(self):
        requests.post(f"http://{self.host}:8060/keypress/VolumeMute", timeout=3)
```
Devices with explicit mute/unmute subclass `TVController` and implement `set_muted()`.
Register in `controllers/__init__.py:build_controller`.

## Testing

`pytest` runs unit tests and an end-to-end replay of a synthetic camera
recording (`tests/synth.py`): a semi-transparent logo, moving content behind
it, a perspective-warped and noisy camera view, and black frames at some
break boundaries but not others. Real labeled clips are the next step.
