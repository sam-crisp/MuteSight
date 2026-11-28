# Porting plan: ESP32 and iOS

The laptop app is the reference implementation. Ports should match the
[decision engine spec](ARCHITECTURE.md#decision-engine-spec) and the
[logo detector spec](ARCHITECTURE.md#logo-detector-spec), and be scored on the
same labeled clips with `mutesight replay`.

## ESP32 / "Arduino"

A classic Arduino (Uno/Nano) can't process camera frames. The ESP32 family,
which you program with the Arduino IDE, can.

### Phase 1: ESP32-CAM as a Wi-Fi camera (works today)

1. Get an AI-Thinker ESP32-CAM (~$10) and a USB programmer board.
2. In the Arduino IDE, open **File → Examples → ESP32 → Camera → CameraWebServer**, select the AI-Thinker board, set your Wi-Fi, and flash it.
3. Set `source: http://<esp32-ip>:81/stream` in `mutesight.yaml`.

The laptop does all the thinking; the ESP32 is just a cheap camera you can mount anywhere.

### Phase 2: standalone ESP32-S3 (planned)

Target: an ESP32-S3 with 8 MB PSRAM and an OV2640/OV5640 camera, plus a 940 nm IR LED, for about $15–20.

| Piece | Approach |
|---|---|
| Capture | `esp_camera` at QVGA/VGA grayscale, ~3 fps |
| Rectify | Precompute a lookup table from the 4 corners (one-time); warp only the logo windows, not the whole frame |
| Logo detect | Blur + Sobel/Canny + NCC on a ~100×55 template; ESP-DSP for speed. Templates are made on the laptop and copied to flash |
| Engine | Direct C++ port of `engine.py` (~150 lines) |
| Mute | IR via `IRremoteESP8266` (`sendSamsung` etc.) or Samsung WebSocket via `ArduinoWebsockets` (wss, port 8002) |
| Setup | Web page on the ESP32 shows a snapshot; click corners and box the logo |

OCR and the vision LLM stay laptop-only, or the ESP32 can call a vision-LLM API directly over Wi-Fi.

## iOS app

Until it exists, an old iPhone can already be the camera: run an IP-camera app and point `source:` at its stream.

### Native app plan (Swift)

| Piece | iOS API |
|---|---|
| Capture | `AVCaptureSession`, 5 fps, locked focus and exposure |
| Find the TV automatically | `VNDetectRectanglesRequest` → corners → `CIPerspectiveCorrection` |
| Logo detect | Port of the logo spec using vImage/Accelerate, or a tiny Core ML classifier trained on community clips |
| OCR | `VNRecognizeTextRequest` (built in, fast, offline) |
| Vision LLM | URLSession to the Anthropic API, or a small on-device model |
| Samsung control | `URLSessionWebSocketTask` to `wss://<tv>:8002/api/v2/channels/samsung.remote.control?name=<base64>`; handle the TV's self-signed certificate in the auth challenge |
| SmartThings | URLSession + OAuth (ASWebAuthenticationSession) |
| Always on | iOS won't run the camera in the background. Run in the foreground with `isIdleTimerDisabled = true`, plugged in, on a stand. Guided Access keeps it locked to the app |

The engine port is about 150 lines of Swift; match its behavior with the
same synthetic and labeled clips.
