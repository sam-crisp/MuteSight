"""Generate a demo clip + calibrated config so you can try MuteSight without a TV.

    python scripts/make_demo.py
    mutesight -c demo/mutesight.yaml replay demo/clip.avi --labels demo/labels.csv --preview
"""

import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "tests"))
sys.path.insert(0, str(ROOT / "src"))

from synth import AD_LABELS, CORNERS, LOGO_RECT, make_screen, to_camera, write_video  # noqa: E402

from mutesight.calibrate import save_regions  # noqa: E402
from mutesight.config import load_config, save_config  # noqa: E402
from mutesight.screen import ScreenRectifier  # noqa: E402

out = ROOT / "demo"
out.mkdir(exist_ok=True)
print("Rendering demo/clip.avi (2 minutes, 2 ad breaks)...")
write_video(str(out / "clip.avi"), fps=10)

cfg = load_config(out / "mutesight.yaml")
cfg["source"] = "clip.avi"
cfg["screen"]["corners"] = CORNERS
screen = ScreenRectifier.from_config(cfg).warp(to_camera(make_screen(4.0), np.random.default_rng(7)))
save_regions(cfg, screen, [LOGO_RECT], ["wxyz"], add=False)
save_config(cfg, out / "mutesight.yaml")

(out / "labels.csv").write_text("start,end\n" + "".join(f"{a},{b}\n" for a, b in AD_LABELS))
print("Done. Try:\n  mutesight -c demo/mutesight.yaml replay demo/clip.avi --labels demo/labels.csv")
