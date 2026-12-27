from __future__ import annotations

import hashlib
import json
import os
import threading
import time
from pathlib import Path
from types import SimpleNamespace
from urllib.error import HTTPError

import pytest
from test_folder_workflow import image, records, scan, setup_library
from test_web_server import _get_json, _request_json, _running_server

from latent.develop import CHUNK_SIZE, OriginalsCache, develop_recipe
from latent.errors import ConfigurationError
from latent.formats import is_derivative
from latent.workspace import WorkspaceAsset, WorkspaceStore

CROP = {"x": 0.4, "y": 0.55, "width": 0.5, "height": 0.25, "angle": -3.2}
ASSET = WorkspaceAsset("test", "/archive/one.ARW", "fingerprint-1", "one.ARW")


def wait_until(condition, *, timeout: float = 5) -> None:
    deadline = time.monotonic() + timeout
    while not condition():
        assert time.monotonic() < deadline, "timed out"
        time.sleep(0.005)


def test_recipe_keeps_only_settings_that_change_the_photo() -> None:
    assert develop_recipe({"version": 1, "exposure": 0, "contrast": 12, "noise": 0}) == {
        "version": 1, "contrast": 12.0, "noise": 0.0,
    }
    assert develop_recipe({"version": 1, "temperature": 5200, "tint": -4})["tint"] == -4.0


@pytest.mark.parametrize(
    ("recipe", "message"),
    [
        ([], "object"),
        ({}, "newer version"),
        ({"version": 3}, "newer version"),
        ({"version": 0}, "newer version"),
        ({"version": True}, "newer version"),
        ({"version": 1, "clarity": 10}, "unknown develop setting: clarity"),
        ({"version": 1, "exposure": 5.1}, "exposure must be from -5 to 5"),
        ({"version": 1, "exposure": float("nan")}, "exposure must be a number"),
        ({"version": 1, "shadows": True}, "shadows must be a number"),
        ({"version": 1, "sharpness": -1}, "sharpness must be from 0 to 100"),
        ({"version": 1, "temperature": 5000}, "temperature and tint"),
        ({"version": 1, "crop": CROP}, "unknown develop setting: crop"),
        ({"version": 2, "crop": [0, 0, 1, 1]}, "crop must have"),
        ({"version": 2, "crop": {"x": 0.5}}, "crop must have"),
        ({"version": 2, "crop": {**CROP, "ratio": 1}}, "crop must have"),
        ({"version": 2, "crop": {**CROP, "width": 0}}, "crop width must be from 0.01 to 1"),
        ({"version": 2, "crop": {**CROP, "angle": 46}}, "crop angle must be from -45 to 45"),
        ({"version": 2, "crop": {**CROP, "x": float("nan")}}, "crop x must be a number"),
        ({"version": 2, "crop": {**CROP, "y": None}}, "crop y must be a number"),
    ],
)
def test_recipe_rejects_settings_it_cannot_reproduce(recipe: object, message: str) -> None:
    with pytest.raises(ValueError, match=message):
        develop_recipe(recipe)


def test_a_crop_needs_version_two_and_the_whole_photo_is_no_crop() -> None:
    assert develop_recipe({"version": 2, "exposure": 1, "crop": CROP}) == {
        "version": 2, "exposure": 1.0, "crop": CROP,
    }
    # Settings without a crop stay readable for a Latent that does not know crops.
    whole = {"x": 0.5, "y": 0.5, "width": 1, "height": 1, "angle": 0}
    for crop in (None, whole):
        assert develop_recipe({"version": 2, "exposure": 1, "crop": crop}) == {
            "version": 1, "exposure": 1.0,
        }
    assert "crop" in develop_recipe({"version": 2, "crop": {**whole, "angle": 0.1}})


def test_a_crop_is_saved_reset_and_exported_with_the_other_settings(tmp_path: Path) -> None:
    with WorkspaceStore(tmp_path / "source") as store:
        plain = store.save_develop(ASSET, {"version": 1, "exposure": 1}, expected_updated_at=None)
        assert plain is not None and plain["recipe"] == {"version": 1, "exposure": 1.0}
        saved = store.save_develop(
            ASSET, {"version": 2, "crop": CROP}, expected_updated_at=plain["updated_at"]
        )
        assert saved is not None and saved["recipe"] == {"version": 2, "crop": CROP}
        payload = json.loads(json.dumps(store.export_payload()))
        assert store.save_develop(
            ASSET, {"version": 1}, expected_updated_at=saved["updated_at"]
        ) is None
    with WorkspaceStore(tmp_path / "target") as store:
        assert store.merge_import(payload).imported == 1
        assert store.develops() == [saved]


def test_saved_settings_detect_a_newer_change_and_reset_removes_them(tmp_path: Path) -> None:
    with WorkspaceStore(tmp_path) as store:
        first = store.save_develop(ASSET, {"version": 1, "exposure": 1}, expected_updated_at=None)
        assert first is not None and first["recipe"] == {"version": 1, "exposure": 1.0}
        with pytest.raises(ValueError, match="changed somewhere else"):
            store.save_develop(ASSET, {"version": 1, "exposure": 2}, expected_updated_at=None)
        assert store.develops() == [first]
        second = store.save_develop(
            ASSET, {"version": 1, "exposure": 2}, expected_updated_at=first["updated_at"]
        )
        assert second is not None and second["updated_at"] != first["updated_at"]
        assert store.status()["develops"] == 1
        reset = store.save_develop(
            ASSET, {"version": 1, "exposure": 0}, expected_updated_at=second["updated_at"]
        )
        assert reset is None and store.develops() == []


def test_saved_settings_round_trip_through_workspace_export(tmp_path: Path) -> None:
    with WorkspaceStore(tmp_path / "source") as store:
        saved = store.save_develop(ASSET, {"version": 1, "shadows": 30}, expected_updated_at=None)
        payload = json.loads(json.dumps(store.export_payload()))
    with WorkspaceStore(tmp_path / "target") as store:
        assert store.merge_import(payload).imported == 1
        assert store.merge_import(payload).unchanged == 1
        assert store.develops() == [saved]
        changed = json.loads(json.dumps(payload))
        changed["develops"][0]["recipe"]["shadows"] = 50
        assert store.merge_import(changed).conflicts == 1
        assert store.develops() == [saved]
        changed["develops"][0]["recipe"]["shadows"] = 500
        with pytest.raises(ValueError, match="shadows"):
            store.merge_import(changed)
        legacy = {key: value for key, value in payload.items() if key != "develops"}
        with pytest.raises(ValueError, match="develop settings must be a list"):
            store.merge_import(legacy)
        assert store.merge_import({**legacy, "schema_version": 5}).imported == 0


def test_exports_are_not_imported_as_photos() -> None:
    assert is_derivative("DSC00605_Latent") and is_derivative("DSC00605_Latent_2")
    assert not is_derivative("DSC00605") and not is_derivative("My_Latent_photo")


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
    assert sources[1].offsets == [0, CHUNK_SIZE, 2 * CHUNK_SIZE]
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
        "latent.develop.shutil.disk_usage", lambda _path: SimpleNamespace(free=1024)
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


def test_service_saves_settings_and_provides_the_original(tmp_path: Path) -> None:
    locations, original, _ = setup_library(tmp_path)
    image(original / "one.jpg")
    scan(locations)
    photo = records(locations)[0]
    with _running_server(locations.state_dir, workspace_dir=locations.path.parent) as base:
        identity, _ = _get_json(f"{base}/health")
        url = f"{base}/api/develop/{photo['id']}"
        empty, _ = _get_json(url)
        assert empty["recipe"] is None and empty["updated_at"] is None
        target = {name: photo[name] for name in ("id", "provider", "remote_path", "fingerprint")}
        body = {
            "recipe": {"version": 1, "exposure": 0.5}, "expected_updated_at": None,
            "expected": {"data_id": identity["data_id"], "assets": [target]},
        }
        saved, _ = _request_json(url, method="PUT", payload=body)
        assert saved["recipe"] == {"version": 1, "exposure": 0.5}
        assert _get_json(url)[0] == saved
        listed, _ = _get_json(f"{base}/api/assets")
        assert listed["assets"][0]["developed"] is True
        wrong = {**target, "fingerprint": "other"}
        for change in (
            {},  # The saved time is now out of date.
            {"expected_updated_at": saved["updated_at"],
             "expected": {"data_id": identity["data_id"], "assets": [wrong]}},
        ):
            with pytest.raises(HTTPError) as refused:
                _request_json(url, method="PUT", payload={**body, **change})
            assert refused.value.code == 400

        requested = {"asset_ids": [photo["id"]], "expected_data_id": identity["data_id"]}
        _request_json(f"{base}/api/develop/originals", method="POST", payload=requested)
        status: dict = {}

        def ready() -> bool:
            status.update(
                _get_json(f"{base}/api/develop/originals?ids={photo['id']}")[0]["originals"][0]
            )
            return status["status"] == "ready"

        wait_until(ready)
        copy = Path(status["path"])
        assert copy.read_bytes() == (original / "one.jpg").read_bytes()
        assert copy.is_relative_to(locations.state_dir.resolve() / "originals")
        with pytest.raises(HTTPError) as other_library:
            _request_json(
                f"{base}/api/develop/originals", method="POST",
                payload={**requested, "expected_data_id": "other"},
            )
        assert other_library.value.code == 400
