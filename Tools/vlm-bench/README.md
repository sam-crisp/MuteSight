# vlm-bench

Asks free, local vision-language models (run with [MLX](https://github.com/ml-explore/mlx) through
[mlx-vlm](https://github.com/Blaizzy/mlx-vlm)) whether a TV clip shows the **program**, an **ad** or a **promo**,
every 2 s, and scores the answers against hand labels. It's a Mac-side experiment to see whether a small VLM
is worth putting on the phone as a judge. Results so far are in [summary.md](summary.md).

## Setup (Apple silicon Mac)

```bash
brew install python@3.12 ffmpeg
cd Tools/vlm-bench
/opt/homebrew/bin/python3.12 -m venv .venv
.venv/bin/pip install -r requirements.txt
./extract_frames.sh ~/Downloads/IMG_2662.MOV
```

`frames/`, `.venv/` and the model weights (in `~/.cache/huggingface`) are not committed.

## Run

```bash
.venv/bin/python bench.py mlx-community/Qwen2.5-VL-3B-Instruct-4bit --mode single --prompt v2
python3 score.py                # table over results/*.jsonl
```

- `--frames tv|full`: the TV crop (default) or the whole phone frame.
- `--mode multi|single|video`: the 4 frames ending at t (2 s span), only the last frame, or the 4 frames as a video.
- `--prompt v1|v2`: v1 asks for JSON only; v2 asks for the answer word first, then a reason.

Each query writes one line to `results/<name>.jsonl`: time, answer, parsed label, seconds, peak GPU memory.
Scoring skips the first 8 s and ±2.5 s around the content→ad boundary in `Fixtures/IMG_2662.labels.json`.
