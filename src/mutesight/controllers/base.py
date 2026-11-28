from __future__ import annotations

import logging
from abc import ABC, abstractmethod

log = logging.getLogger(__name__)


class TVController(ABC):
    """Mutes/unmutes something. Implementations must be idempotent:
    set_muted(True) twice must not toggle the TV back on."""

    name = "controller"

    @abstractmethod
    def set_muted(self, muted: bool) -> None: ...

    def warm_up(self) -> None:
        """Open connections ahead of time so the first mute isn't slowed by a handshake."""

    def close(self) -> None:
        pass


class ToggleController(TVController):
    """For devices that only have a mute *toggle* (IR remotes, Samsung KEY_MUTE).

    We track the state ourselves. If it drifts (someone pressed mute on the
    real remote), call resync(actual_state) or restart with the TV unmuted.
    """

    def __init__(self, assume_muted: bool = False):
        self._muted = assume_muted

    @abstractmethod
    def toggle(self) -> None: ...

    def set_muted(self, muted: bool) -> None:
        if muted == self._muted:
            return
        self.toggle()
        self._muted = muted

    def resync(self, actual_muted: bool) -> None:
        self._muted = actual_muted


class DryRunController(TVController):
    name = "dryrun"

    def __init__(self):
        self.history: list[bool] = []

    def set_muted(self, muted: bool) -> None:
        self.history.append(muted)
        log.info("[dry-run] would %s", "MUTE" if muted else "UNMUTE")
