"""Saved develop settings."""

from __future__ import annotations

import math
from collections.abc import Mapping
from typing import Any

# Version 2 added the crop. A recipe without one stays version 1, so an older Latent can use it.
RECIPE_VERSION = 2
_PERCENT = (-100.0, 100.0)
# Settings that do nothing at zero. A saved recipe leaves them out.
_ADJUSTMENTS = {
    "exposure": (-5.0, 5.0),
    "contrast": _PERCENT,
    "highlights": _PERCENT,
    "shadows": _PERCENT,
    "whites": _PERCENT,
    "blacks": _PERCENT,
    "vibrance": _PERCENT,
    "saturation": _PERCENT,
}
# Settings whose starting value comes from the photo, so zero is a real choice.
_OVERRIDES = {
    "temperature": (2000.0, 25000.0),
    "tint": (-150.0, 150.0),
    "sharpness": (0.0, 100.0),
    "noise": (0.0, 100.0),
}
_LIMITS = {**_ADJUSTMENTS, **_OVERRIDES}
# Shares of the upright photo, with the center measured from its top left, and degrees clockwise.
_CROP_LIMITS = {
    "x": (0.0, 1.0),
    "y": (0.0, 1.0),
    "width": (0.01, 1.0),
    "height": (0.01, 1.0),
    "angle": (-45.0, 45.0),
}


def develop_recipe(value: object) -> dict[str, Any]:
    """Check develop settings and return them without the ones that change nothing."""
    if not isinstance(value, Mapping):
        raise ValueError("develop settings must be an object")
    version = value.get("version")
    if type(version) is not int or not 1 <= version <= RECIPE_VERSION:
        raise ValueError("these develop settings need a newer version of Latent")
    known = _LIMITS.keys() | {"version"} | ({"crop"} if version >= 2 else set())
    if unknown := sorted(set(value) - known):
        raise ValueError(f"unknown develop setting: {unknown[0]}")
    recipe: dict[str, Any] = {"version": 1}
    for name, limits in _LIMITS.items():
        if value.get(name) is None:
            continue
        number = _number(value[name], name, limits)
        if number != 0 or name in _OVERRIDES:
            recipe[name] = number
    if ("temperature" in recipe) != ("tint" in recipe):
        raise ValueError("temperature and tint must be saved together")
    if value.get("crop") is not None and (crop := _crop(value["crop"])) is not None:
        recipe.update(version=2, crop=crop)
    return recipe


def _crop(value: object) -> dict[str, float] | None:
    """Check a crop. One that keeps the whole photo is no crop."""
    if not isinstance(value, Mapping) or set(value) != _CROP_LIMITS.keys():
        raise ValueError("crop must have x, y, width, height, and angle")
    crop = {
        name: _number(value[name], f"crop {name}", limits)
        for name, limits in _CROP_LIMITS.items()
    }
    if crop["width"] == crop["height"] == 1 and crop["angle"] == 0:
        return None
    return crop


def _number(value: object, name: str, limits: tuple[float, float]) -> float:
    minimum, maximum = limits
    if type(value) not in (int, float) or not math.isfinite(value):
        raise ValueError(f"{name} must be a number")
    if not minimum <= value <= maximum:
        raise ValueError(f"{name} must be from {minimum:g} to {maximum:g}")
    return float(value)


def changes_photo(recipe: Mapping[str, Any]) -> bool:
    return len(recipe) > 1
