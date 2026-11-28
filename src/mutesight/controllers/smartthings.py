"""Samsung (and other) TVs via the SmartThings cloud API.

Slower than the local API (cloud round trip) but has explicit mute/unmute
commands and can read the real mute state, so it never drifts.

Auth: SmartThings personal access tokens created after Dec 2024 last only
24 hours. For quick tests put one in SMARTTHINGS_TOKEN. For always-on use,
set up an OAuth app (see docs/SMARTTHINGS.md) and give MuteSight a token
file containing client_id, client_secret, and refresh_token; it refreshes
access tokens automatically and rewrites the file.
"""

from __future__ import annotations

import json
import logging
import os
import time
from pathlib import Path

import requests

from .base import TVController

log = logging.getLogger(__name__)
API = "https://api.smartthings.com/v1"


class SmartThingsController(TVController):
    name = "smartthings"

    def __init__(self, device_id: str, token_env: str = "SMARTTHINGS_TOKEN", oauth: dict | None = None):
        if not device_id:
            raise ValueError("controller.smartthings.device_id is required")
        self.device_id = device_id
        self.token_file = Path(oauth["token_file"]) if oauth and oauth.get("token_file") else None
        self._oauth: dict = {}
        if self.token_file:
            self._oauth = json.loads(self.token_file.read_text())
            self.token = self._oauth.get("access_token", "")
        else:
            self.token = os.environ.get(token_env, "")
        if not self.token and not self._oauth.get("refresh_token"):
            raise ValueError(f"No SmartThings token: set {token_env} or configure oauth.token_file")

    def _refresh(self) -> None:
        o = self._oauth
        if not o.get("refresh_token"):
            raise RuntimeError("SmartThings token expired and no refresh_token is configured")
        r = requests.post(f"{API}/oauth/token", timeout=10, auth=(o["client_id"], o["client_secret"]),
                          data={"grant_type": "refresh_token", "client_id": o["client_id"],
                                "refresh_token": o["refresh_token"]})
        r.raise_for_status()
        data = r.json()
        o["access_token"] = self.token = data["access_token"]
        o["refresh_token"] = data.get("refresh_token", o["refresh_token"])
        o["expires_at"] = time.time() + float(data.get("expires_in", 86399))
        if self.token_file:
            self.token_file.write_text(json.dumps(o, indent=2))
        log.info("SmartThings access token refreshed")

    def _request(self, method: str, path: str, **kw) -> requests.Response:
        if self._oauth and time.time() > float(self._oauth.get("expires_at", 0)) - 300:
            self._refresh()
        for attempt in (1, 2):
            r = requests.request(method, f"{API}{path}", timeout=10,
                                 headers={"Authorization": f"Bearer {self.token}"}, **kw)
            if r.status_code == 401 and attempt == 1 and self._oauth:
                self._refresh()
                continue
            r.raise_for_status()
            return r
        raise RuntimeError("unreachable")

    def set_muted(self, muted: bool) -> None:
        cmd = {"component": "main", "capability": "audioMute", "command": "mute" if muted else "unmute"}
        self._request("POST", f"/devices/{self.device_id}/commands", json={"commands": [cmd]})

    def is_muted(self) -> bool:
        r = self._request("GET", f"/devices/{self.device_id}/components/main/capabilities/audioMute/status")
        return r.json().get("mute", {}).get("value") == "muted"
