from __future__ import annotations

import json
import os
from pathlib import Path

import pytest
from cloud_drive import FakeCloudDrive
from test_folder_workflow import image, records, scan, setup_library
from test_web_server import _get_json, _request_json, _running_server
from waiting import wait_until

from latent.originals import OriginalsCache
from latent.pictures import EmbeddedPictureSource, FullPictures, embedded_picture
from latent.provider import CloudDriveRangeSource

OFFSET = 300_001
PICTURE = b"\xff\xd8" + os.urandom(900_000)
RAW = b"\0" * OFFSET + PICTURE + b"\0" * 5_000_000


def record(name: str, data: bytes, **exif: object) -> dict:
    return {
        "id": 1, "provider": "cloud", "remote_path": f"/archive/{name}", "name": name,
        "fingerprint": "one", "size_bytes": len(data), "exif_json": json.dumps(exif),
    }


@pytest.fixture
def cloud(tmp_path: Path, monkeypatch: pytest.MonkeyPatch):
    monkeypatch.setattr("latent.provider._load_device_token", lambda _path: "token")
    monkeypatch.setattr("latent.provider._BUSY_WAITS", ())
    with FakeCloudDrive({}) as drive:
        def open_source(item: dict):
            if whole := item.get("whole"):
                return EmbeddedPictureSource(
                    open_source(whole), whole, item["offset"], item["size_bytes"]
                )
            return CloudDriveRangeSource(item["remote_path"], endpoint=drive.endpoint)

        originals = OriginalsCache(tmp_path, open_source, budget=100_000_000)
        yield drive, originals, FullPictures(originals, lambda _record: None)
        originals.close()


def test_a_cloud_raw_with_a_full_size_picture_downloads_only_that(cloud) -> None:
    drive, originals, pictures = cloud
    item = record("one.ARW", RAW, JpgFromRawStart=OFFSET, JpgFromRawLength=len(PICTURE),
                  Orientation=8)
    drive.files["/archive/one.ARW"] = RAW
    assert pictures.status(item)["status"] == "missing"
    assert pictures.status(item)["bytes_total"] == len(PICTURE)
    pictures.request([item])
    wait_until(lambda: pictures.status(item)["status"] == "ready")
    ready = pictures.status(item)
    assert Path(ready["path"]).read_bytes() == PICTURE
    assert ready["embedded"] == {"offset": 0, "length": len(PICTURE), "orientation": 8}
    assert sum(length for _, _, length in drive.ranges) == len(PICTURE)
    # The picture is not the original, so the original still has to be downloaded for editing.
    assert originals.local_path(item) is None
    originals.request([item])
    wait_until(lambda: originals.local_path(item) is not None)
    whole = pictures.status(item)
    assert Path(whole["path"]).read_bytes() == RAW and whole["embedded"]["offset"] == OFFSET


def test_a_cloud_photo_without_one_downloads_the_original(cloud) -> None:
    drive, _, pictures = cloud
    drive.files["/archive/one.ARW"] = RAW
    item = record("one.ARW", RAW, Orientation=1)
    pictures.request([item])
    wait_until(lambda: pictures.status(item)["status"] == "ready")
    ready = pictures.status(item)
    assert ready["embedded"] is None and Path(ready["path"]).read_bytes() == RAW


def test_a_wrong_place_for_the_picture_is_reported(cloud) -> None:
    drive, _, pictures = cloud
    drive.files["/archive/one.ARW"] = RAW
    item = record("one.ARW", RAW, JpgFromRawStart=OFFSET + 5, JpgFromRawLength=len(PICTURE))
    pictures.request([item])
    wait_until(lambda: pictures.status(item)["status"] == "failed")
    assert "no full-size picture" in pictures.status(item)["error"]


@pytest.mark.parametrize("exif", [
    {}, {"JpgFromRawStart": 100}, {"JpgFromRawStart": 100, "JpgFromRawLength": 2000},
    {"JpgFromRawStart": len(RAW), "JpgFromRawLength": 900_000},
    {"JpgFromRawStart": "100", "JpgFromRawLength": "900000"},
])
def test_only_a_complete_full_size_picture_counts(exif: dict) -> None:
    assert embedded_picture(record("one.ARW", RAW, **exif)) is None
    assert embedded_picture(
        record("one.JPG", RAW, JpgFromRawStart=OFFSET, JpgFromRawLength=len(PICTURE))
    ) is None


def test_service_opens_a_local_original_in_place(tmp_path: Path) -> None:
    locations, original, _ = setup_library(tmp_path)
    image(original / "one.jpg")
    scan(locations)
    photo = records(locations)[0]
    with _running_server(locations.state_dir, workspace_dir=locations.path.parent) as base:
        identity, _ = _get_json(f"{base}/health")
        url = f"{base}/api/originals"
        ready = _get_json(f"{url}?ids={photo['id']}")[0]["originals"][0]
        assert ready["status"] == "ready"
        assert Path(ready["path"]).samefile(original / "one.jpg")
        requested = {"asset_ids": [photo["id"]], "expected_data_id": identity["data_id"]}
        _request_json(url, method="POST", payload=requested)
        # Nothing is copied for a photo that is already on a disk of this Mac.
        assert not list((locations.state_dir / "originals").glob("*/*"))
        with (original / "one.jpg").open("ab") as handle:
            handle.write(b"changed")
        changed = _get_json(f"{url}?ids={photo['id']}")[0]["originals"][0]
        assert changed["status"] == "missing" and changed["path"] is None


def test_chosen_raws_go_before_large_originals_that_start_by_themselves(cloud) -> None:
    drive, originals, pictures = cloud
    large = os.urandom(17 * 1024 * 1024)
    items = {}
    for identifier, (name, data) in enumerate(
        {"chosen": RAW, "viewed": large, "small": RAW}.items(), start=1
    ):
        items[name] = {**record(f"{name}.ARW", data), "id": identifier, "fingerprint": name}
        drive.files[f"/archive/{name}.ARW"] = data
    drive.link_wait = 0.3
    originals.download([items["chosen"]])
    wait_until(lambda: originals.status(items["chosen"])["status"] == "downloading")
    # The app can say that a large photo will wait before it asks for it.
    idle = {name: pictures.status(items[name]) for name in ("viewed", "small")}
    assert {name: (state["status"], state["waiting_for"]) for name, state in idle.items()} == {
        "viewed": ("missing", "selection"), "small": ("missing", None)
    }
    pictures.request([items["viewed"]])
    waiting = pictures.status(items["viewed"])
    assert (waiting["status"], waiting["waiting_for"]) == ("queued", "selection")
    assert originals.selection()["waiting_for"] is None
    # A small download takes seconds, and somebody who zoomed in waits for any size.
    pictures.request([items["small"]])
    assert originals.selection()["waiting_for"] == "photo"
    pictures.request([items["viewed"]], urgent=True)
    assert originals.selection()["waiting_for"] == "photo"
    pictures.request([items["viewed"]])
    wait_until(lambda: pictures.status(items["viewed"])["status"] == "ready")
    done = originals.selection()
    assert done["ready"] == 1 and not done["active"] and done["waiting_for"] is None
    order = [path for path, _, _ in drive.ranges]
    assert order.index("/archive/chosen.ARW") < order.index("/archive/viewed.ARW")
