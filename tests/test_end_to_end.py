"""Full pipeline on a synthetic camera recording: rectify -> detect -> decide -> score."""

import cv2

from mutesight.calibrate import save_regions
from mutesight.config import load_config
from mutesight.controllers import DryRunController
from mutesight.evaluate import score
from mutesight.runner import Runner
from mutesight.screen import ScreenRectifier
from mutesight.sources import FrameSource

from synth import AD_LABELS, CORNERS, LOGO_RECT, make_screen, to_camera, write_video
import numpy as np


def test_replay_mutes_ads_and_not_program(tmp_path):
    video = write_video(str(tmp_path / "clip.avi"), fps=10)
    cfg = load_config(tmp_path / "mutesight.yaml")
    cfg["screen"]["corners"] = CORNERS

    # Calibrate from a camera frame, as a user would.
    cam = to_camera(make_screen(4.0), np.random.default_rng(7))
    screen = ScreenRectifier.from_config(cfg).warp(cam)
    save_regions(cfg, screen, [LOGO_RECT], ["wxyz"], add=False)

    controller = DryRunController()
    result = Runner(cfg, controller).run(FrameSource(video, fps=5))
    s = score(result.records, AD_LABELS)
    print(s)

    assert s.missed_breaks == 0
    assert s.ad_muted_pct > 90
    assert s.program_muted_pct < 2
    assert s.mean_mute_latency_s is not None and s.mean_mute_latency_s < 3
    assert controller.history == [True, False, True, False]
