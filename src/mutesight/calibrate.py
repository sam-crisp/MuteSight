"""Interactive calibration (needs a desktop; uses OpenCV windows).

1. Freeze a frame where the program is on and the network logo / score bug is visible.
2. Click the TV's four corners: top-left, top-right, bottom-right, bottom-left.
3. Drag a box around each logo or score bug (ENTER after each, ESC when done).

Templates are saved as PNGs in templates/ next to the config file. Run again
with --add on a different channel or game to add more templates; any match
counts as "program".
"""

from __future__ import annotations

import logging
from pathlib import Path

import cv2
import numpy as np

from .config import resolve_path, save_config
from .detectors.logo import texture_score
from .screen import ScreenRectifier
from .sources import FrameSource

log = logging.getLogger(__name__)
WIN = "MuteSight calibration"


def _freeze_frame(source: FrameSource) -> np.ndarray:
    print("Showing camera. Press SPACE when the program (with its logo/score bug) is on screen. ESC to cancel.")
    for _, frame in source.frames():
        view = frame.copy()
        cv2.putText(view, "SPACE = use this frame   ESC = cancel", (10, 30),
                    cv2.FONT_HERSHEY_SIMPLEX, 0.8, (0, 255, 255), 2)
        cv2.imshow(WIN, view)
        k = cv2.waitKey(1) & 0xFF
        if k == 32:
            return frame
        if k == 27:
            break
    raise SystemExit("Calibration cancelled")


def _pick_corners(frame: np.ndarray) -> list[list[float]]:
    pts: list[tuple[int, int]] = []
    names = ["top-left", "top-right", "bottom-right", "bottom-left"]

    def on_mouse(event, x, y, *_):
        if event == cv2.EVENT_LBUTTONDOWN and len(pts) < 4:
            pts.append((x, y))

    cv2.setMouseCallback(WIN, on_mouse)
    while True:
        view = frame.copy()
        for i, p in enumerate(pts):
            cv2.circle(view, p, 6, (0, 255, 0), -1)
            if i:
                cv2.line(view, pts[i - 1], p, (0, 255, 0), 2)
        if len(pts) == 4:
            cv2.line(view, pts[3], pts[0], (0, 255, 0), 2)
            msg = "ENTER = accept   R = redo"
        else:
            msg = f"Click the TV's {names[len(pts)]} corner   (R = redo, F = use full frame)"
        cv2.putText(view, msg, (10, 30), cv2.FONT_HERSHEY_SIMPLEX, 0.7, (0, 255, 255), 2)
        cv2.imshow(WIN, view)
        k = cv2.waitKey(20) & 0xFF
        if k in (ord("r"), ord("R")):
            pts.clear()
        elif k in (ord("f"), ord("F")):
            return None
        elif k in (13, 10) and len(pts) == 4:
            return [[float(x), float(y)] for x, y in pts]
        elif k == 27:
            raise SystemExit("Calibration cancelled")


def save_regions(cfg: dict, screen: np.ndarray, rects, names: list[str], add: bool) -> list[dict]:
    tdir = resolve_path(cfg, "templates")
    tdir.mkdir(parents=True, exist_ok=True)
    logo_cfg = cfg["detectors"]["logo"]
    regions = list(logo_cfg.get("regions") or []) if add else []
    for (x, y, w, h), name in zip(rects, names):
        crop = cv2.cvtColor(screen[y:y + h, x:x + w], cv2.COLOR_BGR2GRAY)
        tex = texture_score(crop)
        if tex < 50:
            print(f"  ! '{name}' looks very flat (texture {tex:.0f}); it may match poorly. Try a tighter box.")
        fname = f"{name}.png"
        cv2.imwrite(str(tdir / fname), crop)
        regions = [r for r in regions if r.get("name") != name]
        regions.append({"name": name, "rect": [int(x), int(y), int(w), int(h)],
                        "template": f"templates/{fname}", "pad": 12})
    logo_cfg["regions"] = regions
    logo_cfg["enabled"] = True
    return regions


def calibrate(cfg: dict, config_path: str, source_spec=None, image: str | None = None,
              add: bool = False, keep_corners: bool = False) -> None:
    if image:
        frame = cv2.imread(image)
        if frame is None:
            raise SystemExit(f"Could not read image {image}")
        cv2.namedWindow(WIN, cv2.WINDOW_NORMAL)
    else:
        cv2.namedWindow(WIN, cv2.WINDOW_NORMAL)
        src = FrameSource(source_spec if source_spec is not None else cfg["source"], fps=15)
        try:
            frame = _freeze_frame(src)
        finally:
            src.close()

    if not (keep_corners and cfg["screen"].get("corners")):
        cfg["screen"]["corners"] = _pick_corners(frame)
    screen = ScreenRectifier.from_config(cfg).warp(frame)

    print("Drag a box around each logo / score bug. ENTER (or SPACE) after each box, ESC when finished.")
    rects = cv2.selectROIs(WIN, screen, showCrosshair=False, fromCenter=False)
    rects = [tuple(int(v) for v in r) for r in np.array(rects).reshape(-1, 4) if r[2] > 4 and r[3] > 4]
    cv2.destroyAllWindows()
    if not rects:
        print("No regions selected; corners saved only.")
    names = []
    for i, _ in enumerate(rects, 1):
        default = f"logo{i}" if not add else f"logo_{len(cfg['detectors']['logo'].get('regions') or []) + i}"
        n = input(f"Name for region {i} [{default}]: ").strip() or default
        names.append("".join(c if c.isalnum() or c in "-_" else "_" for c in n))
    save_regions(cfg, screen, rects, names, add)
    cv2.imwrite(str(resolve_path(cfg, "calibration_screen.png")), screen)
    save_config(cfg, config_path)
    print(f"Saved {config_path} with {len(cfg['detectors']['logo']['regions'])} region(s).")
