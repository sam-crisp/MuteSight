# Contributing

Thanks for helping kill commercials.

## Most valuable right now: real clips

Detection only gets good with real TVs, cameras and rooms.

1. Prop up your phone or webcam where MuteSight's camera would be and record 10–30 minutes that include ad breaks.
2. Write `labels.csv` with one `start,end` row per break (seconds or `mm:ss`).
3. Run `mutesight replay clip.mp4 --labels labels.csv` and open an issue with the score, your TV/camera, and the channel or app.
4. If you can share the clip, attach it. It becomes a regression test. Only share recordings you're comfortable posting publicly.

## Code

```
pip install -e ".[dev,all]"
pytest
```

- Keep `engine.py` dependency-free and in sync with the spec in `docs/ARCHITECTURE.md`. Ports depend on it.
- New detectors return `None` when they have no opinion.
- Controllers must be idempotent (`set_muted(True)` twice ≠ toggle twice).
- Anything that touches a network or a model goes behind an optional extra in `pyproject.toml`.

## Good first issues

- Controllers: LG webOS, Roku ECP, Sony Bravia, Sonos, Home Assistant / MQTT
- Auto-detect the TV corners
- A Windows tray app wrapper and Task Scheduler autostart instructions
