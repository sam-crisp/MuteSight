"""Any TV or soundbar with an IR remote, via a Broadlink RM-series IR blaster.

Experimental. Learn your remote's MUTE button once (e.g. with the
`broadlink_cli --learn` tool from python-broadlink) and paste the hex code
into controller.broadlink.mute_code_hex.
"""

from __future__ import annotations

from .base import ToggleController


class BroadlinkIRController(ToggleController):
    name = "broadlink"

    def __init__(self, host: str, mute_code_hex: str, assume_muted: bool = False):
        super().__init__(assume_muted)
        if not host or not mute_code_hex:
            raise ValueError("controller.broadlink.host and mute_code_hex are required")
        try:
            import broadlink  # type: ignore
        except ImportError as e:
            raise ImportError('pip install "mutesight[broadlink]"') from e
        self.dev = broadlink.hello(host)
        self.dev.auth()
        self.code = bytes.fromhex(mute_code_hex.replace(" ", ""))

    def toggle(self) -> None:
        self.dev.send_data(self.code)
