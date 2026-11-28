# ESP32-CAM as a MuteSight camera

Phase 1 needs no custom firmware: Espressif's stock example streams MJPEG
that MuteSight reads directly.

1. Arduino IDE → Boards Manager → install **esp32 by Espressif Systems**.
2. **File → Examples → ESP32 → Camera → CameraWebServer**.
3. In the sketch, select `CAMERA_MODEL_AI_THINKER` and enter your Wi-Fi name and password.
4. Board: **AI Thinker ESP32-CAM**. Flash via the USB programmer (hold IO0 to GND on boards without auto-reset).
5. Open the serial monitor to get its IP, then set:
   ```yaml
   source: http://<esp32-ip>:81/stream
   ```
6. In the camera's web UI, set the resolution to VGA or SVGA; higher just wastes Wi-Fi.

Mount it with a clear view of the TV, powered from any USB charger.

Phase 2 (standalone detection + IR on an ESP32-S3) is planned; see
[docs/PORTING.md](../../docs/PORTING.md).
