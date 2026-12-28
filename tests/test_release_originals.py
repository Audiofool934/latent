"""Freeing local originals: only on request, and only when the cloud holds the same bytes."""

from __future__ import annotations

import hashlib
import json

import pytest
from cloud_drive import FakeCloudDrive
from test_import_workflow import action, setup, snapshots

from latent.archive_copies import ArchivedRangeSource
from latent.editing import EditingManager
from latent.imports import ImportManager
from latent.provider import CloudDriveRangeSource
from latent.storage import StateStore


class Cloud:
    """Compares the archive folder with the expected hashes, as the drive's own hashes would."""

    def __init__(self, folder):
        self.folder = folder
        self.offline = False

    def verified(self, path, size, hashes):
        if self.offline:
            raise OSError("no connection")
        data = (self.folder / path.removeprefix("/drive/photos/")).read_bytes()
        return len(data) == size and hashlib.sha1(data).hexdigest() == hashes["2"]


@pytest.fixture
def archived(tmp_path, monkeypatch):
    locations, roots, output, manager, batch = setup(tmp_path)
    identity = {"mount_point": str(output), "remote_path": "/drive/photos", "remote_id": "folder"}
    monkeypatch.setattr(
        "latent.locations._cloud_folder_identity", lambda path: identity if path == output else None
    )
    trash = tmp_path / "trash"
    trash.mkdir()
    manager.cloud = Cloud(output)
    manager.trash = lambda path: path.rename(trash / f"{path.parent.name}-{path.name}")
    action(manager, batch, "start")
    action(manager, batch, "destination", str(output))
    assert action(manager, batch, "archive")["status"] == "archived"
    yield locations, roots, output, manager, batch, trash
    manager.close()


def test_archiving_never_frees_originals_and_a_request_moves_them_to_the_trash(archived):
    locations, roots, output, manager, batch, trash = archived
    before = snapshots(roots)
    assert len(before) == 4 and manager.get(batch["id"])["released"] == 0
    ids, copies = manager.asset_ids(batch["id"]), snapshots([output])

    result = action(manager, batch, "release")

    assert result["status"] == "archived" and result["error"] is None, result
    assert result["released"] == 4 and result["released_bytes"] == result["bytes_total"]
    assert not snapshots(roots)
    assert sorted(snapshots([trash]).values()) == sorted(before.values())
    # The photos keep their identity, and with it their ratings and edits.
    assert manager.asset_ids(batch["id"]) == ids
    assert snapshots([output]) == copies
    assert action(manager, batch, "release")["released"] == 4


def test_a_released_photo_opens_from_the_cloud(archived, monkeypatch):
    locations, roots, output, manager, batch, _ = archived
    originals = {p.parent.name: p.read_bytes() for root in roots for p in root.glob("*.JPG")}
    files = {f"/drive/photos/{p.relative_to(output)}": p.read_bytes()
             for p in output.rglob("*") if p.is_file()}
    hashes = {name: {2: hashlib.sha1(data).hexdigest()} for name, data in files.items()}
    action(manager, batch, "release")
    monkeypatch.setattr("latent.provider._load_device_token", lambda _path: "token")
    editor = EditingManager(locations.path.parent, locations=locations)
    with StateStore(locations.state_dir) as store:
        records = store.library_assets_by_ids(manager.asset_ids(batch["id"]))
    try:
        with FakeCloudDrive(files, hashes=hashes) as drive:
            monkeypatch.setattr(
                "latent.archive_copies.CloudDriveRangeSource",
                lambda path: CloudDriveRangeSource(path, endpoint=drive.endpoint),
            )
            read = {}
            for record in records:
                item = {**record, **locations.reference(record)}
                source = editor.original_source(item).source(record["remote_path"])
                assert isinstance(source, ArchivedRangeSource)
                read[record["id"]] = source.read_range(0, record["size_bytes"])
            assert sorted(read.values()) == sorted(originals.values())
            assert drive.links == len(records)
    finally:
        editor.close()


def test_a_photo_stays_with_its_edits_when_one_of_them_is_not_in_the_cloud(archived):
    _, roots, _, manager, batch, trash = archived
    edits = roots[0] / "DSC00001.JPG.dop"
    edits.write_text("newer edits")

    result = action(manager, batch, "release")

    assert result["released"] == 2 and result["status"] == "archived"
    assert result["error"].startswith("2 files stay on this Mac")
    assert "changed" in result["failures"][0]["message"]
    assert len(snapshots([roots[0]])) == 2 and not snapshots([roots[1]])
    assert len(snapshots([trash])) == 2


def test_edits_made_after_the_archive_keep_the_photo(archived):
    _, roots, _, manager, batch, _ = archived
    (roots[1] / "DSC00001.xmp").write_text("rated in another app")
    result = action(manager, batch, "release")
    assert result["released"] == 2 and len(snapshots([roots[1]])) == 3
    assert result["failures"][0]["message"] == "DSC00001.xmp is newer than the archive"


def test_a_file_changed_without_a_new_date_stays(archived):
    import os

    _, roots, _, manager, batch, _ = archived
    original = roots[0] / "DSC00001.JPG"
    info, data = original.stat(), bytearray(original.read_bytes())
    data[-1] ^= 1
    original.write_bytes(data)
    os.utime(original, ns=(info.st_atime_ns, info.st_mtime_ns))
    assert action(manager, batch, "release")["released"] == 2
    assert original.read_bytes() == bytes(data)


def test_a_changed_cloud_copy_keeps_the_original(archived):
    _, roots, output, manager, batch, _ = archived
    copy = next(p for p in output.rglob("*.JPG") if p.parent.name == roots[0].name)
    copy.write_bytes(copy.read_bytes()[:-1] + b"?")
    result = action(manager, batch, "release")
    assert result["released"] == 2 and len(snapshots([roots[0]])) == 2
    assert result["failures"][0]["message"] == "The cloud copy could not be confirmed"


def test_nothing_leaves_while_the_cloud_is_unreachable(archived):
    _, roots, _, manager, batch, trash = archived
    manager.cloud.offline = True
    result = action(manager, batch, "release")
    assert result["status"] == "archived" and result["released"] == 0
    assert "The other originals stay on this Mac" in result["error"]
    assert len(snapshots(roots)) == 4 and not snapshots([trash])
    manager.cloud.offline = False
    result = action(manager, batch, "release")
    assert result["released"] == 4 and result["error"] is None


def test_a_failed_move_is_reported_and_an_interrupted_one_can_start_again(archived):
    locations, roots, _, manager, batch, _ = archived
    move = manager.trash

    def full(path):
        raise OSError("The disk is full")

    manager.trash = full
    result = action(manager, batch, "release")
    assert result["error"] == "The disk is full" and len(snapshots(roots)) == 4
    with manager._db() as db:
        db.execute("UPDATE batches SET status='releasing'")
    again = ImportManager(locations, cloud=manager.cloud, trash=move)
    try:
        assert again.get(batch["id"])["status"] == "archived"
        assert action(again, batch, "release")["released"] == 4
    finally:
        again.close()


def test_only_a_verified_cloud_archive_can_replace_originals(tmp_path):
    _, roots, output, manager, batch = setup(tmp_path)
    try:
        action(manager, batch, "start")
        with pytest.raises(ValueError, match="verified cloud copy"):
            action(manager, batch, "release")
        action(manager, batch, "destination", str(output))
        action(manager, batch, "archive")
        # A copy on another disk is an archive, but it is not a cloud copy.
        with pytest.raises(ValueError, match="verified cloud copy"):
            action(manager, batch, "release")
        assert len(snapshots(roots)) == 4
    finally:
        manager.close()


def test_a_library_from_an_older_version_gains_the_new_columns(tmp_path):
    locations, _, _, manager, batch = setup(tmp_path)
    manager.close()
    with manager._db() as db:
        db.execute("ALTER TABLE files DROP COLUMN local_state")
        db.execute("ALTER TABLE files DROP COLUMN local_error")
    again = ImportManager(locations)
    try:
        assert json.dumps(again.get(batch["id"])) and again.get(batch["id"])["released"] == 0
    finally:
        again.close()
