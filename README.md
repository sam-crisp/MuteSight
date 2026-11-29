# MuteSight

**An iPhone app that watches your TV and tells shows from ads.** Point the camera at the TV and MuteSight reads
the player's own markers (the ad counter, "Skip Ad", "Skip Intro", "Next Episode") and, as backup, the network logo,
the score bar and trailer text, then shows what it thinks is happening as seven colored dots. Everything runs on
the phone.

This is **Version 0**: detection only. It does not mute the TV yet. Samsung mute control comes next.

The full plan: [MuteSight technical plan](https://claude.ai/artifact/UM2Bnt1VricrYwTMAB1iqd).

## The seven dots

| # | Dot | Comes from (Version 0) |
|---|-----|------------------------|
| 1 | Sound on / off | Room loudness from the microphone (or the clip's audio). TV API and the on-screen mute icon come later. |
| 2 | Ad playing | The player's ad counter ("Ad 1:30", "Ad 1 of 3", "Sponsored") or a "Skip Ad" button: green light, decisive. Logo and score bar both gone, with no marker: amber only |
| 3 | Preview or promo | "Skip Intro / Recap / Preview / Credits" buttons and "Next Episode / Up Next / Continue Watching" prompts: decisive. Trailer words ("in theaters", "rated PG-13", "8/7c"): backup |
| 4 | Ad break soon | Time since the last break vs. typical segment length, plus a stopped game clock |
| 5 | Live sports | Score bar learned along the bottom or top edge, or a game clock and period read by OCR |
| 6 | Network logo | Logo learned in a corner of the screen |
| 7 | Content likelihood | All of the above fused into one percentage |

Colors: green = good for watching, red = ad (would mute), amber = maybe, purple = promo, orange = break due,
blue = sports, gray = no or unknown. Tap a dot to see why.

## How it works

**Markers first.** Nearly every ad-supported service draws a fixed ad counter during ads, and previews and recaps
come with Skip or Continue buttons. These are small, so MuteSight cuts each corner out of the straightened screen
at 4K and reads it on its own (about four times larger to Vision than a full-screen pass). A corner where a marker
was just seen is read every frame; the other corners take turns, favoring top-right and bottom-right. A countdown
on the counter holds the ad state until it runs out, even if an advertiser's end card covers the counter; it ends
early only when the show's logo and score bar have been back for 3 seconds.

**When there is no counter** (live channels often pass the network's own ads through with no player graphics):

- *Live sports rule:* if the show's logo and score bar were both on screen recently and both disappear for 3
  seconds, it's an ad.
- *Your mute presses teach it.* The mic spots a mute or unmute as a sharp loudness step (not a fade, and not the
  short silence between two ads). Muting while the app thought the show was on is a correction: the last 10
  seconds and everything until you unmute are saved as ad frames. Unmuting during what it thought was an ad ends
  the ad and saves the show. A press alone is a "soft" label (you might mute for a phone call); it becomes firm
  when the logo and score bar agree, or when the same frames are seen again.
- *Fingerprint library:* small Vision feature prints of the screen, labeled by the ad counter, the sports rule and
  your presses, saved on the phone (Application Support/Fingerprints). Two firm ad matches in a row mean an ad, so
  repeat commercials are caught with or without a counter. A match never labels frames itself, so the library
  can't teach itself.

`PlatformHint` in `Markers.swift` lists where each service puts its counter and buttons. Only YouTube TV's
top-right counter is confirmed from a real clip; the rest are guesses until we have a clip from each service, and
the scanner reads every corner anyway.

```
camera or clip ─▶ find the TV (Vision rectangles) ─▶ straighten to 16:9
                     ├─▶ logo and score-bar detector (edges that stay put while the picture moves)
                     ├─▶ corner scan, every frame (zoomed OCR) ─▶ ad counter, countdown, Skip / Continue buttons
                     ├─▶ full-screen OCR every 2 s (Vision) ─▶ promo words, game clock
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

The replay prints one line per second (phase, content %, the dots, logo and score-bar scores, audio level, and
what decided the phase), the markers it saw, and how well the phase matches the labels. `--verbose` also prints
the text read in each corner. Add `--snapshots /tmp/ms` to save the straightened screen every
5 seconds, `--library DIR` to load and save a fingerprint library, `--no-markers` to see how it does without
the ad counter, `--presses 80:mute,104:unmute` to pretend you pressed mute, and `--crop x,y,w,h` (normalized, top-left origin) if it picks the wrong rectangle as the TV.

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
anywhere and pass the path. More clips, one per streaming service, each showing an ad break and a Skip or
Continue button, make the detector better and let us confirm each service's marker positions.

## Not in Version 0

- Muting or unmuting the TV (Samsung WebSocket control is next; see the plan).
- The TV's on-screen mute icon as a sound signal.
- A trained Core ML classifier and the on-device Foundation Model tie-breaker.
