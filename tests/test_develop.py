from __future__ import annotations

import json
import time
from pathlib import Path
from urllib.error import HTTPError

import pytest
from test_folder_workflow import image, records, scan, setup_library
from test_web_server import _get_json, _request_json, _running_server

from latent.develop import develop_recipe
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
