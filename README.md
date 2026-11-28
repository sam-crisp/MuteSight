# MuteSight

**An iPhone app that watches your TV and tells shows from ads.** Point the camera at the TV and MuteSight reads
what is on screen (the network logo, the score bar, the streaming service's "Ad 2:30" badge, trailer text) and
shows what it thinks is happening as seven colored dots. Everything runs on the phone.

This is **Version 0**: detection only. It does not mute the TV yet. Samsung mute control comes next.

The full plan: [MuteSight technical plan](https://claude.ai/artifact/UM2Bnt1VricrYwTMAB1iqd).

## The seven dots

| # | Dot | Comes from (Version 0) |
|---|-----|------------------------|
| 1 | Sound on / off | Room loudness from the microphone (or the clip's audio). TV API and the on-screen mute icon come later. |
| 2 | Ad playing | Streaming "Ad" badge in any corner (decisive), or logo and score bar gone |
| 3 | Preview or promo | Trailer and promo words: "in theaters", "rated PG-13", "next on", "8/7c" |
| 4 | Ad break soon | Time since the last break vs. typical segment length, plus a stopped game clock |
| 5 | Live sports | Score bar learned along the bottom or top edge, or a game clock and period read by OCR |
| 6 | Network logo | Logo learned in a corner of the screen |
| 7 | Content likelihood | All of the above fused into one percentage |

Colors: green = good for watching, red = ad (would mute), amber = maybe, purple = promo, orange = break due,
blue = sports, gray = no or unknown. Tap a dot to see why.

## How it works

```
camera or clip ─▶ find the TV (Vision rectangles) ─▶ straighten to 16:9
                     ├─▶ logo and score-bar detector (edges that stay put while the picture moves)
                     ├─▶ OCR once a second (Vision) ─▶ "Ad" badge, countdown, promo words, game clock
                     └─▶ room loudness
                              ─▶ StatusEngine (smoothing, log-odds fusion, short dwell) ─▶ seven dots
```

| Folder | What |
|--------|------|
| `Sources/MuteSightCore` | Pure Swift logic: text parsing, overlay detector, sound and break estimators, `StatusEngine`. Unit-tested. |
| `Sources/MuteSightVision` | AVFoundation, Core Image and Vision: camera and video-file sources, screen locator, OCR, `AnalysisPipeline`. |
| `Sources/MuteSightReplay` | `mutesight-replay`, a macOS command-line tool that runs the pipeline on a recording. |
| `App/` | The SwiftUI iPhone app (XcodeGen spec in `App/project.yml`). |
| `Fixtures/` | Ground-truth labels for test recordings. |

## Run it

Requirements: a Mac with Xcode 16 or later, an iPhone on iOS 17 or later.

**Tests and replay (no iPhone needed):**

```sh
swift test
swift run -c release mutesight-replay ~/Movies/IMG_2662.MOV --labels Fixtures/IMG_2662.labels.json
```

The replay prints one line per second (phase, content %, the dots, logo and score-bar scores, audio level, badge
text) and how well the phase matches the labels. Add `--snapshots /tmp/ms` to save the straightened screen every
5 seconds, and `--crop x,y,w,h` (normalized, top-left origin) if it picks the wrong rectangle as the TV.

**The iPhone app:**

```sh
brew install xcodegen
cd App && xcodegen && open MuteSight.xcodeproj
```

Pick your team under Signing & Capabilities, choose your iPhone, and run. Use **Watch TV** for the camera or
**Play a recording** to analyze a clip from Files. Put the phone on a stand, plugged in, with the whole TV in view.

## Test recordings

`Fixtures/IMG_2662.labels.json` labels Sam's first clip: ESPN2 football until 1:13.8, then an ad break with an
"Ad 2:30" countdown badge. The clips themselves are not committed (they are large); keep them in `~/Movies` or
anywhere and pass the path. More clips, one per streaming service, each with a labels file, make the detector
better.

## Not in Version 0

- Muting or unmuting the TV (Samsung WebSocket control is next; see the plan).
- The TV's on-screen mute icon as a sound signal.
- A trained Core ML classifier and the on-device Foundation Model tie-breaker.
