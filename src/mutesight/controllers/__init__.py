from __future__ import annotations

from .base import DryRunController, ToggleController, TVController

__all__ = ["TVController", "ToggleController", "DryRunController", "build_controller"]


def build_controller(cfg: dict, override_type: str | None = None) -> TVController:
    c = cfg.get("controller", {})
    kind = (override_type or c.get("type") or "dryrun").lower()
    if kind == "dryrun":
        return DryRunController()
    if kind == "samsung":
        from .samsung_local import SamsungLocalController
        return SamsungLocalController(**c.get("samsung", {}))
    if kind == "smartthings":
        from .smartthings import SmartThingsController
        return SmartThingsController(**c.get("smartthings", {}))
    if kind == "broadlink":
        from .broadlink_ir import BroadlinkIRController
        return BroadlinkIRController(**c.get("broadlink", {}))
    raise ValueError(f"Unknown controller type: {kind}")
