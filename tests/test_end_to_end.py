"""Full pipeline on synthetic camera footage: rectify -> detect -> decide -> score."""

import numpy as np

from mutesight.calibrate import save_regions
from mutesight.config import load_config
from mutesight.controllers import DryRunController
from mutesight.evaluate import score
from mutesight.runner import Runner
from mutesight.screen import ScreenRectifier
from mutesight.sources import FrameSource

from synth import (TIMELINE, AD_LABELS, BADGE_RECT, CORNERS, LOGO_RECT, PREDICT_LABELS, PREDICT_TIMELINE, SCENE_FADE,
                   STREAM_LABELS, STREAM_TIMELINE, SyntheticSource, make_screen, to_camera, write_video)


def _cfg(tmp_path, timeline, logo_at=None, badge_at=None, **engine):
    cfg = load_config(tmp_path / "mutesight.yaml")
    cfg["screen"]["corners"] = CORNERS
    cfg["engine"].update(engine)
    rect = ScreenRectifier.from_config(cfg)
    rng = np.random.default_rng(7)
    if logo_at is not None:
        save_regions(cfg, rect.warp(to_camera(make_screen(logo_at, timeline=timeline), rng)),
                     [LOGO_RECT], ["wxyz"], add=False)
    else:
        cfg["detectors"]["logo"]["enabled"] = False
    if badge_at is not None:
        save_regions(cfg, rect.warp(to_camera(make_screen(badge_at, timeline=timeline), rng)),
                     [BADGE_RECT], ["ad_pill"], add=False, kind="badge")
    return cfg


def test_replay_video_file_mutes_ads_and_not_program(tmp_path):
    video = write_video(str(tmp_path / "clip.avi"), fps=10)
    cfg = _cfg(tmp_path, TIMELINE, logo_at=4.0)
    controller = DryRunController()
    result = Runner(cfg, controller).run(FrameSource(video, fps=10))
    s = score(result.records, AD_LABELS)
    print("\n" + str(s) + "\n" + result.timing())
    assert s.missed_breaks == 0
    assert s.ad_muted_pct > 90
    assert s.program_muted_pct < 2
    assert controller.history == [True, False, True, False]


def test_predictive_mute_on_fade_after_learning_cadence(tmp_path):
    cfg = _cfg(tmp_path, PREDICT_TIMELINE, logo_at=4.0, prior_segment_s=60, min_segment_s=20)
    result = Runner(cfg, DryRunController()).run(SyntheticSource(PREDICT_TIMELINE, fps=15))
    s = score(result.records, PREDICT_LABELS)
    print("\n" + str(s) + "\n" + result.timing())
    for r in result.transitions:
        print(f"  {r.t:7.3f}  {'MUTE' if r.muted else 'unmute'}  {r.reason}")
    assert s.missed_breaks == 0
    # Both breaks start with a fade: mute must land during the 1s fade, not after it.
    assert all(0 <= ms < 700 for ms in s.mute_latency_ms), s.mute_latency_ms
    assert all("predicted" in r.reason for r in result.transitions if r.muted)
    # The scene fade inside the show must not mute.
    a, b = SCENE_FADE
    assert not any(r.muted for r in result.records if a - 1 <= r.t <= b + 2)
    assert all(ms < 400 for ms in s.unmute_latency_ms), s.unmute_latency_ms


def test_streaming_badge_mutes_within_one_frame(tmp_path):
    cfg = _cfg(tmp_path, STREAM_TIMELINE, badge_at=35.0)
    result = Runner(cfg, DryRunController()).run(SyntheticSource(STREAM_TIMELINE, fps=15))
    s = score(result.records, STREAM_LABELS)
    print("\n" + str(s) + "\n" + result.timing())
    assert s.missed_breaks == 0
    assert s.mute_latency_ms[0] <= 1000 / 15 + 1     # the first frame that shows the badge
    assert s.unmute_latency_ms[0] <= 400
    assert s.program_muted_pct < 1
