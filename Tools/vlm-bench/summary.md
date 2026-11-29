# VLM benchmark on IMG_2662.MOV (2026-11-28)

**The setup:**
- M4 Pro Mac, macOS 26.6.2, mlx-vlm 0.8.1, models at 4-bit unless noted.
- One query every 2 s of the clip (t = 2…106 s), at temperature 0, with max 60 tokens.
- 47 scored seconds: 32 program and 15 ad. Scoring skips t < 8 s and 71.3–76.3 s around the break.
- Frames are 768 px on the long side. They're either cropped to the TV (`tv`, a manual crop) or the whole phone frame (`full`).

**The prompts:**
- **v1:** the brief's question, asking for JSON only: label, confidence and clues.
- **v2:** the same question, but asking for the answer word first, then a reason.

**The modes:**
- **multi:** the 4 frames ending at t, as 4 images.
- **single:** only the latest frame.

| Run | Accuracy | Program | Ad | Unparsed | Median s/query | p95 s/query | Peak GB |
|---|---|---|---|---|---|---|---|
| **qwen2.5-vl-3b_tv_single_v2** | **94% (44/47)** | 100% (32/32) | **80% (12/15)** | 0 | **1.09** | 1.22 | 3.8 |
| qwen2.5-vl-3b_tv_single | 83% (39/47) | 100% (32/32) | 47% (7/15) | 0 | 1.27 | 1.41 | 3.8 |
| qwen2.5-vl-3b_tv_multi | 83% (39/47) | 100% (32/32) | 47% (7/15) | 1 | 3.80 | 3.87 | 4.1 |
| qwen2.5-vl-3b_full_multi | 70% (33/47) | 100% (32/32) | 7% (1/15) | 0 | 3.36 | 3.43 | 4.0 |
| smolvlm2-2.2b_tv_multi (bf16) | 64% (30/47) | 94% (30/32) | 0% (0/15) | 0 | 7.73 | 8.12 | 6.7 |
| gemma-3n-e4b_tv_multi | 30% (14/47) | 3% (1/32) | 87% (13/15) | 31 | 2.88 | 2.89 | 9.1 |
| gemma-3n-e4b_tv_multi_v2 | 28% (13/47) | 0% (0/32) | 87% (13/15) | 22 | 2.65 | 2.87 | 9.1 |
| gemma-3n-e2b_tv_multi | 21% (10/47) | 0% (0/32) | 67% (10/15) | 36 | 2.20 | 2.21 | 7.8 |
| gemma-3n-e2b_tv_multi_v2 | 17% (8/47) | 0% (0/32) | 53% (8/15) | 26 | 2.03 | 2.19 | 7.8 |
| FastVLM 0.5B / 1.5B | not run | | | | | | |

"Unparsed" means the answer contained no program/ad/promo label; it counts as wrong. The first query of each run
is left out of the timing, because it includes warm-up. Peak GB is MLX's peak GPU memory in the benchmark process,
so it includes the image processing.

## Findings

**Qwen2.5-VL-3B is the clear winner.**
- It follows the format.
- It never called the game an ad.
- It reads on-screen text: "Allstate", "You saved $900", "You're in good hands".
- Its misses are the swimming scene in the ad at 80–82 s, which it calls a "live swimming event". It also missed 94 s and 98 s (v2).

**Asking for the answer word first (v2) helped Qwen a lot**, taking it from 47% to 80% on the ad seconds.

**One frame was as good as four, and 3× faster.**
- Single frame: 1.1 s per query.
- Four frames: 3.8 s per query.

**Cropping to the TV matters.** On the whole phone frame (room, Christmas tree, sofa), Qwen caught 1 ad second in 15.

**Gemma 3n reads the "Ad 2:16" badge and judges the ad well, but ignores the answer format.**
- Most answers say "game" or "live game" rather than "program". Some call the game a "PROMO".
- Read loosely, counting any mention of advertisement/commercial/ad as "ad" and anything else as "program", E4B gets 45/47 and E2B gets 42/47 (v1 prompt).
- Using it would need constrained output (a grammar or logit bias), which mlx-vlm doesn't do out of the box.
- It is also the heaviest: 7.8–9.1 GB peak, because of the audio and vision towers.

**SmolVLM2-2.2B answers in the right format but says "program" for everything**, ads included. It's also the slowest at 7.7 s per query (the bf16 build).

**FastVLM was skipped.**
- `apple/FastVLM-1.5B` and `mlx-community/FastVLM-0.5B-bf16` both load their processor through repo-supplied Python code (`trust_remote_code`).
- That code needs PyTorch (`ImportError: … requires … torch`).
- I didn't install PyTorch or run the repo's code for this pass.
- The `InsightKeeper/FastVLM-*-MLX` builds are in Apple's app export format (CoreML vision encoder plus MLX LLM), not mlx-vlm's.

## Sample answers

| Model | t | Answer |
|---|---|---|
| Qwen single v2 | 20 s (game) | "PROGRAM — The TV is showing a live football game, as indicated by the players and the field layout." |
| Qwen single v2 | 80 s (ad) | "PROGRAM — The TV is showing a live swimming event with swimmers preparing to compete in a race." (wrong) |
| Qwen single v2 | 90 s (ad) | "AD — Reason: The frames show a static image with text and a timestamp, which is typical for an advertisement." |
| Qwen single v2 | 100 s (ad) | "AD — The text 'Allstate' and the phrase 'You're in good hands' are typical of an advertisement…" |
| Qwen single v2 | 106 s (ad) | "AD — The TV screen displays a commercial with the text 'Tuesday Night' and musical notes…" |
| Gemma E4B multi | 90 s (ad) | "The TV is showing an **AD (advertisement)**. The presence of the 'Ad 2:16' overlay in the top right corner…" |
| Gemma E4B multi v2 | 20 s (game) | "The TV is showing a **PROMO** (promotion). … a football game being broadcast on ESPN 2…" (wrong) |
| SmolVLM2 multi | 90 s (ad) | "program" (wrong) |

## Licenses

| Model | License | Commercial use |
|---|---|---|
| Qwen2.5-VL-3B | Qwen research license | No, without a separate agreement. (The larger Qwen2.5-VL sizes have different licenses.) |
| Gemma 3n | Gemma terms of use | Yes, with use restrictions |
| SmolVLM2 | Apache-2.0 | Yes |
| FastVLM | Apple ML research license | No |

## Caveats

- This is one clip, with one ad break (an Allstate ad and a swimming scene), and only 15 scored ad seconds. Treat the accuracy numbers as a first look.
- The timings are for an M4 Pro Mac. An iPhone 17 Pro Max will be slower. These models would also need porting to on-device MLX Swift (or Core ML).
