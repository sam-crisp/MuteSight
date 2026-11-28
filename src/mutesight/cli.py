"""mutesight command line.

  mutesight calibrate              click TV corners, box the logo / score bug
  mutesight run --preview          watch and mute (preview window optional)
  mutesight replay clip.mp4        dry-run on a recording; --labels to score it
  mutesight test-tv                mute, wait, unmute: checks your controller
"""

from __future__ import annotations

import argparse
import logging
import sys
import time

from . import __version__
from .config import load_config


def _setup_logging(verbose: bool) -> None:
    logging.basicConfig(level=logging.DEBUG if verbose else logging.INFO,
                        format="%(asctime)s %(levelname)-7s %(message)s", datefmt="%H:%M:%S")


def cmd_calibrate(a, cfg):
    from .calibrate import calibrate
    calibrate(cfg, a.config, a.source, a.image, a.add, a.keep_corners, a.ad_badge)


def cmd_run(a, cfg):
    from .controllers import build_controller
    from .runner import Runner
    from .sources import FrameSource
    controller = build_controller(cfg, "dryrun" if a.dry_run else None)
    source = FrameSource(a.source if a.source is not None else cfg["source"], fps=cfg.get("fps", 5))
    logging.info("MuteSight %s: source=%s controller=%s", __version__, source.target, controller.name)
    Runner(cfg, controller, preview=a.preview, timeline_path=a.timeline, keep_records=False).run(source)


def cmd_replay(a, cfg):
    from .controllers import DryRunController
    from .evaluate import load_labels, score
    from .runner import Runner
    from .sources import FrameSource
    if a.fps:
        cfg["fps"] = a.fps
    result = Runner(cfg, DryRunController(), preview=a.preview, timeline_path=a.timeline).run(
        FrameSource(a.video, fps=cfg.get("fps", 5)))
    print(f"\n{len(result.transitions)} transitions:")
    for r in result.transitions:
        m, s = divmod(r.t, 60)
        print(f"  {int(m):3d}:{s:04.1f}  {'MUTE  ' if r.muted else 'UNMUTE'}  {r.reason}")
    print("\n" + result.timing())
    if a.labels:
        print(str(score(result.records, load_labels(a.labels))))


def cmd_test_tv(a, cfg):
    from .controllers import build_controller
    c = build_controller(cfg)
    print(f"Using controller: {c.name}. Muting for {a.seconds}s...")
    c.set_muted(True)
    time.sleep(a.seconds)
    c.set_muted(False)
    c.close()
    print("Unmuted. If the TV did both, you're set.")


def main(argv=None) -> int:
    p = argparse.ArgumentParser(prog="mutesight", description="Camera-based TV commercial muter")
    p.add_argument("--version", action="version", version=__version__)
    p.add_argument("-c", "--config", default="mutesight.yaml", help="config file (default: mutesight.yaml)")
    p.add_argument("-v", "--verbose", action="store_true")
    sub = p.add_subparsers(dest="cmd", required=True)

    s = sub.add_parser("calibrate", help="set TV corners and logo templates")
    s.add_argument("--source", help="override camera/stream/file")
    s.add_argument("--image", help="calibrate from a still image instead of the camera")
    s.add_argument("--add", action="store_true", help="add templates instead of replacing them")
    s.add_argument("--keep-corners", action="store_true", help="reuse saved TV corners")
    s.add_argument("--ad-badge", action="store_true",
                   help="during an ad: box the app's 'Ad' label for instant muting")
    s.set_defaults(func=cmd_calibrate)

    s = sub.add_parser("run", help="watch the TV and mute commercials")
    s.add_argument("--source")
    s.add_argument("--preview", action="store_true", help="show what the detector sees")
    s.add_argument("--dry-run", action="store_true", help="log decisions, don't touch the TV")
    s.add_argument("--timeline", help="write per-frame CSV log")
    s.set_defaults(func=cmd_run)

    s = sub.add_parser("replay", help="dry-run detection on a recorded video")
    s.add_argument("video")
    s.add_argument("--labels", help="CSV of ad breaks (start,end) to score against")
    s.add_argument("--timeline", help="write per-frame CSV log")
    s.add_argument("--fps", type=float, help="analysis frame rate (default: config fps)")
    s.add_argument("--preview", action="store_true")
    s.set_defaults(func=cmd_replay)

    s = sub.add_parser("test-tv", help="mute then unmute using the configured controller")
    s.add_argument("--seconds", type=float, default=3)
    s.set_defaults(func=cmd_test_tv)

    a = p.parse_args(argv)
    _setup_logging(a.verbose)
    cfg = load_config(a.config)
    if a.cmd == "run" and not (cfg["detectors"]["logo"].get("regions") or cfg["detectors"]["badge"].get("regions")) \
            and not any(cfg["detectors"][k].get("enabled") for k in ("ocr", "vision_llm")):
        print("No detectors configured yet. Run `mutesight calibrate` first.", file=sys.stderr)
        return 2
    a.func(a, cfg)
    return 0


if __name__ == "__main__":
    sys.exit(main())
