#!/usr/bin/env python3
"""Ask a local vision-language model (MLX) "program, ad or promo?" every 2 s of a clip, and save the answers.

Usage:
  .venv/bin/python bench.py MODEL_ID [--frames tv|full] [--mode multi|single|video] [--name NAME]

Frames come from extract_frames.sh (2 fps, frames/<set>/f_0001.jpg = t 0.0 s). Each query gets the 4 frames
ending at t (a 2 s span), as several images ("multi"), as a short video ("video"), or just the last frame
("single"). Results go to results/<name>.jsonl, one line per query.
"""
import argparse
import json
import re
import time
from pathlib import Path

import mlx.core as mx
from mlx_vlm import generate, load
from mlx_vlm.prompt_utils import apply_chat_template
from mlx_vlm.utils import load_config

HERE = Path(__file__).resolve().parent
PROMPT = (
    "These frames are consecutive moments from a TV, filmed by a phone. Is the TV showing the PROGRAM "
    "(the show or live game), an AD (commercial), or a PROMO (trailer / network promo)? Reply with JSON only: "
    '{"label": "program|ad|promo", "confidence": 0-100, "clues": "short reason"}.'
)
# v2: same question, but asks for the answer word first. Gemma 3n ignores the JSON-only instruction with v1.
PROMPT_V2 = (
    "These frames are consecutive moments from a TV, filmed by a phone. Is the TV showing the PROGRAM "
    "(the show or live game), an AD (commercial), or a PROMO (trailer / network promo)? Answer with exactly one "
    "word first: PROGRAM, AD or PROMO. Then give a short reason."
)
FPS = 2


def frames_for(t, frame_dir, n=4):
    """The n frames ending at clip time t (frame k is at (k-1)/FPS seconds)."""
    last = int(round(t * FPS)) + 1
    paths = [frame_dir / f"f_{k:04d}.jpg" for k in range(last - n + 1, last + 1) if k >= 1]
    return [str(p) for p in paths if p.exists()]


def parse(text):
    m = re.search(r"\{.*?\}", text, re.S)
    if m:
        try:
            obj = json.loads(m.group(0))
            label = str(obj.get("label", "")).lower()
            if label in ("program", "ad", "promo"):
                return label, obj.get("confidence"), obj.get("clues")
        except json.JSONDecodeError:
            pass
    low = text.lower()
    # Truncated JSON (the token limit cut the clues off): the label still comes first.
    m = re.search(r'"label"\s*:\s*"(program|ad|promo)', low)
    if m:
        conf = re.search(r'"confidence"\s*:\s*(\d+)', low)
        return m.group(1), int(conf.group(1)) if conf else None, None
    # v2 answers start with the word.
    m = re.match(r"\W*(program|ad|promo)\b", low)
    if m:
        return m.group(1), None, None
    for label in ("promo", "program", "ad"):
        if re.search(rf"\b{label}\b", low):
            return label, None, None
    return None, None, None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("model")
    ap.add_argument("--frames", default="tv", choices=["tv", "full"])
    ap.add_argument("--mode", default="multi", choices=["multi", "single", "video"])
    ap.add_argument("--name")
    ap.add_argument("--start", type=float, default=2)
    ap.add_argument("--end", type=float, default=106)
    ap.add_argument("--max-tokens", type=int, default=60)
    ap.add_argument("--prompt", default="v1", choices=["v1", "v2"])
    args = ap.parse_args()
    question = PROMPT if args.prompt == "v1" else PROMPT_V2

    name = args.name or args.model.split("/")[-1] + f"_{args.frames}_{args.mode}"
    out = HERE / "results" / f"{name}.jsonl"
    out.parent.mkdir(exist_ok=True)
    frame_dir = HERE / "frames" / args.frames

    t0 = time.time()
    model, processor = load(args.model)
    config = load_config(args.model)
    load_s = time.time() - t0
    print(f"loaded {args.model} in {load_s:.1f} s")

    with out.open("w") as f:
        t = args.start
        while t <= args.end + 1e-6:
            paths = frames_for(t, frame_dir)
            if args.mode == "single":
                paths = paths[-1:]
            kwargs = {}
            if args.mode == "video":
                prompt = apply_chat_template(processor, config, question, num_images=0, video=paths)
                kwargs["video"] = paths
            else:
                prompt = apply_chat_template(processor, config, question, num_images=len(paths))
                kwargs["image"] = paths
            q0 = time.time()
            error = None
            try:
                res = generate(model, processor, prompt, max_tokens=args.max_tokens, temperature=0.0,
                               verbose=False, **kwargs)
                text = res.text if hasattr(res, "text") else str(res)
            except Exception as e:  # keep going; the error is part of the result
                text, error = "", f"{type(e).__name__}: {e}"
            secs = time.time() - q0
            label, conf, clues = parse(text)
            row = dict(t=t, frames=len(paths), mode=args.mode, prompt=args.prompt, seconds=round(secs, 3), label=label,
                       confidence=conf, clues=clues, raw=text.strip(), error=error,
                       peak_gb=round(mx.get_peak_memory() / 1e9, 2))
            f.write(json.dumps(row) + "\n")
            f.flush()
            print(f"{t:6.1f}s {secs:5.2f}s {label!s:8} {text.strip()[:90]!r}" + (f" ERROR {error}" if error else ""))
            if error and t == args.start:
                raise SystemExit(f"first query failed: {error}")
            t += 2
    print(f"saved {out} (load {load_s:.1f} s)")


if __name__ == "__main__":
    main()
