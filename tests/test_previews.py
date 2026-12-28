from __future__ import annotations

import threading
from pathlib import Path

import pytest
from cloud_drive import FakeCloudDrive
from test_folder_workflow import image, records, scan, setup_library
from test_import_workflow import jpeg_bytes
from test_web_server import _get_json, _request_json, _running_server
from waiting import wait_until

from latent.models import PreviewLocation, ProbeResult, RemoteAsset
from latent.previews import PreviewFetcher
from latent.provider import CloudDriveRangeSource
from latent.storage import CacheManager, StateStore

EMBEDDED = jpeg_bytes((1616, 1080), "navy")
OFFSET = 200_000
RAW = b"\0" * OFFSET + EMBEDDED + b"\0" * 3_000_000


class Library:
    """Photos with a contact image and no large preview, as a cloud import leaves them."""

    def __init__(self, state_dir: Path, drive: FakeCloudDrive) -> None:
        self.state_dir = state_dir
        self.drive = drive
        self.fetcher = PreviewFetcher(
            state_dir, lambda r: CloudDriveRangeSource(r["remote_path"], endpoint=drive.endpoint)
        )

    def add(self, name: str, data: bytes, *, offset: int = OFFSET, orientation: int = 1) -> int:
        path = f"/archive/{name}"
        self.drive.files[path] = data
        asset = RemoteAsset("cloud", path, path, name, len(data))
        with StateStore(self.state_dir) as store:
            identifier = store.upsert_asset(asset)
            store.update_probe(
                identifier,
                ProbeResult(
                    PreviewLocation("PreviewImage", offset, len(EMBEDDED)),
                    {"Orientation": orientation},
                ),
                width=1616, height=1080,
            )
            CacheManager(store).put(
                asset_id=identifier, variant="contact", fingerprint=asset.fingerprint,
                data=jpeg_bytes((512, 342)), width=512, height=342,
            )
        return identifier

    def records(self, *ids: int) -> list[dict]:
        with StateStore(self.state_dir) as store:
            return store.library_assets_by_ids(list(ids))

    def status(self, identifier: int) -> dict:
        return self.fetcher.status(self.records(identifier)[0])


@pytest.fixture
def library(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setattr("latent.provider._load_device_token", lambda _path: "token")
    monkeypatch.setattr("latent.provider._BUSY_WAITS", ())
    with FakeCloudDrive({}) as drive:
        library = Library(tmp_path, drive)
        yield library
        library.fetcher.close()


def test_a_raw_preview_needs_one_small_exact_range(library: Library) -> None:
    identifier = library.add("one.ARW", RAW, orientation=6)
    assert library.status(identifier)["status"] == "missing"
    library.fetcher.request(library.records(identifier))
    wait_until(lambda: library.status(identifier)["status"] == "ready")
    assert library.drive.ranges == [("/archive/one.ARW", OFFSET, len(EMBEDDED))]
    assert library.drive.links == 1
    with StateStore(library.state_dir) as store:
        row = store.get_cache_row(identifier, "preview")
    # The catalog's orientation turns the camera's picture upright.
    assert (row["width"], row["height"]) == (1080, 1616)


def test_a_wrong_remembered_place_falls_back_to_the_header(library: Library, monkeypatch) -> None:
    identifier = library.add("one.ARW", RAW, offset=OFFSET + 11)
    probe = ProbeResult(PreviewLocation("PreviewImage", OFFSET, len(EMBEDDED)), {})
    monkeypatch.setattr(
        "latent.preview.ExifToolProbe",
        lambda **_: type("Probe", (), {"probe": lambda *_: probe})(),
    )
    library.fetcher.request(library.records(identifier))
    wait_until(lambda: library.status(identifier)["status"] == "ready")
    assert sum(length for _, _, length in library.drive.ranges) < len(RAW) / 2


def test_a_cloud_jpeg_uses_the_providers_preview(library: Library) -> None:
    identifier = library.add("one.JPG", b"x" * 5_000_000)
    library.drive.previews["/archive/one.JPG"] = jpeg_bytes((1280, 853))
    library.fetcher.request(library.records(identifier))
    wait_until(lambda: library.status(identifier)["status"] == "ready")
    assert library.drive.ranges == []


def test_the_newest_photo_does_not_wait_for_abandoned_ones(library: Library) -> None:
    ids = [library.add(f"{n}.ARW", RAW) for n in range(6)]
    library.drive.link_wait = 0.3
    library.fetcher.request(library.records(*ids[:5]))
    wait_until(lambda: len(library.fetcher._active) == 2)
    library.fetcher.request(library.records(ids[5]))
    wait_until(lambda: library.status(ids[5])["status"] == "ready")
    fetched = {path for path, _, _ in library.drive.ranges}
    # The photos that were waiting were never fetched.
    assert not fetched & {f"/archive/{n}.ARW" for n in (2, 3, 4)}


def test_a_failure_belongs_to_its_photo_and_can_be_tried_again(library: Library) -> None:
    broken, fine = library.add("broken.ARW", RAW), library.add("fine.ARW", RAW)
    del library.drive.files["/archive/broken.ARW"]
    library.fetcher.request(library.records(broken, fine))
    wait_until(lambda: library.status(fine)["status"] == "ready")
    wait_until(lambda: library.status(broken)["status"] == "failed")
    assert "did not find" in library.status(broken)["error"]
    library.drive.files["/archive/broken.ARW"] = RAW
    library.fetcher.request(library.records(broken))
    wait_until(lambda: library.status(broken)["status"] == "ready")


def test_viewing_a_preview_keeps_it_in_the_cache(library: Library) -> None:
    ids = [library.add(f"{n}.ARW", RAW) for n in (1, 2)]
    for identifier in ids:
        library.fetcher.request(library.records(identifier))
        wait_until(lambda i=identifier: library.status(i)["status"] == "ready")
    library.fetcher.request(library.records(ids[0]))
    with StateStore(library.state_dir) as store:
        rows = store.cache_rows_for_variant("preview")
        assert [row["asset_id"] for row in rows] == [ids[1], ids[0]]
        # A preview whose file is gone is fetched again.
        (CacheManager(store).root / rows[1]["relative_path"]).unlink()
    links = library.drive.links
    library.fetcher.request(library.records(ids[0]))
    wait_until(lambda: library.status(ids[0])["status"] == "ready")
    assert library.drive.links == links + 1


def test_service_restores_a_preview_from_the_local_original(tmp_path: Path, monkeypatch) -> None:
    locations, original, _ = setup_library(tmp_path)
    image(original / "one.jpg")
    scan(locations)
    photo = records(locations)[0]
    with StateStore(locations.state_dir) as store:
        CacheManager(store)._delete_row_and_file(store.get_cache_row(photo["id"], "preview"))
    with _running_server(locations.state_dir, workspace_dir=locations.path.parent) as base:
        identity, _ = _get_json(f"{base}/health")
        body = {"asset_ids": [photo["id"]], "expected_data_id": identity["data_id"]}
        _request_json(f"{base}/api/originals/selection", method="POST", payload=body)
        wait_until(lambda: _get_json(f"{base}/api/originals/selection")[0]["ready"] == 1)
        # With the copy on this Mac, the source folder is not needed.
        moved = original.rename(tmp_path / "elsewhere")
        _request_json(f"{base}/api/previews", method="POST", payload=body)
        seen: dict = {}

        def ready() -> bool:
            url = f"{base}/api/previews?ids={photo['id']}"
            seen.update(_get_json(url)[0]["previews"][0])
            return seen["status"] == "ready"

        wait_until(ready)
        assert seen["preview_url"].startswith("/media/preview/")
        moved.rename(original)
        selection, _ = _request_json(
            f"{base}/api/originals/selection", method="POST", payload=body
        )
        assert (selection["total"], selection["ready"], selection["active"]) == (1, 1, False)
        stopped, _ = _request_json(
            f"{base}/api/originals/selection", method="POST", payload={**body, "asset_ids": []}
        )
        assert stopped["total"] == 0


def test_closing_does_not_wait_for_the_cloud(library: Library) -> None:
    identifier = library.add("one.ARW", RAW)
    library.fetcher.request(library.records(identifier))
    wait_until(lambda: library.status(identifier)["status"] == "ready")
    library.fetcher.close()
    assert not any(isinstance(t, threading.Thread) and t.is_alive()
                   for t in library.fetcher._workers)


def add_with_two_pictures(library: Library, name: str, small: bytes) -> int:
    """A RAW as the A7R V writes it: a screen-sized picture, then a full-size one."""
    full = jpeg_bytes((2400, 1600), "gold") + b"\0" * 2_000_000
    data = b"\0" * OFFSET + small + full + b"\0" * 1_000_000
    identifier = library.add(name, data)
    with StateStore(library.state_dir) as store:
        store.update_probe(
            identifier,
            ProbeResult(
                PreviewLocation("JpgFromRaw", OFFSET + len(small), len(full)),
                {"PreviewImageStart": OFFSET, "PreviewImageLength": len(small)},
            ),
            width=2400, height=1600,
        )
    return identifier


def test_a_cloud_raw_uses_its_screen_sized_picture(library: Library) -> None:
    identifier = add_with_two_pictures(library, "one.ARW", EMBEDDED)
    library.fetcher.request(library.records(identifier))
    wait_until(lambda: library.status(identifier)["status"] == "ready")
    assert library.drive.ranges == [("/archive/one.ARW", OFFSET, len(EMBEDDED))]
    # A picture that is too small for the viewer does not count.
    tiny = jpeg_bytes((640, 427))
    identifier = add_with_two_pictures(library, "two.ARW", tiny)
    library.fetcher.request(library.records(identifier))
    wait_until(lambda: library.status(identifier)["status"] == "ready")
    with StateStore(library.state_dir) as store:
        assert store.get_cache_row(identifier, "preview")["width"] == 2400


def test_a_refused_preview_is_tried_again_without_an_error(
    library: Library, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setattr("latent.previews.RETRY_WAITS", (0.2, 0.2))
    busy, fine = library.add("busy.ARW", RAW), library.add("fine.ARW", RAW)
    library.drive.connection_limit = 0
    library.fetcher.request(library.records(busy, fine))
    wait_until(lambda: busy in library.fetcher._failures)
    assert library.status(busy) == {"status": "loading", "error": None}
    library.drive.connection_limit = 100
    wait_until(lambda: library.status(busy)["status"] == "ready")
    wait_until(lambda: library.status(fine)["status"] == "ready")
    # A drive that keeps refusing is reported in the end.
    again = library.add("again.ARW", RAW)
    library.drive.connection_limit = 0
    library.fetcher.request(library.records(again))
    wait_until(lambda: library.status(again)["status"] == "failed")
