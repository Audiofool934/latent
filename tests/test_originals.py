from __future__ import annotations

import hashlib
import os
import threading
import time
from pathlib import Path
from types import SimpleNamespace

import pytest
from cloud_drive import FakeCloudDrive
from waiting import wait_until

from latent.errors import CloudUnavailableError, ConfigurationError
from latent.originals import CHUNK_SIZE, OriginalsCache
from latent.provider import STREAM_PIECE, CloudDriveCatalog, CloudDriveRangeSource
from latent.storage import GIB


def record(identifier: int, data: bytes) -> dict:
    return {
        "id": identifier, "provider": "test", "remote_path": f"/archive/{identifier}.ARW",
        "fingerprint": f"fingerprint-{identifier}", "name": f"{identifier}.ARW",
        "size_bytes": len(data),
    }


class Source:
    def __init__(self, data: bytes, hashes: dict[str, str] | None = None) -> None:
        self.data = data
        self.asset = SimpleNamespace(size_bytes=len(data), file_hashes=hashes or {})
        self.offsets: list[int] = []
        self.before_read = lambda offset: None

    def read_range(self, start: int, length: int) -> bytes:
        self.before_read(start)
        self.offsets.append(start)
        return self.data[start : start + length]


@pytest.fixture
def cache(tmp_path: Path):
    sources: dict[int, Source] = {}
    cache = OriginalsCache(tmp_path, lambda item: sources[item["id"]], budget=10 * CHUNK_SIZE)
    yield cache, sources
    cache.close()


def test_originals_are_copied_verified_and_reported(cache) -> None:
    originals, sources = cache
    data = os.urandom(CHUNK_SIZE + 5)
    sources[1] = Source(data, {"2": hashlib.sha1(data).hexdigest().upper()})
    sources[2] = Source(data, {"2": "0" * 40})
    items = [record(1, data), record(2, data)]
    assert originals.status(items[0])["status"] == "missing"
    originals.request(items)
    wait_until(lambda: originals.status(items[1])["status"] == "failed")
    ready = originals.status(items[0])
    assert ready["status"] == "ready" and ready["bytes_done"] == len(data)
    copy = Path(ready["path"])
    assert copy.name == "1.ARW" and copy.read_bytes() == data
    assert copy.stat().st_mode & 0o222 == 0
    failed = originals.status(items[1])
    assert "does not match" in failed["error"] and failed["path"] is None
    assert failed["bytes_done"] == 0


def test_the_photo_on_screen_goes_first_and_a_partial_copy_resumes(cache) -> None:
    originals, sources = cache
    slow, urgent = os.urandom(3 * CHUNK_SIZE), os.urandom(10)
    sources[1], sources[2] = Source(slow), Source(urgent)
    first, second = record(1, slow), record(2, urgent)
    started, proceed = threading.Event(), threading.Event()

    def hold(offset: int) -> None:
        if offset == CHUNK_SIZE:
            started.set()
            assert proceed.wait(5)

    sources[1].before_read = hold
    originals.request([first])
    assert started.wait(5)
    assert originals.status(first)["status"] == "downloading"
    originals.request([second, first])
    proceed.set()
    wait_until(lambda: originals.status(second)["status"] == "ready")
    wait_until(lambda: originals.status(first)["status"] == "ready")
    # Chunks that were finished before the switch are not read again.
    assert sources[1].offsets.count(0) == 1
    assert Path(originals.status(first)["path"]).read_bytes() == slow


def test_old_copies_leave_first_and_wanted_ones_stay(cache) -> None:
    originals, sources = cache
    items = []
    for identifier in (1, 2, 3):
        data = os.urandom(4 * CHUNK_SIZE)
        sources[identifier] = Source(data)
        items.append(record(identifier, data))
        if identifier < 3:
            originals.request([items[-1]])
            wait_until(lambda: originals.status(items[-1])["status"] == "ready")
            folder = Path(originals.status(items[-1])["path"]).parent
            os.utime(folder, (identifier, identifier))
    unrelated = originals.root / "notes"
    unrelated.mkdir()
    # The oldest copy is still wanted, so the next oldest one makes room.
    originals.request([items[2], items[0]])
    wait_until(lambda: originals.status(items[2])["status"] == "ready")
    assert [originals.status(item)["status"] for item in items] == ["ready", "missing", "ready"]
    assert unrelated.is_dir()


def test_a_full_disk_is_explained_before_anything_is_written(cache, monkeypatch) -> None:
    originals, sources = cache
    sources[1] = Source(b"raw")
    monkeypatch.setattr(
        "latent.originals.shutil.disk_usage", lambda _path: SimpleNamespace(free=1024)
    )
    item = record(1, b"raw")
    originals.request([item])
    wait_until(lambda: originals.status(item)["status"] == "failed")
    assert "free space" in originals.status(item)["error"]
    assert not sources[1].offsets


def test_a_changed_original_is_not_used(cache) -> None:
    originals, sources = cache
    sources[1] = Source(b"longer than indexed")
    item = record(1, b"raw")
    originals.request([item])
    wait_until(lambda: originals.status(item)["status"] == "failed")
    assert "changed since indexing" in originals.status(item)["error"]
    originals.close()
    with pytest.raises(ConfigurationError, match="stopping"):
        originals.request([item])


@pytest.fixture
def cloud(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    """A cloud drive with one three-chunk RAW, its record, and a cache that reads from it."""
    monkeypatch.setattr("latent.provider._load_device_token", lambda _path: "token")
    monkeypatch.setattr("latent.provider._BUSY_WAITS", (0.02, 0.02, 0.02))
    monkeypatch.setattr("latent.originals.RETRY_WAITS", (0.02, 0.02, 0.02))
    data = os.urandom(3 * CHUNK_SIZE - 7)
    item = record(1, data)
    path = item["remote_path"]
    with FakeCloudDrive({path: data}, hashes={path: {2: hashlib.sha1(data).hexdigest()}}) as drive:
        cache = OriginalsCache(
            tmp_path, lambda r: CloudDriveRangeSource(r["remote_path"], endpoint=drive.endpoint)
        )
        yield drive, cache, item, data
        cache.close()


def finished(cache: OriginalsCache, item: dict) -> bytes:
    wait_until(lambda: cache.status(item)["status"] in {"ready", "failed"}, timeout=10)
    status = cache.status(item)
    assert status["status"] == "ready", status
    return Path(status["path"]).read_bytes()


def test_a_cloud_original_uses_one_link_for_parallel_chunks(cloud) -> None:
    drive, cache, item, data = cloud
    drive.speed = 20 * CHUNK_SIZE
    cache.request([item])
    assert finished(cache, item) == data
    assert drive.links == 1 and drive.peak_connections == 2
    assert drive.sent == len(data)
    assert [entry.name for entry in cache.local_path(item).parent.iterdir()] == ["1.ARW"]


def test_a_broken_connection_continues_at_the_next_byte(cloud) -> None:
    drive, cache, item, data = cloud
    drive.drop_after = {0: 100_000, CHUNK_SIZE: 65_536}
    cache.request([item])
    assert finished(cache, item) == data
    assert drive.sent == len(data)


def test_an_expired_link_is_renewed_during_a_download(cloud) -> None:
    drive, cache, item, data = cloud
    # Links die once, after the first range arrived.
    drive.drop_after = {0: 65_536}
    original = drive._serve

    def serve(handler) -> None:
        original(handler)
        drive._serve = original
        drive.expire_links()

    drive._serve = serve
    cache.request([item])
    assert finished(cache, item) == data
    assert drive.links == 2


def test_a_drive_with_one_connection_finishes_a_slow_download(cloud) -> None:
    drive, cache, item, data = cloud
    drive.connection_limit = 1
    # Each chunk takes longer than all attempts of the connection that is refused.
    drive.speed = 5 * 1024 * 1024
    cache.request([item])
    assert finished(cache, item) == data
    assert drive.peak_connections == 1


@pytest.fixture
def source(monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setattr("latent.provider._load_device_token", lambda _: "token")
    monkeypatch.setattr("latent.provider._BUSY_WAITS", (0.05, 0.05))
    data = os.urandom(3 * STREAM_PIECE)
    with FakeCloudDrive({"/1.ARW": data}) as drive:
        yield drive, CloudDriveRangeSource("/1.ARW", endpoint=drive.endpoint), data


def test_a_new_link_is_kept_while_the_drive_is_busy(source) -> None:
    drive, source, data = source
    drive.connection_limit = 0
    for start in (0, 4):
        with pytest.raises(CloudUnavailableError):
            source.read_range(start, 4)
    assert drive.links == 2
    drive.connection_limit = 1
    drive.speed = STREAM_PIECE
    pieces = source.stream_range(0, len(data))
    first = next(pieces)
    with pytest.raises(CloudUnavailableError):
        source.read_range(4, 4)
    drive.speed = None
    assert first + b"".join(pieces) == data
    assert drive.links == 2


def test_links_that_expire_soon_after_each_other_are_renewed(source) -> None:
    drive, source, data = source
    for links in (1, 2, 3):
        assert source.read_range(0, 8) == data[:8]
        assert drive.links == links
        drive.expire_links()


def test_a_resumed_copy_reports_its_saved_part_before_the_link_arrives(cache) -> None:
    originals, sources = cache
    data = os.urandom(2 * CHUNK_SIZE)
    item, opening, proceed = record(1, data), threading.Event(), threading.Event()
    sources[1] = Source(data)
    folder = originals._path(item)
    folder.parent.mkdir(parents=True)
    folder.with_name("1.ARW.partial").write_bytes(data[:CHUNK_SIZE])
    open_source = originals.open_source

    def wait_for_cloud(item: dict) -> Source:
        opening.set()
        proceed.wait(5)
        return open_source(item)

    originals.open_source = wait_for_cloud
    originals.request([item])
    assert opening.wait(5)
    assert originals.status(item)["status"] == "downloading"
    assert originals.status(item)["bytes_done"] == CHUNK_SIZE
    proceed.set()
    assert finished(originals, item) == data


def test_a_cloud_folder_error_is_one_readable_line(source) -> None:
    drive, _, _ = source
    drive.offline = True
    catalog = CloudDriveCatalog(endpoint=drive.endpoint)
    with pytest.raises(CloudUnavailableError) as error:
        catalog.list_directory("/")
    assert str(error.value) == "CloudDrive is not answering. Check its connection"


def test_an_offline_cloud_is_reported_and_the_finished_part_is_kept(cloud) -> None:
    drive, cache, item, data = cloud
    drive.offline = True
    cache.request([item])
    wait_until(lambda: cache.status(item)["status"] == "failed")
    assert "CloudDrive is not answering" in cache.status(item)["error"]
    drive.offline = False
    cache.request([item])
    assert finished(cache, item) == data


def test_a_restart_resumes_from_finished_chunks(cloud, tmp_path: Path) -> None:
    drive, cache, item, data = cloud
    drive.speed = 4 * CHUNK_SIZE
    cache.request([item])
    wait_until(lambda: cache.status(item)["bytes_done"] > 2 * CHUNK_SIZE)
    cache.close()
    kept = cache.status(item)["bytes_done"]
    assert kept and kept % CHUNK_SIZE == 0
    drive.speed, drive.ranges = None, []
    again = OriginalsCache(tmp_path, cache.open_source)
    again.request([item])
    assert finished(again, item) == data
    assert sum(length for _, _, length in drive.ranges) == len(data) - kept
    again.close()


def test_an_older_partial_copy_without_marks_is_used(cloud) -> None:
    drive, cache, item, data = cloud
    folder = cache._path(item).parent
    folder.mkdir(parents=True)
    (folder / "1.ARW.partial").write_bytes(data[: CHUNK_SIZE + 9])
    cache.request([item])
    assert finished(cache, item) == data
    assert min(start for _, start, _ in drive.ranges) == CHUNK_SIZE


def test_a_waiting_download_gives_way_at_once(cloud) -> None:
    drive, cache, item, _ = cloud
    drive.link_wait = 1.5
    urgent = record(2, b"raw")
    drive.files[urgent["remote_path"]] = b"raw"
    cache.request([item])
    wait_until(lambda: cache.status(item)["status"] == "downloading")
    time.sleep(0.1)
    drive.link_wait = 0
    started = time.monotonic()
    cache.request([urgent])
    assert finished(cache, urgent) == b"raw"
    assert time.monotonic() - started < 1
    # No photo needs a copy any more.
    cache.request([])
    wait_until(lambda: cache._worker is None)
    assert cache.status(item)["status"] == "missing"


def test_progress_reports_speed(cloud) -> None:
    drive, cache, item, _ = cloud
    drive.speed = 1.5 * CHUNK_SIZE
    cache.request([item])
    wait_until(lambda: cache.status(item)["bytes_per_second"] is not None)
    speed = cache.status(item)["bytes_per_second"]
    assert CHUNK_SIZE < speed < 4.5 * CHUNK_SIZE  # Two connections share the work.


def test_the_next_file_shows_the_speed_of_the_one_before(cloud) -> None:
    drive, cache, item, data = cloud
    after = {**item, "id": 2, "name": "after.ARW", "remote_path": "/archive/after.ARW",
             "fingerprint": "after"}
    drive.files["/archive/after.ARW"] = data
    drive.speed = 1.5 * CHUNK_SIZE
    drive.link_wait = 0.6
    cache.download([item, after])
    wait_until(lambda: cache.status(after)["status"] == "downloading")
    state, selection = cache.status(after), cache.selection()
    assert state["bytes_done"] == 0 and state["bytes_per_second"] > 0
    assert selection["bytes_per_second"] == state["bytes_per_second"]


def test_a_selection_waits_for_the_photo_on_screen(cache) -> None:
    originals, sources = cache
    items = []
    for identifier in (1, 2, 3):
        data = os.urandom(CHUNK_SIZE)
        sources[identifier] = Source(data)
        items.append(record(identifier, data))
    order: list[int] = []
    started, proceed = threading.Event(), threading.Event()

    def note(identifier: int):
        def before_read(_offset: int) -> None:
            order.append(identifier)
            if identifier == 1:
                started.set()
                proceed.wait(5)
        return before_read

    for identifier, source in sources.items():
        source.before_read = note(identifier)
    originals.download(items[:2])
    assert started.wait(5)
    originals.request([items[2]])
    wait_until(lambda: originals.status(items[2])["status"] == "ready")
    proceed.set()
    wait_until(lambda: not originals.selection()["active"])
    summary = originals.selection()
    assert (summary["total"], summary["ready"], summary["failed"]) == (2, 2, 0)
    assert summary["bytes_done"] == summary["bytes_total"] == 2 * CHUNK_SIZE
    assert order.index(3) < order.index(2)


def test_a_selection_larger_than_the_budget_is_refused(cache) -> None:
    originals, _ = cache
    with pytest.raises(ValueError, match="Select fewer photos"):
        originals.download([{**record(1, b""), "size_bytes": 3 * GIB}])
