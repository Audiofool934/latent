"""Large previews fetched when a photo is viewed, for photos that only have a contact image."""

from __future__ import annotations

import threading
import time
from collections.abc import Callable, Sequence
from pathlib import Path
from typing import Any

from .errors import ConfigurationError
from .originals import is_temporary
from .preview import PreviewPipeline
from .storage import CacheManager, StateStore

# The photo on screen can start while an older request still waits for the cloud.
WORKERS = 2
# A busy cloud drive refuses a request now and then. The viewer sees an error only after these.
RETRY_WAITS = (2.0, 6.0)


class _Superseded(Exception):
    """The viewer moved on before this preview finished."""


class PreviewFetcher:
    """Fetches the preview on screen first, then its neighbors, and never a whole RAW file."""

    def __init__(self, state_dir: Path, open_source: Callable[[dict[str, Any]], Any]) -> None:
        self.state_dir = state_dir
        self.open_source = open_source
        self._changed = threading.Condition()
        self._wanted: list[dict[str, Any]] = []
        self._active: set[int] = set()
        self._errors: dict[int, str] = {}
        self._failures: dict[int, tuple[int, float]] = {}  # Failed attempts, and when to retry.
        self._workers: list[threading.Thread] = []
        self._stopped = False

    def close(self) -> None:
        with self._changed:
            self._stopped = True
            self._wanted = []
            workers = list(self._workers)
            self._changed.notify_all()
        for worker in workers:
            worker.join(timeout=5)

    def request(self, records: Sequence[dict[str, Any]]) -> None:
        """Replace the work list. The first photo is the one on screen."""
        ready = [record for record in records if record["preview_path"]]
        if ready:
            with StateStore(self.state_dir) as store:
                cache = CacheManager(store)
                for record in ready:
                    # A viewed preview is recent, so other previews leave the cache first.
                    if cache.get(record["id"], "preview", record["fingerprint"]) is None:
                        record["preview_path"] = None
        with self._changed:
            if self._stopped:
                raise ConfigurationError("The library service is stopping")
            self._wanted = [record for record in records if not record["preview_path"]]
            for record in records:
                self._errors.pop(record["id"], None)
            wanted = {record["id"] for record in self._wanted}
            self._failures = {key: v for key, v in self._failures.items() if key in wanted}
            while len(self._workers) < min(WORKERS, len(self._wanted)):
                worker = threading.Thread(target=self._run, name="latent-previews", daemon=True)
                self._workers.append(worker)
                worker.start()
            self._changed.notify_all()

    def status(self, record: dict[str, Any]) -> dict[str, Any]:
        """What to show for one photo, whose record was just read from the catalog."""
        if record["preview_path"]:
            return {"status": "ready", "error": None}
        with self._changed:
            if error := self._errors.get(record["id"]):
                return {"status": "failed", "error": error}
            waiting = any(item["id"] == record["id"] for item in self._wanted)
        return {"status": "loading" if waiting else "missing", "error": None}

    def _next(self) -> dict[str, Any] | None:
        now = time.monotonic()
        return next((
            item for item in self._wanted
            if item["id"] not in self._active
            and self._failures.get(item["id"], (0, 0.0))[1] <= now
        ), None)

    def _until_retry(self) -> float | None:
        times = [when for key, (_, when) in self._failures.items() if key not in self._active]
        return max(0.0, min(times) - time.monotonic()) if times else None

    def _retries(self, identifier: int, failure: Exception) -> bool:
        attempts = self._failures.get(identifier, (0, 0.0))[0]
        if attempts >= len(RETRY_WAITS) or not is_temporary(failure):
            return False
        self._failures[identifier] = (attempts + 1, time.monotonic() + RETRY_WAITS[attempts])
        return True

    def _run(self) -> None:
        while True:
            with self._changed:
                while (record := self._next()) is None:
                    if self._stopped:
                        return
                    self._changed.wait(self._until_retry())
                identifier = record["id"]
                self._active.add(identifier)
            error: Exception | None = None
            finished = True
            try:
                self._fetch(record)
            except _Superseded:
                finished = False
            except Exception as failure:  # Reported for this photo; the others still load.
                error = failure
            with self._changed:
                self._active.discard(identifier)
                wanted = any(item["id"] == identifier for item in self._wanted)
                if error is not None and wanted and self._retries(identifier, error):
                    finished = False
                if finished:
                    if error is not None and wanted:
                        self._errors[identifier] = str(error) or type(error).__name__
                    self._failures.pop(identifier, None)
                    self._wanted = [i for i in self._wanted if i["id"] != identifier]
                self._changed.notify_all()

    def _fetch(self, record: dict[str, Any]) -> None:
        def checkpoint() -> None:
            with self._changed:
                if not any(item["id"] == record["id"] for item in self._wanted):
                    raise _Superseded

        checkpoint()
        source = self.open_source(record)
        checkpoint()
        with StateStore(self.state_dir) as store:
            pipeline = PreviewPipeline(store, CacheManager(store))
            pipeline.restore_preview(
                record["id"], record["fingerprint"], source, checkpoint=checkpoint
            )
