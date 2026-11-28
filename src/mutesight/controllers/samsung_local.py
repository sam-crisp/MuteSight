"""Samsung Tizen TVs (2016+) over the local network WebSocket remote API.

Fast (tens of ms) and needs no cloud account. The first connection pops up an
"Allow MuteSight?" prompt on the TV; the approval token is saved to token_file.

Tips:
  * Give the TV a DHCP reservation so its IP doesn't change.
  * TV Settings > General > External Device Manager > Device Connection Manager:
    make sure access notification / IP remote is allowed.
  * KEY_MUTE is a toggle; start MuteSight with the TV unmuted.
"""

from __future__ import annotations

import logging

from .base import ToggleController

log = logging.getLogger(__name__)


class SamsungLocalController(ToggleController):
    name = "samsung"

    def __init__(self, host: str, port: int = 8002, token_file: str = "samsung-token.txt",
                 name: str = "MuteSight", assume_muted: bool = False):
        super().__init__(assume_muted)
        if not host:
            raise ValueError("controller.samsung.host is required (the TV's IP address)")
        try:
            from samsungtvws import SamsungTVWS  # type: ignore
        except ImportError as e:
            raise ImportError('pip install "mutesight[samsung]"') from e
        self._cls = SamsungTVWS
        self._args = dict(host=host, port=int(port), token_file=token_file, name=name, timeout=5,
                          key_press_delay=0)  # default sleeps 1s after every key
        self.tv = None

    def _client(self):
        if self.tv is None:
            self.tv = self._cls(**self._args)
        return self.tv

    def warm_up(self) -> None:
        # TLS + WebSocket handshake (and the one-time "Allow?" prompt) happen here,
        # not on the first ad.
        self._client().open()

    def toggle(self) -> None:
        for attempt in (1, 2):
            try:
                self._client().send_key("KEY_MUTE")
                return
            except Exception as e:
                log.warning("Samsung send_key failed (attempt %d): %s", attempt, e)
                self.close()
        raise RuntimeError("Could not reach Samsung TV")

    def close(self) -> None:
        if self.tv is not None:
            try:
                self.tv.close()
            except Exception:
                pass
            self.tv = None
