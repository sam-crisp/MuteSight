from __future__ import annotations

from abc import ABC, abstractmethod

import numpy as np

from ..types import Vote


class Detector(ABC):
    """Looks at a rectified screen image and optionally votes.

    expensive=True detectors (network calls, big models) are only consulted
    when the cheap ones are not decisive, if the engine is configured that way.
    """

    name: str = "detector"
    expensive: bool = False

    @abstractmethod
    def analyze(self, screen: np.ndarray, now: float) -> Vote | None: ...

    def close(self) -> None:
        pass
