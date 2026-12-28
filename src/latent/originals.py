"""Bounded local copies of originals, downloaded while the photographer waits for them."""

from __future__ import annotations

import hashlib
import os
import re
import shutil
import threading
import time
from collections import deque
from collections.abc import Callable, Iterator, Mapping, Sequence
from contextlib import suppress
from http.client import HTTPException
from pathlib import Path
from typing import Any

from .errors import CloudUnavailableError, ConfigurationError
from .storage import GIB, load_cache_budgets

CHUNK_SIZE = 4 * 1024 * 1024
FREE_SPACE_MARGIN = 2 * GIB
# Two connections for one file leave room for a preview beside it.
CONNECTIONS = 2
# Waits between attempts that bring no new bytes. A chunk continues where it stopped.
RETRY_WAITS = (1.0, 2.0, 4.0, 8.0, 15.0)
# Parts of 4 MiB arrive seconds apart on a slow drive, so a shorter window jumps up and down.
_SPEED_SECONDS = 15.0
_COPY_FOLDER = re.compile(r"^[0-9a-f]{32}$")


class _Crowded(Exception):
    """This connection gets nothing while the other one does. It saved `done` bytes of its chunk."""

    def __init__(self, done: int) -> None:
        self.done = done


class _Superseded(Exception):
    """Another photo is needed first; the partial copy stays and resumes later."""


class OriginalsCache:
    """Copies originals to this Mac, with the photo on screen first.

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
        self._changed = threading.Condition(self._lock)
        self._queue: list[dict[str, Any]] = []
        # Large originals that nobody asked for. They come after the selection.
        self._later: list[dict[str, Any]] = []
        self._wanted: set[str] = set()
        # A selection the user asked to keep at hand. Only the photo on screen goes before it.
        self._selection: list[dict[str, Any]] = []
        self._selection_queue: list[dict[str, Any]] = []
        self._transfer: _Transfer | None = None
        self._errors: dict[str, str] = {}
        self._worker: threading.Thread | None = None
        self._stopped = False

    def close(self) -> None:
        with self._changed:
            self._stopped = True
            self._queue, self._selection_queue, self._later = [], [], []
            worker = self._worker
            self._changed.notify_all()
        if worker is not None:
            worker.join(timeout=35)

    def request(
        self, records: Sequence[dict[str, Any]], later: Sequence[dict[str, Any]] = ()
    ) -> None:
        """Replace the work list. The first photo is the one on screen; no photo stops the work.

        The `later` originals also wait for the selection that the user chose to download.
        """
        with self._changed:
            self._check_running()
            self._wanted = {_key(record) for record in (*records, *later)}
            self._queue, self._later = self._missing(records), self._missing(later)
            self._start()

    def download(self, records: Sequence[dict[str, Any]]) -> None:
        """Replace the selection that is copied when nothing on screen needs the connection."""
        needed, budget = sum(int(record["size_bytes"]) for record in records), self._budget()
        if needed > budget:
            raise ValueError(
                f"These originals need {needed / GIB:.1f} GB, and Latent keeps at most "
                f"{budget / GIB:.1f} GB of originals on this Mac. Select fewer photos"
            )
        with self._changed:
            self._check_running()
            self._selection = list(records)
            self._selection_queue = self._missing(records)
            self._start()

    def selection(self) -> dict[str, Any]:
        """Progress of the selection, for one line in the app."""
        with self._lock:
            records, waiting = list(self._selection), list(self._selection_queue)
            head, transfer = self._head(), self._transfer
        waiting_keys = {_key(record) for record in waiting}
        states = [self.status(record) for record in records]
        own = transfer.progress() if transfer and transfer.key in waiting_keys else {}
        return {
            "total": len(records),
            "ready": sum(state["status"] == "ready" for state in states),
            "failed": sum(state["status"] == "failed" for state in states),
            "active": bool(waiting_keys),
            "bytes_done": sum(state["bytes_done"] for state in states),
            "bytes_total": sum(state["bytes_total"] for state in states),
            "error": next((state["error"] for state in states if state["error"]), None),
            "bytes_per_second": own.get("bytes_per_second"),
            "retrying": own.get("retrying", False),
            "waiting_for": "photo" if waiting and head and _key(head) not in waiting_keys else None,
        }

    def has_selection(self) -> bool:
        """Whether files that the user chose still have to arrive."""
        with self._lock:
            return bool(self._selection_queue)

    def local_path(self, record: dict[str, Any]) -> Path | None:
        """The finished copy, without starting one."""
        path = self._path(record)
        return path if self._is_complete(path, record) else None

    def status(self, record: dict[str, Any]) -> dict[str, Any]:
        key, path = _key(record), self._path(record)
        with self._lock:
            error = self._errors.get(key)
            transfer = self._transfer if self._transfer and self._transfer.key == key else None
            queued = any(
                _key(item) == key for item in self._queue + self._selection_queue + self._later
            )
            head = self._head()
            chosen = {_key(item) for item in self._selection_queue}
        result = {
            "asset_id": record["id"], "path": None, "error": None,
            "bytes_done": 0, "bytes_total": record["size_bytes"],
            "bytes_per_second": None, "retrying": False, "waiting_for": None,
        }
        if self._is_complete(path, record):
            return {**result, "status": "ready", "path": str(path),
                    "bytes_done": record["size_bytes"]}
        if error is not None:
            return {**result, "status": "failed", "error": error,
                    "bytes_done": _Partial(path, record["size_bytes"]).bytes_done()}
        if transfer is not None:
            return {**result, "status": "downloading", **transfer.progress()}
        result["bytes_done"] = _Partial(path, record["size_bytes"]).bytes_done()
        if queued and head is not None and _key(head) != key:
            result["waiting_for"] = "selection" if _key(head) in chosen else "photo"
        return {**result, "status": "queued" if queued else "missing"}

    def _check_running(self) -> None:
        if self._stopped:
            raise ConfigurationError("The library service is stopping")

    def _missing(self, records: Sequence[dict[str, Any]]) -> list[dict[str, Any]]:
        missing = []
        for record in records:
            path = self._path(record)
            self._errors.pop(_key(record), None)
            if self._is_complete(path, record):
                os.utime(path.parent)
            else:
                missing.append(record)
        return missing

    def _start(self) -> None:
        self._changed.notify_all()
        if self._head() is not None and self._worker is None:
            self._worker = threading.Thread(target=self._run, name="latent-originals", daemon=True)
            self._worker.start()

    def _head(self) -> dict[str, Any] | None:
        return next(iter(self._queue or self._selection_queue or self._later), None)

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
        speed = None
        while True:
            with self._lock:
                record = None if self._stopped else self._head()
                if record is None:
                    self._transfer = self._worker = None
                    return
                size = int(record["size_bytes"])
                transfer = self._transfer = _Transfer(
                    _key(record), size, _Partial(self._path(record), size).bytes_done(),
                    speed,
                )
            error = None
            try:
                self._copy(record, transfer)
            except _Superseded:
                continue
            except Exception as failure:  # The request reports it; the worker keeps serving others.
                error = str(failure) or type(failure).__name__
            finally:
                transfer.stop()
                speed = transfer.progress()["bytes_per_second"]
            with self._lock:
                key = transfer.key
                asked = key in self._wanted or any(_key(r) == key for r in self._selection)
                self._queue = [item for item in self._queue if _key(item) != key]
                self._selection_queue = [r for r in self._selection_queue if _key(r) != key]
                self._later = [item for item in self._later if _key(item) != key]
                if error is not None and asked:
                    self._errors[key] = error

    def _is_current(self, key: str) -> bool:
        head = None if self._stopped else self._head()
        return head is not None and _key(head) == key

    def _await(self, transfer: _Transfer, thread: threading.Thread) -> None:
        """Wait for a thread, but leave at once when another photo is needed first.

        A thread that waits for the network cannot be interrupted. It is left behind instead,
        and ends at its next piece without writing.
        """
        with self._changed:
            while thread.is_alive():
                if not self._is_current(transfer.key):
                    raise _Superseded
                self._changed.wait(0.05)
            if not self._is_current(transfer.key):
                raise _Superseded

    def _open(self, record: dict[str, Any], transfer: _Transfer) -> Any:
        """Opening asks the cloud about the file, which can also fail for a moment."""
        opened: list[Any] = []

        def open_source() -> None:
            waits = iter(RETRY_WAITS)
            while True:
                try:
                    opened.append(self.open_source(record))
                    return
                except Exception as error:
                    wait = next(waits, None) if is_temporary(error) else None
                    if wait is None or not transfer.pause(wait):
                        opened.append(error)
                        return

        self._await(transfer, _thread(open_source))
        if isinstance(opened[0], Exception):
            raise opened[0]
        return opened[0]

    def _copy(self, record: dict[str, Any], transfer: _Transfer) -> None:
        path, size = self._path(record), transfer.size
        source = self._open(record, transfer)
        if source.asset.size_bytes != size:
            raise ConfigurationError(
                "Original photo changed since indexing. Scan this source again"
            )
        path.parent.mkdir(parents=True, exist_ok=True)
        partial = _Partial(path, size)
        done = partial.bytes_done()
        self._make_room(size - done)
        partial.prepare()
        transfer.begin(done)
        missing = deque((index, 0) for index in partial.missing())
        failures: list[Exception] = []
        active, sharing = min(CONNECTIONS, len(missing)), threading.Lock()

        def copy_chunks() -> None:
            nonlocal active
            while not transfer.stopped and not failures:
                with sharing:
                    if not missing:
                        active -= 1
                        return
                    index, saved = missing.popleft()
                try:
                    _copy_chunk(source, partial, index, transfer, saved)
                except _Crowded as crowded:
                    # The drive allows fewer connections. Give the chunk back to the other one.
                    with sharing:
                        missing.appendleft((index, crowded.done))
                        if active > 1:
                            active -= 1
                            return
                except _Superseded:
                    return
                except Exception as error:
                    failures.append(error)
                    return

        threads = [_thread(copy_chunks) for _ in range(active)]
        for thread in threads:
            self._await(transfer, thread)
        if failures:
            raise failures[0]
        self._verify(source, partial)
        partial.finish()

    @staticmethod
    def _verify(source: Any, partial: _Partial) -> None:
        expected = getattr(source, "expected_hashes", source.asset.file_hashes)
        for name, algorithm in (("sha256", "sha256"), ("2", "sha1"), ("1", "md5")):
            if name not in expected:
                continue
            with partial.data.open("rb") as handle:
                digest = hashlib.file_digest(handle, algorithm).hexdigest()
            if digest != expected[name].lower():
                partial.discard()
                raise ConfigurationError("The downloaded original does not match the archive")
            return

    def _budget(self) -> int:
        if self.budget is not None:
            return self.budget
        return load_cache_budgets(self.state_dir)["originals"]

    def _make_room(self, needed: int) -> None:
        budget = self._budget()
        copies = []
        for folder in self.root.iterdir():
            if _COPY_FOLDER.fullmatch(folder.name) and folder.is_dir() and not folder.is_symlink():
                size = sum(_disk_size(entry) for entry in folder.iterdir() if entry.is_file())
                copies.append((folder.stat().st_mtime, size, folder))
        total = sum(size for _, size, _ in copies)
        with self._lock:
            # A finished selection is recent, so it needs no more protection than other copies.
            selection = self._selection if self._selection_queue else []
            wanted = self._wanted | {_key(record) for record in selection}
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


class _Transfer:
    """Live progress of one copy, shared by its connections."""

    def __init__(self, key: str, size: int, done: int = 0, speed: int | None = None) -> None:
        self.key = key
        self.size = size
        # The speed of the file before, until this one has a speed of its own.
        self._speed = speed
        self._lock = threading.Lock()
        self._done = done
        self._waiting = 0
        self._samples: deque[tuple[float, int]] = deque()
        self._stop = threading.Event()

    @property
    def stopped(self) -> bool:
        return self._stop.is_set()

    def stop(self) -> None:
        self._stop.set()

    def begin(self, done: int) -> None:
        with self._lock:
            self._done = done
            self._samples = deque([(time.monotonic(), done)])

    @property
    def done(self) -> int:
        with self._lock:
            return self._done

    def add(self, count: int) -> None:
        with self._lock:
            self._done += count
            now = time.monotonic()
            self._samples.append((now, self._done))
            while len(self._samples) > 2 and self._samples[1][0] < now - _SPEED_SECONDS:
                self._samples.popleft()

    def pause(self, seconds: float) -> bool:
        """Wait before another attempt. False means that the copy is no longer needed."""
        with self._lock:
            self._waiting += 1
        try:
            return not self._stop.wait(seconds)
        finally:
            with self._lock:
                self._waiting -= 1

    def progress(self) -> dict[str, Any]:
        with self._lock:
            speed = self._speed
            if len(self._samples) > 1:
                start, before = self._samples[0]
                elapsed = time.monotonic() - start
                if elapsed >= 0.5:
                    speed = round((self._done - before) / elapsed)
            return {"bytes_done": self._done, "bytes_per_second": speed,
                    "retrying": self._waiting > 0}


class _Partial:
    """An unfinished copy: the data, and one mark for each chunk that is safely on disk."""

    def __init__(self, path: Path, size: int) -> None:
        self.path = path
        self.size = size
        self.data = path.with_name(path.name + ".partial")
        self.marks = path.with_name(path.name + ".chunks")
        self.count = -(-size // CHUNK_SIZE)

    def length(self, index: int) -> int:
        return min(CHUNK_SIZE, self.size - index * CHUNK_SIZE)

    def _read_marks(self) -> bytes:
        try:
            existing = self.data.stat().st_size
        except FileNotFoundError:
            return b"0" * self.count
        try:
            marks = self.marks.read_bytes()
        except FileNotFoundError:
            # Before chunks had marks, a copy grew from the start.
            whole = min(existing // CHUNK_SIZE, self.count)
            return b"1" * whole + b"0" * (self.count - whole)
        return marks if len(marks) == self.count else b"0" * self.count

    def missing(self) -> list[int]:
        return [index for index, mark in enumerate(self._read_marks()) if mark != ord("1")]

    def bytes_done(self) -> int:
        return self.size - sum(self.length(index) for index in self.missing())

    def prepare(self) -> None:
        # The marks come first: a full-size data file without them would look finished.
        self.marks.write_bytes(self._read_marks())
        with self.data.open("ab") as handle:
            handle.truncate(self.size)

    def finish_chunk(self, index: int, descriptor: int) -> None:
        os.fsync(descriptor)
        with self.marks.open("r+b") as handle:
            handle.seek(index)
            handle.write(b"1")

    def finish(self) -> None:
        self.data.replace(self.path)
        self.path.chmod(0o444)
        self.marks.unlink(missing_ok=True)

    def discard(self) -> None:
        self.data.unlink(missing_ok=True)
        self.marks.unlink(missing_ok=True)


def _copy_chunk(
    source: Any, partial: _Partial, index: int, transfer: _Transfer, done: int = 0,
) -> None:
    """Copy the rest of one chunk, of which `done` bytes are saved."""
    start, length = index * CHUNK_SIZE, partial.length(index)
    waits, total = iter(RETRY_WAITS), transfer.done
    descriptor = os.open(partial.data, os.O_WRONLY)
    try:
        while done < length:
            before = done
            try:
                for data in _pieces(source, start + done, length - done):
                    if transfer.stopped:
                        raise _Superseded
                    if len(data) > length - done:
                        raise ConfigurationError("The original did not download correctly")
                    _write(descriptor, data, start + done)
                    done += len(data)
                    transfer.add(len(data))
                if done < length:
                    raise CloudUnavailableError(
                        "The original did not download completely. Try again"
                    )
            except Exception as error:
                if not is_temporary(error):
                    raise
                if done > before:
                    waits, total = iter(RETRY_WAITS), transfer.done
                wait = next(waits, None)
                if wait is None and transfer.done > total:
                    raise _Crowded(done) from error
                if wait is None:
                    raise ConfigurationError(
                        f"The download stopped: {error}. The part on this Mac is kept"
                    ) from error
                if not transfer.pause(wait):
                    raise _Superseded from None
        partial.finish_chunk(index, descriptor)
    finally:
        os.close(descriptor)


def _write(descriptor: int, data: bytes, offset: int) -> None:
    try:
        written = os.pwrite(descriptor, data, offset)
    except OSError as error:
        raise ConfigurationError(f"This Mac could not save the original: {error}") from error
    if written != len(data):
        raise ConfigurationError("This Mac could not save the original completely")


def _pieces(source: Any, start: int, length: int) -> Iterator[bytes]:
    if hasattr(source, "stream_range"):
        yield from source.stream_range(start, length)
    else:
        yield source.read_range(start, length)


def is_temporary(error: Exception) -> bool:
    if isinstance(error, FileNotFoundError | PermissionError):
        return False
    return isinstance(error, CloudUnavailableError | OSError | HTTPException)


def _thread(target: Callable[[], None]) -> threading.Thread:
    thread = threading.Thread(target=target, name="latent-original-copy", daemon=True)
    thread.start()
    return thread


def _disk_size(path: Path) -> int:
    """What a file takes on disk. A partial copy has its full length from the start."""
    with suppress(FileNotFoundError):
        info = path.stat()
        return min(info.st_size, info.st_blocks * 512)
    return 0


def _key(record: Mapping[str, Any]) -> str:
    identity = "\0".join(str(record[name]) for name in ("provider", "remote_path", "fingerprint"))
    return hashlib.sha256(identity.encode()).hexdigest()[:32]
