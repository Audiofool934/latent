from __future__ import annotations

import hashlib
import io
import json
import os
import sqlite3
import stat
import subprocess
import sys
import tarfile
from contextlib import closing
from pathlib import Path
from uuid import uuid4

import numpy as np
import pytest

from latent.cli import main
from latent.errors import ConfigurationError
from latent.search_history import SearchHistory
from latent.workspace import WorkspaceAsset, WorkspaceStore
from latent.workspace_backup import (
    FILES_PREFIX,
    MANIFEST_MEMBER,
    WORKSPACE_BACKUP_FORMAT,
    WORKSPACE_BACKUP_SCHEMA_VERSION,
    backup_workspace,
    restore_workspace_backup,
    verify_workspace_backup,
)


def _asset(asset_id: int) -> WorkspaceAsset:
    return WorkspaceAsset(
        provider="test",
        remote_path=f"/archive/2026/2026-10-04/DSC{asset_id:05d}.ARW",
        fingerprint=f"fingerprint-{asset_id}",
        name=f"DSC{asset_id:05d}.ARW",
        capture_at=f"2026:10:04 09:00:{asset_id:02d}",
        camera_model="ILCE-7RM5",
        lens_model="FE 35mm F1.4 GM",
    )


def _populate_full_workspace(
    workspace_dir: Path,
    outside_dir: Path,
    *,
    keep_wal_open: bool = False,
) -> tuple[dict[str, str], WorkspaceStore | None]:
    """Create a workspace with all durable stores plus excluded runtime/temp/symlink files."""
    workspace_dir.mkdir(parents=True, exist_ok=True)
    outside_dir.mkdir(parents=True, exist_ok=True)
    secret_file = outside_dir / "secret.json"
    secret_file.write_text(json.dumps({"api_key": "must-never-be-backed-up"}), encoding="utf-8")

    # 1. workspace.sqlite (WAL mode; optionally keep an open connection with uncheckpointed WAL)
    store = WorkspaceStore(workspace_dir)
    seq = store.create_sequence("Autumn light", note="Keep the shadows")
    store.add_items(seq["id"], [_asset(1), _asset(2)])
    store.annotate([_asset(1)], rating=5, caption="Hero frame", flag="pick")
    if keep_wal_open:
        # Disable autocheckpoint so the next committed write stays strictly inside the -wal file.
        store.connection.execute("PRAGMA wal_autocheckpoint=0")
        wal_seq = store.create_sequence("Active WAL sequence", note="Lives in WAL")
        store.annotate([_asset(2)], rating=4, caption="WAL annotation", flag="pick")
        wal_seq_id = wal_seq["id"]
    else:
        wal_seq_id = ""
        store.close()
        store = None

    # 2. timelapse.sqlite
    timelapse_db = workspace_dir / "timelapse.sqlite"
    with closing(sqlite3.connect(timelapse_db)) as conn:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute(
            "CREATE TABLE groups (id TEXT PRIMARY KEY, confirmed INTEGER NOT NULL, "
            "revision INTEGER NOT NULL, evidence_json TEXT NOT NULL, "
            "created_at TEXT NOT NULL, updated_at TEXT NOT NULL)"
        )
        conn.execute(
            "INSERT INTO groups VALUES ('tl-1', 1, 1, '{\"frames\": 42}', "
            "'2026-10-04T00:00:00+00:00', '2026-10-04T00:00:00+00:00')"
        )
        conn.commit()

    # 3. imports.sqlite
    imports_db = workspace_dir / "imports.sqlite"
    with closing(sqlite3.connect(imports_db)) as conn:
        conn.execute("PRAGMA journal_mode=WAL")
        conn.execute(
            "CREATE TABLE batches (id TEXT PRIMARY KEY, status TEXT NOT NULL, phase TEXT NOT NULL)"
        )
        conn.execute("INSERT INTO batches VALUES ('imp-1', 'completed', 'done')")
        conn.commit()

    # 4. search-history.sqlite
    history = SearchHistory(
        workspace_dir / "search-history.sqlite",
        library_id="lib-123",
        model_id="gemini-embedding-2",
        dimensions=4,
    )
    saved_search, _, _ = history.resolve(
        query="mist over cedar ridge",
        image=None,
        image_name=None,
        filters={"rating_min": 4},
        order="similar",
        encode=lambda: np.array([1.0, 0.0, 0.0, 0.0], dtype=np.float32),
    )

    # 5. locations.json
    locations_payload = {
        "library_id": "lib-123",
        "revision": str(uuid4()),
        "sources": [{"id": "src-1", "name": "Archive", "provider": "filesystem:src-1"}],
        "active_source_id": "src-1",
        "output": None,
        "sequence_folder": None,
    }
    (workspace_dir / "locations.json").write_text(
        json.dumps(locations_payload, indent=2), encoding="utf-8"
    )

    # 6. editing/<batch-id>/manifest.json (+ extra JSON + ignored RAW file + ignored symlink dir)
    edit_id = str(uuid4())
    edit_dir = workspace_dir / "editing" / edit_id
    edit_dir.mkdir(parents=True)
    (edit_dir / "manifest.json").write_text(
        json.dumps({"id": edit_id, "status": "ready", "items": ["DSC00001.ARW"]}),
        encoding="utf-8",
    )
    (edit_dir / "notes.json").write_text(
        json.dumps({"preset": "film-neutral"}), encoding="utf-8"
    )
    (edit_dir / "DSC00001.ARW").write_bytes(b"raw-working-bytes-must-not-be-backed-up")
    (workspace_dir / "editing" / "symlink-escape").symlink_to(outside_dir)

    # 7. trash/<batch-id>.json (+ ignored symlink)
    trash_id = str(uuid4())
    trash_dir = workspace_dir / "trash"
    trash_dir.mkdir(parents=True)
    (trash_dir / f"{trash_id}.json").write_text(
        json.dumps({"id": trash_id, "status": "moved", "items": []}),
        encoding="utf-8",
    )
    (trash_dir / "escape.json").symlink_to(secret_file)

    # 8. embedding-runs/<request-id>/{plan.json,status.json}
    run_id = str(uuid4())
    run_dir = workspace_dir / "embedding-runs" / run_id
    run_dir.mkdir(parents=True)
    (run_dir / "plan.json").write_text(
        json.dumps({"id": run_id, "backend": "gemini", "count": 12}),
        encoding="utf-8",
    )
    (run_dir / "status.json").write_text(
        json.dumps({"id": run_id, "status": "completed", "succeeded": 12}),
        encoding="utf-8",
    )

    # 9. Runtime and temp files that MUST NEVER be backed up
    (workspace_dir / ".service.lock").write_text("lock", encoding="utf-8")
    (workspace_dir / "locations.json.tmp").write_text("{}", encoding="utf-8")
    (workspace_dir / "locations.json.partial").write_text("{}", encoding="utf-8")
    (workspace_dir / ".hidden.json").write_text("{}", encoding="utf-8")
    (workspace_dir / "timelapse.sqlite-journal").write_bytes(b"stale-journal")
    (trash_dir / "draft.json.tmp").write_text("{}", encoding="utf-8")
    (edit_dir / ".manifest.json.tmp").write_text("{}", encoding="utf-8")

    ids = {
        "sequence_id": seq["id"],
        "wal_sequence_id": wal_seq_id,
        "search_id": saved_search["id"],
        "edit_id": edit_id,
        "trash_id": trash_id,
        "run_id": run_id,
    }
    return ids, store


def _rewrite_tar(
    source_archive: Path,
    dest_archive: Path,
    *,
    mutate_manifest=None,
    mutate_file_bytes: dict[str, bytes] | None = None,
    drop_members: set[str] | None = None,
    extra_members: list[tuple[tarfile.TarInfo, bytes | None]] | None = None,
) -> Path:
    """Rebuild a .tar.gz backup archive with controlled tampering for negative tests."""
    mutate_file_bytes = mutate_file_bytes or {}
    drop_members = drop_members or set()
    extra_members = extra_members or []

    with tarfile.open(source_archive, mode="r:gz") as src:
        items: list[tuple[tarfile.TarInfo, bytes]] = []
        for member in src.getmembers():
            if member.name in drop_members:
                continue
            raw = src.extractfile(member).read()
            if member.name == MANIFEST_MEMBER and mutate_manifest is not None:
                raw = mutate_manifest(raw)
            elif member.name in mutate_file_bytes:
                raw = mutate_file_bytes[member.name]
            info = tarfile.TarInfo(name=member.name)
            info.size = len(raw)
            info.mode = 0o600
            items.append((info, raw))

    with tarfile.open(dest_archive, mode="w:gz") as dst:
        for info, raw in items:
            dst.addfile(info, io.BytesIO(raw))
        for info, payload in extra_members:
            if payload is None:
                dst.addfile(info)
            else:
                info.size = len(payload)
                dst.addfile(info, io.BytesIO(payload))
    return dest_archive


def test_backup_captures_all_stores_including_active_wal_and_excludes_runtime_files(
    tmp_path: Path,
) -> None:
    workspace_dir = tmp_path / "workspace"
    outside_dir = tmp_path / "outside"
    backup_path = tmp_path / "backups" / "workspace-backup.tar.gz"

    ids, open_store = _populate_full_workspace(workspace_dir, outside_dir, keep_wal_open=True)
    assert open_store is not None
    try:
        wal_file = workspace_dir / "workspace.sqlite-wal"
        assert wal_file.exists() and wal_file.stat().st_size > 0

        summary = backup_workspace(workspace_dir, backup_path)
    finally:
        open_store.close()

    assert backup_path.is_file()
    assert stat.S_IMODE(backup_path.stat().st_mode) == 0o600
    assert summary["format"] == WORKSPACE_BACKUP_FORMAT
    assert summary["schema_version"] == WORKSPACE_BACKUP_SCHEMA_VERSION
    assert summary["output"] == str(backup_path.resolve())
    assert summary["archive_modified"] is False
    assert summary["components"] == [
        "editing",
        "embedding-runs",
        "imports",
        "locations",
        "search-history",
        "timelapse",
        "trash",
        "workspace",
    ]

    expected_paths = sorted(
        [
            "workspace.sqlite",
            "timelapse.sqlite",
            "imports.sqlite",
            "search-history.sqlite",
            "locations.json",
            f"editing/{ids['edit_id']}/manifest.json",
            f"editing/{ids['edit_id']}/notes.json",
            f"trash/{ids['trash_id']}.json",
            f"embedding-runs/{ids['run_id']}/plan.json",
            f"embedding-runs/{ids['run_id']}/status.json",
        ]
    )
    assert [entry["path"] for entry in summary["entries"]] == expected_paths
    assert summary["file_count"] == len(expected_paths)
    assert summary["total_bytes"] > 0

    with tarfile.open(backup_path, mode="r:gz") as tar:
        member_names = tar.getnames()
    assert member_names[0] == MANIFEST_MEMBER
    assert sorted(member_names[1:]) == [f"{FILES_PREFIX}{p}" for p in expected_paths]
    # Confirm runtime files, sidecars, temp files, RAWs, and symlinks are completely absent.
    for forbidden in (
        ".service.lock",
        "-wal",
        "-shm",
        "-journal",
        ".tmp",
        ".partial",
        ".hidden.json",
        "DSC00001.ARW",
        "escape.json",
        "secret.json",
        "symlink-escape",
    ):
        assert all(forbidden not in name for name in member_names)

    # Verify archive passes verification and preserves WAL-only transactions upon restore.
    report = verify_workspace_backup(backup_path)
    assert report["valid"] is True
    assert report["archive_modified"] is False
    assert report["databases_checked"] == [
        "imports.sqlite",
        "search-history.sqlite",
        "timelapse.sqlite",
        "workspace.sqlite",
    ]

    restored_dir = tmp_path / "restored"
    restore_result = restore_workspace_backup(backup_path, restored_dir)
    assert restore_result["archive_modified"] is False
    assert restore_result["workspace_dir"] == str(restored_dir.resolve())
    assert restore_result["restored_files"] == expected_paths

    # Verify every restored store has exact permissions and intact data.
    for rel_path in expected_paths:
        restored_file = restored_dir / rel_path
        assert restored_file.is_file()
        assert stat.S_IMODE(restored_file.stat().st_mode) == 0o600

    with WorkspaceStore(restored_dir) as restored_ws:
        assert restored_ws.get_sequence(ids["sequence_id"])["name"] == "Autumn light"
        assert restored_ws.get_sequence(ids["wal_sequence_id"])["name"] == "Active WAL sequence"
        annotations = {
            row["remote_path"]: row for row in restored_ws.annotations()
        }
        assert annotations[_asset(1).remote_path]["rating"] == 5
        assert annotations[_asset(2).remote_path]["caption"] == "WAL annotation"

    with closing(sqlite3.connect(restored_dir / "timelapse.sqlite")) as conn:
        assert conn.execute("SELECT id, confirmed FROM groups").fetchall() == [("tl-1", 1)]
    with closing(sqlite3.connect(restored_dir / "imports.sqlite")) as conn:
        assert conn.execute("SELECT id, status FROM batches").fetchall() == [
            ("imp-1", "completed")
        ]
    restored_history = SearchHistory(
        restored_dir / "search-history.sqlite",
        library_id="lib-123",
        model_id="gemini-embedding-2",
        dimensions=4,
    )
    assert [row["query"] for row in restored_history.list()] == ["mist over cedar ridge"]
    assert json.loads((restored_dir / "locations.json").read_text())["library_id"] == "lib-123"
    assert (
        json.loads((restored_dir / f"editing/{ids['edit_id']}/manifest.json").read_text())["id"]
        == ids["edit_id"]
    )
    assert (
        json.loads((restored_dir / f"trash/{ids['trash_id']}.json").read_text())["status"]
        == "moved"
    )
    assert (
        json.loads((restored_dir / f"embedding-runs/{ids['run_id']}/plan.json").read_text())[
            "count"
        ]
        == 12
    )
    assert (
        json.loads((restored_dir / f"embedding-runs/{ids['run_id']}/status.json").read_text())[
            "succeeded"
        ]
        == 12
    )


def test_verify_rejects_tampering_corruption_traversal_links_and_manifest_errors(
    tmp_path: Path,
) -> None:
    workspace_dir = tmp_path / "workspace"
    _populate_full_workspace(workspace_dir, tmp_path / "outside")
    valid_backup = tmp_path / "valid.tar.gz"
    backup_workspace(workspace_dir, valid_backup)

    # 1. Tampered file bytes (SHA-256 mismatch)
    tampered_sha = _rewrite_tar(
        valid_backup,
        tmp_path / "tampered-sha.tar.gz",
        mutate_file_bytes={f"{FILES_PREFIX}locations.json": b'{"tampered": true}\n'},
    )
    with pytest.raises(ValueError, match="Size mismatch|SHA-256 mismatch"):
        verify_workspace_backup(tampered_sha)

    # Same-length byte flip specifically triggers SHA-256 mismatch
    with tarfile.open(valid_backup, mode="r:gz") as tar:
        orig_loc = tar.extractfile(f"{FILES_PREFIX}locations.json").read()
    flipped = orig_loc[:-2] + (b"X" if orig_loc[-2:-1] != b"X" else b"Y") + orig_loc[-1:]
    assert len(flipped) == len(orig_loc)
    same_len_tampered = _rewrite_tar(
        valid_backup,
        tmp_path / "tampered-same-len.tar.gz",
        mutate_file_bytes={f"{FILES_PREFIX}locations.json": flipped},
    )
    with pytest.raises(ValueError, match="SHA-256 mismatch"):
        verify_workspace_backup(same_len_tampered)

    # 2. Corrupt SQLite DB even when manifest SHA-256 and size match
    corrupt_sqlite_bytes = b"SQLite format 3\x00" + b"\xff" * 4080
    corrupt_sha = hashlib.sha256(corrupt_sqlite_bytes).hexdigest()

    def _update_sqlite_entry(raw_manifest: bytes) -> bytes:
        manifest = json.loads(raw_manifest.decode("utf-8"))
        for entry in manifest["entries"]:
            if entry["path"] == "workspace.sqlite":
                entry["size_bytes"] = len(corrupt_sqlite_bytes)
                entry["sha256"] = corrupt_sha
        return json.dumps(manifest).encode("utf-8")

    corrupt_db_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "corrupt-sqlite.tar.gz",
        mutate_manifest=_update_sqlite_entry,
        mutate_file_bytes={f"{FILES_PREFIX}workspace.sqlite": corrupt_sqlite_bytes},
    )
    with pytest.raises(ValueError, match="SQLite integrity check failed"):
        verify_workspace_backup(corrupt_db_archive)

    # 3. Path traversal member (../evil)
    traversal_info = tarfile.TarInfo(name="../evil.txt")
    traversal_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "traversal.tar.gz",
        extra_members=[(traversal_info, b"nope")],
    )
    with pytest.raises(ValueError, match="path traversal"):
        verify_workspace_backup(traversal_archive)

    # 4. Absolute path member
    abs_info = tarfile.TarInfo(name="/etc/passwd")
    abs_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "absolute.tar.gz",
        extra_members=[(abs_info, b"nope")],
    )
    with pytest.raises(ValueError, match="absolute path"):
        verify_workspace_backup(abs_archive)

    # 5. Symlink member
    sym_info = tarfile.TarInfo(name=f"{FILES_PREFIX}trash/link.json")
    sym_info.type = tarfile.SYMTYPE
    sym_info.linkname = "/etc/passwd"
    sym_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "symlink.tar.gz",
        extra_members=[(sym_info, None)],
    )
    with pytest.raises(ValueError, match="symlink"):
        verify_workspace_backup(sym_archive)

    # 6. Hardlink member
    lnk_info = tarfile.TarInfo(name=f"{FILES_PREFIX}trash/hardlink.json")
    lnk_info.type = tarfile.LNKTYPE
    lnk_info.linkname = f"{FILES_PREFIX}locations.json"
    lnk_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "hardlink.tar.gz",
        extra_members=[(lnk_info, None)],
    )
    with pytest.raises(ValueError, match="hardlink"):
        verify_workspace_backup(lnk_archive)

    # 7. Device node / FIFO member
    fifo_info = tarfile.TarInfo(name=f"{FILES_PREFIX}trash/pipe.json")
    fifo_info.type = tarfile.FIFOTYPE
    fifo_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "fifo.tar.gz",
        extra_members=[(fifo_info, None)],
    )
    with pytest.raises(ValueError, match="device or special file"):
        verify_workspace_backup(fifo_archive)

    # 8. Unexpected extra file not in manifest
    extra_info = tarfile.TarInfo(name=f"{FILES_PREFIX}trash/unexpected.json")
    extra_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "extra.tar.gz",
        extra_members=[(extra_info, b"{}")],
    )
    with pytest.raises(ValueError, match="unexpected files"):
        verify_workspace_backup(extra_archive)

    # 9. Missing file listed in manifest
    missing_file_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "missing-file.tar.gz",
        drop_members={f"{FILES_PREFIX}locations.json"},
    )
    with pytest.raises(ValueError, match="missing files"):
        verify_workspace_backup(missing_file_archive)

    # 10. Missing manifest
    missing_manifest_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "missing-manifest.tar.gz",
        drop_members={MANIFEST_MEMBER},
    )
    with pytest.raises(ValueError, match="missing backup-manifest.json"):
        verify_workspace_backup(missing_manifest_archive)

    # 11. Duplicate member
    dup_info = tarfile.TarInfo(name=f"{FILES_PREFIX}locations.json")
    dup_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "duplicate.tar.gz",
        extra_members=[(dup_info, orig_loc)],
    )
    with pytest.raises(ValueError, match="duplicate member"):
        verify_workspace_backup(dup_archive)

    # 12. Invalid manifest schema / format
    bad_format_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "bad-format.tar.gz",
        mutate_manifest=lambda raw: json.dumps(
            {**json.loads(raw), "format": "wrong-format"}
        ).encode("utf-8"),
    )
    with pytest.raises(ValueError, match="Unsupported backup format"):
        verify_workspace_backup(bad_format_archive)

    # 13. Zero-byte SQLite DB with matching manifest SHA-256 must still fail integrity check
    empty_sha = hashlib.sha256(b"").hexdigest()

    def _zero_sqlite_entry(raw_manifest: bytes) -> bytes:
        manifest = json.loads(raw_manifest.decode("utf-8"))
        for entry in manifest["entries"]:
            if entry["path"] == "workspace.sqlite":
                entry["size_bytes"] = 0
                entry["sha256"] = empty_sha
        return json.dumps(manifest).encode("utf-8")

    empty_db_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "empty-sqlite.tar.gz",
        mutate_manifest=_zero_sqlite_entry,
        mutate_file_bytes={f"{FILES_PREFIX}workspace.sqlite": b""},
    )
    with pytest.raises(ValueError, match="SQLite integrity check failed"):
        verify_workspace_backup(empty_db_archive)

    # 14. Disallowed file path listed in manifest (e.g., .service.lock)
    lock_bytes = b"lock"
    lock_sha = hashlib.sha256(lock_bytes).hexdigest()

    def _add_lock_entry(raw_manifest: bytes) -> bytes:
        manifest = json.loads(raw_manifest.decode("utf-8"))
        manifest["entries"].append(
            {
                "path": ".service.lock",
                "kind": "json",
                "size_bytes": len(lock_bytes),
                "sha256": lock_sha,
            }
        )
        return json.dumps(manifest).encode("utf-8")

    disallowed_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "disallowed-entry.tar.gz",
        mutate_manifest=_add_lock_entry,
        extra_members=[(tarfile.TarInfo(name=f"{FILES_PREFIX}.service.lock"), lock_bytes)],
    )
    with pytest.raises(ValueError, match="disallowed workspace path"):
        verify_workspace_backup(disallowed_archive)

    # 15. Invalid JSON inside a JSON entry even with matching manifest SHA-256
    bad_json_bytes = b"{not valid json"
    bad_json_sha = hashlib.sha256(bad_json_bytes).hexdigest()

    def _bad_json_entry(raw_manifest: bytes) -> bytes:
        manifest = json.loads(raw_manifest.decode("utf-8"))
        for entry in manifest["entries"]:
            if entry["path"] == "locations.json":
                entry["size_bytes"] = len(bad_json_bytes)
                entry["sha256"] = bad_json_sha
        return json.dumps(manifest).encode("utf-8")

    bad_json_archive = _rewrite_tar(
        valid_backup,
        tmp_path / "bad-json.tar.gz",
        mutate_manifest=_bad_json_entry,
        mutate_file_bytes={f"{FILES_PREFIX}locations.json": bad_json_bytes},
    )
    with pytest.raises(ValueError, match="Invalid JSON"):
        verify_workspace_backup(bad_json_archive)


def test_restore_refuses_overwrite_without_force_and_clears_stale_wal_with_force(
    tmp_path: Path,
) -> None:
    source_dir = tmp_path / "source"
    ids, _ = _populate_full_workspace(source_dir, tmp_path / "outside")
    backup_path = tmp_path / "backup.tar.gz"
    backup_workspace(source_dir, backup_path)

    # Populate a distinct target workspace with its own sequence, active WAL, and extra trash file.
    target_dir = tmp_path / "target"
    with WorkspaceStore(target_dir) as existing:
        old_seq = existing.create_sequence("Existing local work")
        existing.connection.execute("PRAGMA wal_autocheckpoint=0")
        existing.create_sequence("Uncheckpointed local WAL work")
        # Leave a WAL file behind intentionally by copying bytes before close or simulating crash.
        wal_bytes = (target_dir / "workspace.sqlite-wal").read_bytes()
    # Recreate stale WAL/SHM sidecars beside the target DB to ensure restore purges them.
    (target_dir / "workspace.sqlite-wal").write_bytes(wal_bytes)
    (target_dir / "workspace.sqlite-shm").write_bytes(b"stale-shm-bytes")
    stale_trash = target_dir / "trash" / f"{uuid4()}.json"
    stale_trash.parent.mkdir(parents=True, exist_ok=True)
    stale_trash.write_text(
        json.dumps({"id": stale_trash.stem, "status": "moved"}),
        encoding="utf-8",
    )

    # Without force=True, restore MUST refuse and leave existing workspace untouched.
    with pytest.raises(ValueError, match="--force"):
        restore_workspace_backup(backup_path, target_dir, force=False)
    assert stale_trash.exists()
    with WorkspaceStore(target_dir) as still_existing:
        assert still_existing.get_sequence(old_seq["id"])["name"] == "Existing local work"

    # Re-plant stale sidecars so force=True must clear them before SQLite reopens.
    (target_dir / "workspace.sqlite-wal").write_bytes(wal_bytes)
    (target_dir / "workspace.sqlite-shm").write_bytes(b"stale-shm-bytes")

    # Record lock file inode before restore; restore must preserve .service.lock.
    lock_path = target_dir / ".service.lock"
    assert lock_path.exists()
    lock_inode_before = lock_path.stat().st_ino

    result = restore_workspace_backup(backup_path, target_dir, force=True)
    assert result["archive_modified"] is False
    assert f"trash/{stale_trash.name}" in result["removed_files"]
    assert not stale_trash.exists()
    assert not (target_dir / "workspace.sqlite-wal").exists()
    assert not (target_dir / "workspace.sqlite-shm").exists()
    assert lock_path.exists()
    assert lock_path.stat().st_ino == lock_inode_before

    # Restored workspace must open cleanly with the backup data and NO old sequences.
    with WorkspaceStore(target_dir) as restored:
        assert restored.status()["database_integrity"] == "ok"
        sequence_names = [seq["name"] for seq in restored.list_sequences()]
        assert sequence_names == ["Autumn light"]
        assert restored.get_sequence(ids["sequence_id"])["name"] == "Autumn light"


def test_restore_refuses_when_workspace_service_lease_is_held(tmp_path: Path) -> None:
    source_dir = tmp_path / "source"
    _populate_full_workspace(source_dir, tmp_path / "outside")
    backup_path = tmp_path / "backup.tar.gz"
    backup_workspace(source_dir, backup_path)

    live_dir = tmp_path / "live-workspace"
    live_dir.mkdir()
    holder_script = (
        "import sys\n"
        "from pathlib import Path\n"
        "from latent.service_runtime import workspace_service_lease\n"
        "with workspace_service_lease(Path(sys.argv[1])):\n"
        "    print('LOCKED', flush=True)\n"
        "    sys.stdin.readline()\n"
    )
    env = {**os.environ, "PYTHONPATH": str(Path(__file__).parents[1] / "src")}
    holder = subprocess.Popen(
        [sys.executable, "-c", holder_script, str(live_dir)],
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        env=env,
    )
    try:
        assert holder.stdout is not None
        assert holder.stdout.readline().strip() == "LOCKED"

        with pytest.raises(
            ConfigurationError, match="Another Latent service is using this workspace"
        ):
            restore_workspace_backup(backup_path, live_dir, force=True)

        assert not (live_dir / "workspace.sqlite").exists()
    finally:
        if holder.stdin and not holder.stdin.closed:
            holder.stdin.close()
        holder.wait(timeout=5)
        if holder.stdout:
            holder.stdout.close()
        if holder.stderr:
            holder.stderr.close()

    # Once the lease is released, restore succeeds cleanly.
    result = restore_workspace_backup(backup_path, live_dir)
    assert "workspace.sqlite" in result["restored_files"]


def test_restore_leaves_existing_workspace_untouched_when_archive_verification_fails(
    tmp_path: Path,
) -> None:
    source_dir = tmp_path / "source"
    _populate_full_workspace(source_dir, tmp_path / "outside")
    valid_backup = tmp_path / "valid.tar.gz"
    backup_workspace(source_dir, valid_backup)

    tampered = _rewrite_tar(
        valid_backup,
        tmp_path / "tampered.tar.gz",
        mutate_file_bytes={f"{FILES_PREFIX}locations.json": b'{"bad": true}'},
    )

    target_dir = tmp_path / "target"
    with WorkspaceStore(target_dir) as existing:
        seq = existing.create_sequence("Must survive failed restore")

    with pytest.raises(ValueError, match="Size mismatch|SHA-256 mismatch"):
        restore_workspace_backup(tampered, target_dir, force=True)

    with WorkspaceStore(target_dir) as still_intact:
        assert still_intact.get_sequence(seq["id"])["name"] == "Must survive failed restore"


def test_cli_workspace_backup_verify_and_restore_end_to_end(
    tmp_path: Path,
    capsys: pytest.CaptureFixture[str],
) -> None:
    source_dir = tmp_path / "source"
    restored_dir = tmp_path / "restored"
    backup_path = tmp_path / "out" / "latent-backup.tar.gz"
    ids, _ = _populate_full_workspace(source_dir, tmp_path / "outside")

    # 1. workspace-backup --json
    assert (
        main(
            [
                "workspace-backup",
                "--workspace-dir",
                str(source_dir),
                "--output",
                str(backup_path),
                "--json",
            ]
        )
        == 0
    )
    backup_out = json.loads(capsys.readouterr().out)
    assert backup_out["output"] == str(backup_path.resolve())
    assert backup_out["archive_modified"] is False
    assert backup_out["file_count"] == 10

    # 2. workspace-backup-verify --json
    assert main(["workspace-backup-verify", "--input", str(backup_path), "--json"]) == 0
    verify_out = json.loads(capsys.readouterr().out)
    assert verify_out["valid"] is True
    assert verify_out["archive_modified"] is False
    assert len(verify_out["databases_checked"]) == 4

    # 3. workspace-restore --json into fresh dir
    assert (
        main(
            [
                "workspace-restore",
                "--workspace-dir",
                str(restored_dir),
                "--input",
                str(backup_path),
                "--json",
            ]
        )
        == 0
    )
    restore_out = json.loads(capsys.readouterr().out)
    assert restore_out["workspace_dir"] == str(restored_dir.resolve())
    assert restore_out["archive_modified"] is False
    assert "workspace.sqlite" in restore_out["restored_files"]

    # 4. Second workspace-restore without --force fails cleanly with exit code 2 (no traceback)
    exit_code = main(
        [
            "workspace-restore",
            "--workspace-dir",
            str(restored_dir),
            "--input",
            str(backup_path),
        ]
    )
    captured = capsys.readouterr()
    assert exit_code == 2
    assert captured.out == ""
    assert "workspace restore failed" in captured.err
    assert "--force" in captured.err
    assert "Traceback" not in captured.err

    # 5. Second workspace-restore with --force (human-readable output) succeeds
    assert (
        main(
            [
                "workspace-restore",
                "--workspace-dir",
                str(restored_dir),
                "--input",
                str(backup_path),
                "--force",
            ]
        )
        == 0
    )
    human_out = capsys.readouterr().out
    assert "Workspace restored:" in human_out
    assert "Archive modified: no" in human_out

    # 6. workspace-backup-verify on corrupt file fails cleanly with exit code 2
    bad_file = tmp_path / "not-a-backup.tar.gz"
    bad_file.write_bytes(b"not a gzip archive")
    bad_exit = main(["workspace-backup-verify", "--input", str(bad_file)])
    bad_captured = capsys.readouterr()
    assert bad_exit == 2
    assert "workspace backup verification failed" in bad_captured.err
    assert "Traceback" not in bad_captured.err

    # Verify restored DB matches source sequence via existing workspace-status CLI
    assert main(["workspace-status", "--workspace-dir", str(restored_dir), "--json"]) == 0
    status_out = json.loads(capsys.readouterr().out)
    assert status_out["database_integrity"] == "ok"
    assert status_out["sequences"] == 1
    with WorkspaceStore(restored_dir) as ws:
        assert ws.get_sequence(ids["sequence_id"])["name"] == "Autumn light"


def test_backup_empty_workspace_and_reject_symlink_target_on_restore(tmp_path: Path) -> None:
    empty_ws = tmp_path / "empty-ws"
    empty_ws.mkdir()
    backup_path = tmp_path / "empty-backup.tar.gz"

    summary = backup_workspace(empty_ws, backup_path)
    assert summary["file_count"] == 0
    assert summary["total_bytes"] == 0
    assert summary["components"] == []
    assert summary["archive_modified"] is False

    report = verify_workspace_backup(backup_path)
    assert report["valid"] is True
    assert report["file_count"] == 0
    assert report["databases_checked"] == []

    # Populate a real backup and confirm restore refuses a symlinked subdirectory in target.
    source_dir = tmp_path / "source"
    _populate_full_workspace(source_dir, tmp_path / "outside")
    full_backup = tmp_path / "full.tar.gz"
    backup_workspace(source_dir, full_backup)

    symlink_target = tmp_path / "symlink-target"
    symlink_target.mkdir()
    escaped_dir = tmp_path / "escaped"
    escaped_dir.mkdir()
    (symlink_target / "editing").symlink_to(escaped_dir)

    with pytest.raises(ValueError, match="symlink inside workspace"):
        restore_workspace_backup(full_backup, symlink_target, force=True)
    assert not any(escaped_dir.iterdir())

