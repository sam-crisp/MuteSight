"""Config loading: YAML merged over defaults. Plain dicts keep it easy to port."""

from __future__ import annotations

import copy
from pathlib import Path
from typing import Any

import yaml

DEFAULTS: dict[str, Any] = {
    "source": 0,
    "fps": 15,
    "screen": {"width": 960, "height": 540, "corners": None},
    "engine": {
        "mute_after_s": 1.5,
        "unmute_after_s": 0.3,
        "predicted_mute_after_s": 0.2,
        "max_mute_s": 300,
        "cooldown_after_forced_unmute_s": 60,
        "decisive_confidence": 0.8,
        "dark_threshold": 18,
        "fade_drop": 0.35,
        "fade_floor": 70,
        "fade_window_s": 0.8,
        "fade_min_frames": 4,
        "fade_min_drop": 0.15,
        "black_policy": "predict",
        "preempt_block_confidence": 0.85,
        "countdown_lead_s": 0.1,
        "min_break_s": 15,
        "min_segment_s": 60,
        "prior_segment_s": 360,
        "due_fraction": 0.7,
    },
    "detectors": {
        "badge": {"enabled": False, "threshold": 0.6, "mode": "edges", "regions": []},
        "logo": {"enabled": True, "threshold": 0.55, "mode": "edges", "regions": []},
        "ocr": {"enabled": False, "interval_s": 0.25, "rects": [], "patterns": None},
        "vision_llm": {
            "enabled": False,
            "provider": "anthropic",
            "model": "claude-haiku-5-5",
            "interval_s": 5.0,
            "only_when_uncertain": True,
            "api_key_env": "ANTHROPIC_API_KEY",
            "ollama_host": "http://localhost:11434",
        },
    },
    "controller": {
        "type": "dryrun",
        "samsung": {"host": "", "port": 8002, "token_file": "samsung-token.txt", "name": "MuteSight"},
        "smartthings": {"device_id": "", "token_env": "SMARTTHINGS_TOKEN", "oauth": None},
        "broadlink": {"host": "", "mute_code_hex": ""},
    },
}


def deep_merge(base: dict, override: dict) -> dict:
    out = copy.deepcopy(base)
    for k, v in (override or {}).items():
        if isinstance(v, dict) and isinstance(out.get(k), dict):
            out[k] = deep_merge(out[k], v)
        else:
            out[k] = v
    return out


def load_config(path: str | Path | None) -> dict:
    cfg = copy.deepcopy(DEFAULTS)
    base_dir = Path.cwd()
    if path:
        p = Path(path)
        base_dir = p.resolve().parent
        if p.exists():
            with p.open("r", encoding="utf-8") as f:
                cfg = deep_merge(cfg, yaml.safe_load(f) or {})
    cfg["_base_dir"] = str(base_dir)
    cfg["_path"] = str(path) if path else None
    return cfg


def save_config(cfg: dict, path: str | Path) -> None:
    clean = {k: v for k, v in cfg.items() if not k.startswith("_")}
    with Path(path).open("w", encoding="utf-8") as f:
        yaml.safe_dump(clean, f, sort_keys=False)


def resolve_path(cfg: dict, p: str) -> Path:
    path = Path(p)
    return path if path.is_absolute() else Path(cfg.get("_base_dir", ".")) / path
