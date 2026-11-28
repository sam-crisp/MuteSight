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
and test results are comparable. Reference: `src/mutesight/engine.py`.

**Inputs per frame:** votes, timestamp, mean luma of the flattened screen (downscaled to 96×54).

**Vote fields:** `verdict`, `confidence`, `instant`, `remaining_s`, `final`, `observed_at`.

**Transition detection**
- `dark` = luma < `dark_threshold`.
- `ramp` = luma fell on ≥ `fade_min_frames` consecutive frames (by > 0.5 each) and in total by ≥ `fade_min_drop` × the luma where the run started.
- `deep` = luma ≤ `fade_floor` and ≥ `fade_drop` below the max over the last `fade_window_s`.
- `transition` = dark or ramp or deep.

**Vote filtering**
- On dark frames, drop everything except instant votes and PROGRAM votes with confidence ≥ 0.75.
- If muted by prediction and the frame is a transition, also drop PROGRAM votes (no flapping mid-fade).

**Combine:** `ad` / `prog` = max confidence per verdict (0 if none). Both 0 → UNKNOWN; `ad > prog` → AD; else PROGRAM.

**Order of checks**
1. Muted for `max_mute_s` → unmute (forced), no predictive/slow mutes for `cooldown_after_forced_unmute_s`.
2. While muted, if no instant AD vote this frame:
   a. countdown of the final ad (`final` is not False) has reached `observed_at + remaining_s − countdown_lead_s` → unmute;
   b. an instant PROGRAM vote → unmute.
3. While unmuted:
   a. an instant AD vote → mute (ignores cooldown);
   b. a transition, not in cooldown, `black_policy` ≠ never, no PROGRAM vote ≥ `preempt_block_confidence`, and (`black_policy` = always or a break is due) → mute (predictive).
4. Hysteresis: UNKNOWN holds; evidence == state clears pending; otherwise start or continue pending and switch after `mute_after_s` (`predicted_mute_after_s` if a break is due) or `unmute_after_s`.

**Break model**
- On mute: remember start. On unmute: if muted ≥ `min_break_s`, record the break; if a previous break end exists, record segment = start − previous end; set last end = now. Forced unmutes set last end only.
- Expected segment = median of the last 8 segments, else `prior_segment_s`.
- Due when `now − ref ≥ max(min_segment_s, due_fraction × expected)`, ref = last break end or session start.

## Template detector specs

- Template: grayscale crop of the logo from a calibrated frame.
- Preprocess (template and window): 3×3 Gaussian blur → Canny(50, 150) → 3×3 dilate. (`gray` mode: blur only.)
- Search window: the region expanded by `pad` px (default 12) on each side.
- Score: max of normalized cross-correlation (`TM_CCOEFF_NORMED`). An all-zero window scores 0.
- **Logo:** any template ≥ threshold → `PROGRAM`, confidence `0.75 + 0.25·(s−thr)/(1−thr)`, instant if ≥ 0.9.
  None → `AD`, confidence `0.6 + 0.3·(thr−best)/thr`.
- **Logo fading with the picture:** over the last 6 frames, if screen luma dropped ≥ 10% and the logo
  region's luma dropped ≥ 0.6× as much, a match is reported as PROGRAM with confidence capped at 0.8,
  not instant. (A scene fade leaves the overlaid logo bright, so it still blocks predictive muting.)
- **Badge:** any template ≥ threshold (0.6) → `AD` 0.97 instant. None → `PROGRAM` 0.55 (weaker than any "no logo" vote).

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
