# MuteSight

**Point a camera at your TV and MuteSight mutes the commercials.**

It watches the screen the way you do, sees that the network logo or score bug
has disappeared (or that the app is showing an "Ad 1 of 3" badge), and sends
mute to the TV. When the show comes back, it unmutes. It works for live TV,
streaming apps, and sports, on any input, because it never touches HDMI.

```
 TV screen ──light──▶ camera ──▶ MuteSight ──Wi-Fi / IR──▶ TV mute
```

- **Hardware-agnostic:** any webcam, an ESP32-CAM, or an old iPhone running an IP-camera app.
- **Runs anywhere Python runs:** built for an old Windows laptop; macOS, Linux, and Raspberry Pi work too.
- **Fails safe:** when unsure it stays unmuted, and it never stays muted longer than 5 minutes.
- **Private by default:** all detection runs locally. The optional vision-LLM detector can use a local Ollama model.
- **Legal by design:** it looks at light coming off the screen. There's no HDMI capture and no DRM involved.

> Status: **v0.1, early.** The core pipeline works and is tested on synthetic
> recordings. It needs real-world clips from real TVs; see [CONTRIBUTING.md](CONTRIBUTING.md).

## How it decides

| Detector | Looks for | Good at | Default |
|---|---|---|---|
| `logo` | network logo or score bug in a corner (template match on edges) | live TV, sports, cable/YouTube TV/Hulu Live | on |
| `ocr` | "Ad 1 of 3", "Ad · 0:24", "will resume shortly" | ad-supported streaming apps | off |
| `vision_llm` | asks Claude or a local Ollama model "is this an ad?" | tie-breaker when the others are unsure | off |

Votes are combined by a small [decision engine](src/mutesight/engine.py). It
mutes after 1.5 s of steady ad evidence and unmutes after 0.5 s of program,
so it errs toward letting you hear the show.

## Quick start (Windows laptop)

1. Install [Python 3.11+](https://www.python.org/downloads/) (check "Add to PATH").
2. In PowerShell:
   ```powershell
   git clone https://github.com/<you>/mutesight.git
   cd mutesight
   py -m venv .venv
   .venv\Scripts\activate
   pip install -e ".[samsung]"          # or ".[all]"
   copy config.example.yaml mutesight.yaml
   ```
3. Point the camera at the TV. Use a USB webcam, or turn the laptop so its built-in camera faces the screen (lid open).
4. **Calibrate:** with a show on screen that has a visible logo or score bug, run
   ```powershell
   mutesight calibrate
   ```
   Press SPACE to freeze, click the TV's four corners, then drag a box around the logo or score bug.
   Repeat with `--add --keep-corners` on other channels or games to add more templates.
5. **Connect the TV:** edit `controller:` in `mutesight.yaml` (for Samsung: `type: samsung` and the TV's IP), then
   ```powershell
   mutesight test-tv           # accept the "Allow" prompt on the TV the first time
   ```
6. **Run it:**
   ```powershell
   mutesight run --preview     # drop --preview once you trust it
   ```

No TV handy? `python scripts/make_demo.py` renders a fake two-minute
broadcast, then `mutesight -c demo/mutesight.yaml replay demo/clip.avi --labels demo/labels.csv --preview`.

## TV control

| `controller.type` | Works with | Notes |
|---|---|---|
| `samsung` | Samsung Tizen TVs (2016+) | Local Wi-Fi, ~50 ms. Mute is a toggle, so start with the TV unmuted. |
| `smartthings` | Samsung and other SmartThings TVs | Cloud, explicit mute/unmute. Tokens expire daily; see [docs/SMARTTHINGS.md](docs/SMARTTHINGS.md). |
| `broadlink` | anything with an IR remote | Broadlink RM blaster; learn your remote's MUTE code. Experimental. |
| `dryrun` | — | Logs only. Default. |

Adding LG webOS, Roku ECP, Sonos, or Home Assistant is about 30 lines of code;
see [ARCHITECTURE.md](docs/ARCHITECTURE.md#adding-a-controller).

## Camera tips

- The TV should fill at least a third of the frame, and the logo corner must be visible.
- Avoid reflections from windows and lamps. Calibrate at night and during the day if the room changes a lot.
- 720p is plenty. MuteSight analyzes 5 frames a second at 960×540.
- An **old iPhone** works today as the camera: run any IP-camera app and set `source:` to its RTSP/MJPEG URL.
- An **ESP32-CAM** (~$10) works the same way; see [firmware/esp32-cam](firmware/esp32-cam/README.md).

## Tuning

`mutesight run --timeline log.csv` writes every frame's votes. Typical fixes:

- **Program gets muted:** lower `detectors.logo.threshold` (e.g. 0.45), or add templates for that channel.
- **Ads not muted:** raise the threshold; check `--preview` to see whether the box sits on the logo.
- **Channel has no logo:** enable `ocr` for streaming, or `vision_llm` as a backstop.

Record a clip with your phone, label the ad breaks in a CSV, and score any change:
```
mutesight replay my_game.mp4 --labels my_game_labels.csv
```

## Roadmap

- [x] Laptop app: logo, OCR and vision-LLM detectors; Samsung, SmartThings and IR control
- [ ] Auto-find the TV corners (no clicking)
- [ ] Ad fingerprint library: recognize repeat ads instantly
- [ ] Auto-learn logo templates while you watch
- [ ] MQTT / Home Assistant integration
- [ ] ESP32-S3 standalone build (camera + IR in one $15 device)
- [ ] iOS app

See [docs/PORTING.md](docs/PORTING.md) for the ESP32 and iOS plans.

## License

MIT. See [LICENSE](LICENSE).
