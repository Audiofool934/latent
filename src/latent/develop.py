"""Saved develop settings and the bounded local copies of originals they are applied to."""

from __future__ import annotations

import hashlib
import math
import os
import re
import shutil
import threading
from collections.abc import Callable, Mapping, Sequence
from contextlib import suppress
from pathlib import Path
from typing import Any

from .errors import ConfigurationError
from .storage import GIB, load_cache_budgets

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

CHUNK_SIZE = 4 * 1024 * 1024
FREE_SPACE_MARGIN = 2 * GIB
_COPY_FOLDER = re.compile(r"^[0-9a-f]{32}$")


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


class _Superseded(Exception):
    """Another photo is needed first; the partial copy stays and resumes later."""


class OriginalsCache:
    """Copies the originals being developed to this Mac, with the current photo first.

    Every copy can be made again, so the oldest ones are removed to stay within the budget.
    The archive is only read.
    """

    def __init__(
        self, state_dir: Path, open_source: Callable[[dict[str, Any]], Any],
        *, budget: int | None = None,
    ) -> None:
        self.state_dir = state_dir
        self.root = state_dir / "originals"
        self.open_source = open_source
        self.budget = budget
        self._lock = threading.Lock()
        self._queue: list[dict[str, Any]] = []
        self._wanted: set[str] = set()
        self._active: str | None = None
        self._errors: dict[str, str] = {}
        self._worker: threading.Thread | None = None
        self._stopped = False

    def close(self) -> None:
        with self._lock:
            self._stopped = True
            self._queue = []
            worker = self._worker
        if worker is not None:
            worker.join(timeout=35)

    def request(self, records: Sequence[dict[str, Any]]) -> None:
        """Replace the work list. The first photo is the one on screen."""
        with self._lock:
            if self._stopped:
                raise ConfigurationError("The library service is stopping")
            self._wanted = {_key(record) for record in records}
            self._queue = []
            for record in records:
                key, path = _key(record), self._path(record)
                self._errors.pop(key, None)
                if self._is_complete(path, record):
                    os.utime(path.parent)
                else:
                    self._queue.append(record)
            if self._queue and self._worker is None:
                self._worker = threading.Thread(
                    target=self._run, name="latent-originals", daemon=True
                )
                self._worker.start()

    def status(self, record: dict[str, Any]) -> dict[str, Any]:
        key, path = _key(record), self._path(record)
        with self._lock:
            error = self._errors.get(key)
            active = self._active == key
            queued = any(_key(item) == key for item in self._queue)
        result = {
            "asset_id": record["id"], "path": None, "error": None,
            "bytes_done": 0, "bytes_total": record["size_bytes"],
        }
        if self._is_complete(path, record):
            return {**result, "status": "ready", "path": str(path),
                    "bytes_done": record["size_bytes"]}
        with suppress(FileNotFoundError):
            result["bytes_done"] = _partial(path).stat().st_size
        if error is not None:
            return {**result, "status": "failed", "error": error}
        return {**result, "status": "downloading" if active else "queued" if queued else "missing"}

    def _path(self, record: dict[str, Any]) -> Path:
        name = str(record["name"])
        if name in {"", ".", ".."} or Path(name).name != name:
            raise ValueError("This photo has an unsupported file name")
        return self.root / _key(record) / name

    @staticmethod
    def _is_complete(path: Path, record: dict[str, Any]) -> bool:
        try:
            return path.stat().st_size == record["size_bytes"]
        except FileNotFoundError:
            return False

    def _run(self) -> None:
        while True:
            with self._lock:
                if self._stopped or not self._queue:
                    self._active = self._worker = None
                    return
                record = self._queue[0]
                key = self._active = _key(record)
            error = None
            try:
                self._copy(record, key)
            except _Superseded:
                continue
            except Exception as failure:  # The request reports it; the worker keeps serving others.
                error = str(failure) or type(failure).__name__
            with self._lock:
                self._queue = [item for item in self._queue if _key(item) != key]
                if error is not None and key in self._wanted:
                    self._errors[key] = error

    def _checkpoint(self, key: str) -> None:
        with self._lock:
            if self._stopped or not self._queue or _key(self._queue[0]) != key:
                raise _Superseded

    def _copy(self, record: dict[str, Any], key: str) -> None:
        path = self._path(record)
        partial = _partial(path)
        size = int(record["size_bytes"])
        source = self.open_source(record)
        if source.asset.size_bytes != size:
            raise ConfigurationError(
                "Original photo changed since indexing. Scan this source again"
            )
        path.parent.mkdir(parents=True, exist_ok=True)
        existing = partial.stat().st_size if partial.exists() else 0
        self._make_room(size - existing)
        with partial.open("r+b" if existing else "wb") as output:
            offset = min(existing, size) // CHUNK_SIZE * CHUNK_SIZE
            output.truncate(offset)
            output.seek(offset)
            while offset < size:
                self._checkpoint(key)
                data = source.read_range(offset, CHUNK_SIZE)
                if len(data) != min(CHUNK_SIZE, size - offset):
                    raise ConfigurationError("The original did not download completely. Try again")
                output.write(data)
                output.flush()
                offset += len(data)
            os.fsync(output.fileno())
        expected = getattr(source, "expected_hashes", source.asset.file_hashes)
        for name, algorithm in (("sha256", "sha256"), ("2", "sha1"), ("1", "md5")):
            if name not in expected:
                continue
            with partial.open("rb") as handle:
                digest = hashlib.file_digest(handle, algorithm).hexdigest()
            if digest != expected[name].lower():
                partial.unlink()
                raise ConfigurationError("The downloaded original does not match the archive")
            break
        partial.replace(path)
        path.chmod(0o444)

    def _make_room(self, needed: int) -> None:
        budget = self.budget
        if budget is None:
            budget = load_cache_budgets(self.state_dir)["originals"]
        copies = []
        for folder in self.root.iterdir():
            if _COPY_FOLDER.fullmatch(folder.name) and folder.is_dir() and not folder.is_symlink():
                size = sum(entry.stat().st_size for entry in folder.iterdir() if entry.is_file())
                copies.append((folder.stat().st_mtime, size, folder))
        total = sum(size for _, size, _ in copies)
        with self._lock:
            wanted = set(self._wanted)
        for _, size, folder in sorted(copies, key=lambda copy: copy[0]):
            if (total + needed <= budget
                    and shutil.disk_usage(self.root).free >= needed + FREE_SPACE_MARGIN):
                break
            if folder.name in wanted:
                continue
            shutil.rmtree(folder)
            total -= size
        if shutil.disk_usage(self.root).free < needed + FREE_SPACE_MARGIN:
            raise ConfigurationError(
                "This Mac needs more free space to open the original. "
                f"Latent keeps {FREE_SPACE_MARGIN // GIB} GB free"
            )


def _key(record: Mapping[str, Any]) -> str:
    identity = "\0".join(str(record[name]) for name in ("provider", "remote_path", "fingerprint"))
    return hashlib.sha256(identity.encode()).hexdigest()[:32]


def _partial(path: Path) -> Path:
    return path.with_name(path.name + ".partial")
