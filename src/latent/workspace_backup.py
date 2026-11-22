"""Durable, verified, atomic full-workspace backup and restore."""

from __future__ import annotations

import hashlib
import io
import json
import os
import re
import sqlite3
import stat
import tarfile
import tempfile
from pathlib import Path, PurePosixPath
from typing import Any

from . import __version__
from .service_runtime import workspace_service_lease
from .workspace import utc_now

WORKSPACE_BACKUP_FORMAT = "latent-workspace-backup-v1"
WORKSPACE_BACKUP_SCHEMA_VERSION = 1
MANIFEST_MEMBER = "backup-manifest.json"
FILES_PREFIX = "files/"

WORKSPACE_SQLITE_FILES: tuple[str, ...] = (
    "workspace.sqlite",
    "timelapse.sqlite",
    "imports.sqlite",
    "search-history.sqlite",
)
SQLITE_SIDECAR_SUFFIXES: tuple[str, ...] = ("-wal", "-shm", "-journal")
_SQLITE_HEADER_MAGIC = b"SQLite format 3\x00"
_SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
_MAX_MANIFEST_BYTES = 16 * 1024 * 1024
_COPY_CHUNK_BYTES = 256 * 1024
_MANIFEST_KEYS = frozenset(
    {"format", "schema_version", "created_at", "latent_version", "entries"}
)
_ENTRY_KEYS = frozenset({"path", "kind", "size_bytes", "sha256"})


def backup_workspace(workspace_dir: Path, output_path: Path) -> dict[str, Any]:
    """Snapshot all durable workspace stores into an atomic, verified .tar.gz archive."""
    source_dir = workspace_dir.expanduser().resolve()
    if not source_dir.exists() or not source_dir.is_dir():
        raise ValueError(f"Workspace directory does not exist: {source_dir}")

    destination = output_path.expanduser().resolve()
    if destination.exists() and destination.is_dir():
        raise ValueError(f"Backup output path is a directory: {destination}")

    discovered = _discover_durable_files(source_dir)
    created_at = utc_now()

    with tempfile.TemporaryDirectory(prefix="latent-backup-") as temp_root:
        staging_files = Path(temp_root) / "files"
        staging_files.mkdir(mode=0o700, parents=True, exist_ok=True)

        entries: list[dict[str, Any]] = []
        components: set[str] = set()

        for rel_path, kind, abs_path in discovered:
            staged_path = staging_files / rel_path
            staged_path.parent.mkdir(parents=True, exist_ok=True)
            if kind == "sqlite":
                _snapshot_sqlite(abs_path, staged_path, rel_path)
            else:
                _copy_regular_file(abs_path, staged_path)
                _verify_json_file(staged_path, rel_path)
            os.chmod(staged_path, 0o600)
            size_bytes, digest = _hash_file(staged_path)
            entries.append(
                {
                    "path": rel_path,
                    "kind": kind,
                    "size_bytes": size_bytes,
                    "sha256": digest,
                }
            )
            components.add(_component_for_path(rel_path))

        manifest = {
            "format": WORKSPACE_BACKUP_FORMAT,
            "schema_version": WORKSPACE_BACKUP_SCHEMA_VERSION,
            "created_at": created_at,
            "latent_version": __version__,
            "entries": entries,
        }
        manifest_bytes = json.dumps(
            manifest, ensure_ascii=False, indent=2, sort_keys=True
        ).encode("utf-8")

        _write_backup_archive_atomic(destination, manifest_bytes, staging_files, entries)

    return {
        "format": WORKSPACE_BACKUP_FORMAT,
        "schema_version": WORKSPACE_BACKUP_SCHEMA_VERSION,
        "created_at": created_at,
        "latent_version": __version__,
        "workspace_dir": str(source_dir),
        "output": str(destination),
        "archive_size_bytes": destination.stat().st_size,
        "file_count": len(entries),
        "total_bytes": sum(int(entry["size_bytes"]) for entry in entries),
        "components": sorted(components),
        "entries": entries,
        "archive_modified": False,
    }


def verify_workspace_backup(archive_path: Path) -> dict[str, Any]:
    """Validate a workspace backup archive without modifying any workspace."""
    with tempfile.TemporaryDirectory(prefix="latent-verify-") as temp_root:
        return _extract_and_verify_backup(archive_path, Path(temp_root))


def restore_workspace_backup(
    archive_path: Path,
    workspace_dir: Path,
    *,
    force: bool = False,
) -> dict[str, Any]:
    """Verify and atomically restore a workspace backup archive into workspace_dir."""
    archive = archive_path.expanduser().resolve()
    target_dir = workspace_dir.expanduser().resolve()
    if target_dir.exists() and not target_dir.is_dir():
        raise ValueError(f"Workspace path is not a directory: {target_dir}")

    with workspace_service_lease(target_dir), tempfile.TemporaryDirectory(
        prefix="latent-restore-"
    ) as temp_root:
        staging_root = Path(temp_root)
        verification = _extract_and_verify_backup(archive, staging_root)

        existing = _discover_durable_files(target_dir)
        if existing and not force:
            raise ValueError(
                "Target workspace already contains durable files; pass --force to overwrite them."
            )

        entries: list[dict[str, Any]] = verification["entries"]
        restored_rel_paths = {str(entry["path"]) for entry in entries}

        # Validate every destination path inside target_dir has no symlink components.
        for entry in entries:
            _ensure_no_symlinks_under(target_dir, str(entry["path"]))

        staged_replacements: list[tuple[Path, Path]] = []
        touched_dirs: set[Path] = {target_dir}

        try:
            # Phase 1: stage all restored files durably on the target filesystem before
            # replacing or removing any existing durable files.
            for entry in entries:
                rel_path = str(entry["path"])
                staged_source = staging_root / "files" / rel_path
                dest_path = target_dir / rel_path
                dest_path.parent.mkdir(parents=True, exist_ok=True)
                _ensure_no_symlinks_under(target_dir, rel_path)
                temp_dest = _stage_file_in_dir(staged_source, dest_path)
                staged_replacements.append((temp_dest, dest_path))
                touched_dirs.add(dest_path.parent)

            # Phase 2: remove stale SQLite sidecars before replacing DB files so old WAL
            # frames can never be replayed onto newly restored databases.
            _remove_sqlite_sidecars(target_dir)

            # Phase 3: atomically move each staged file into place.
            for idx, (temp_dest, dest_path) in enumerate(staged_replacements):
                os.replace(temp_dest, dest_path)
                staged_replacements[idx] = (dest_path, dest_path)

            # Phase 4: when overwriting an existing workspace, remove stale durable files
            # that are not present in the backup snapshot (never touching .service.lock).
            removed_files: list[str] = []
            if force:
                for rel_path, _kind, abs_path in existing:
                    if rel_path not in restored_rel_paths and abs_path.exists():
                        abs_path.unlink()
                        removed_files.append(rel_path)
                        touched_dirs.add(abs_path.parent)
                _prune_empty_workspace_subdirs(target_dir)

            _remove_sqlite_sidecars(target_dir)

            for directory in sorted(touched_dirs):
                if directory.exists() and directory.is_dir():
                    _fsync_dir(directory)
        finally:
            for temp_dest, dest_path in staged_replacements:
                if temp_dest != dest_path and temp_dest.exists():
                    temp_dest.unlink()

    return {
        "archive": str(archive),
        "workspace_dir": str(target_dir),
        "format": verification["format"],
        "schema_version": verification["schema_version"],
        "created_at": verification["created_at"],
        "restored_files": [str(entry["path"]) for entry in entries],
        "removed_files": sorted(removed_files),
        "file_count": len(entries),
        "total_bytes": verification["total_bytes"],
        "components": verification["components"],
        "databases_checked": verification["databases_checked"],
        "archive_modified": False,
    }


def _extract_and_verify_backup(archive_path: Path, staging_root: Path) -> dict[str, Any]:
    archive = archive_path.expanduser().resolve()
    if not archive.exists() or not archive.is_file():
        raise ValueError(f"Backup archive not found: {archive}")

    try:
        with tarfile.open(archive, mode="r:gz") as tar:
            return _extract_and_verify_tar(tar, archive, staging_root)
    except (tarfile.TarError, OSError, EOFError) as error:
        raise ValueError(f"Invalid backup archive: {error}") from error


def _extract_and_verify_tar(
    tar: tarfile.TarFile, archive: Path, staging_root: Path
) -> dict[str, Any]:
    members = tar.getmembers()

    by_name: dict[str, tarfile.TarInfo] = {}
    for member in members:
        _validate_tar_member(member, by_name)
        by_name[member.name] = member

    manifest_member = by_name.get(MANIFEST_MEMBER)
    if manifest_member is None:
        raise ValueError(f"Backup archive is missing {MANIFEST_MEMBER}")
    if manifest_member.size > _MAX_MANIFEST_BYTES:
        raise ValueError("Backup manifest exceeds maximum allowed size")

    manifest_stream = tar.extractfile(manifest_member)
    if manifest_stream is None:
        raise ValueError(f"Unable to read {MANIFEST_MEMBER} from backup archive")
    manifest_raw = manifest_stream.read(_MAX_MANIFEST_BYTES + 1)
    if len(manifest_raw) > _MAX_MANIFEST_BYTES:
        raise ValueError("Backup manifest exceeds maximum allowed size")

    manifest = _parse_and_validate_manifest(manifest_raw)
    entries: list[dict[str, Any]] = manifest["entries"]

    expected_members = {f"{FILES_PREFIX}{entry['path']}" for entry in entries}
    actual_file_members = set(by_name) - {MANIFEST_MEMBER}

    missing = sorted(expected_members - actual_file_members)
    if missing:
        raise ValueError(
            f"Backup archive is missing files listed in manifest: {', '.join(missing)}"
        )
    unexpected = sorted(actual_file_members - expected_members)
    if unexpected:
        raise ValueError(
            f"Backup archive contains unexpected files not in manifest: {', '.join(unexpected)}"
        )

    staging_files = (staging_root / "files").resolve()
    staging_files.mkdir(mode=0o700, parents=True, exist_ok=True)

    databases_checked: list[str] = []
    components: set[str] = set()

    for entry in entries:
        rel_path = str(entry["path"])
        member_name = f"{FILES_PREFIX}{rel_path}"
        member = by_name[member_name]
        target = (staging_files / rel_path).resolve()
        if not target.is_relative_to(staging_files):
            raise ValueError(f"Backup entry escapes staging root: {rel_path}")
        target.parent.mkdir(parents=True, exist_ok=True)

        stream = tar.extractfile(member)
        if stream is None:
            raise ValueError(f"Unable to extract member from archive: {member_name}")
        size_bytes, digest = _extract_stream_with_hash(stream, target)
        if size_bytes != entry["size_bytes"]:
            raise ValueError(
                f"Size mismatch for {rel_path}: expected {entry['size_bytes']} bytes, "
                f"got {size_bytes} bytes"
            )
        if digest != entry["sha256"]:
            raise ValueError(f"SHA-256 mismatch for {rel_path}")

        if entry["kind"] == "sqlite":
            _verify_sqlite_file(target, rel_path)
            databases_checked.append(rel_path)
        else:
            _verify_json_file(target, rel_path)

        components.add(_component_for_path(rel_path))

    return {
        "valid": True,
        "format": manifest["format"],
        "schema_version": manifest["schema_version"],
        "created_at": manifest["created_at"],
        "latent_version": manifest["latent_version"],
        "archive": str(archive),
        "file_count": len(entries),
        "total_bytes": sum(int(entry["size_bytes"]) for entry in entries),
        "components": sorted(components),
        "entries": entries,
        "databases_checked": sorted(databases_checked),
        "archive_modified": False,
    }


def _validate_tar_member(
    member: tarfile.TarInfo, seen: dict[str, tarfile.TarInfo]
) -> None:
    name = member.name
    if not name or "\x00" in name or "\\" in name:
        raise ValueError(f"Backup archive contains invalid member path: {name!r}")
    if name.startswith("/") or name.startswith("~"):
        raise ValueError(f"Backup archive contains forbidden absolute path: {name}")

    parts = name.split("/")
    if any(part in ("", ".", "..") for part in parts):
        raise ValueError(f"Backup archive contains forbidden path traversal: {name}")

    if name in seen:
        raise ValueError(f"Backup archive contains duplicate member: {name}")

    if member.issym():
        raise ValueError(f"Backup archive contains forbidden symlink: {name}")
    if member.islnk():
        raise ValueError(f"Backup archive contains forbidden hardlink: {name}")
    if member.isdev() or member.ischr() or member.isblk() or member.isfifo():
        raise ValueError(f"Backup archive contains forbidden device or special file: {name}")
    if not member.isreg():
        raise ValueError(f"Backup archive contains unsupported non-file member: {name}")
    if member.size < 0:
        raise ValueError(f"Backup archive contains negative member size: {name}")

    if name != MANIFEST_MEMBER and not name.startswith(FILES_PREFIX):
        raise ValueError(f"Backup archive contains unexpected member: {name}")


def _parse_and_validate_manifest(raw: bytes) -> dict[str, Any]:
    try:
        payload = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ValueError(f"Invalid backup manifest JSON: {error}") from error

    if not isinstance(payload, dict):
        raise ValueError("Backup manifest root must be a JSON object")
    if set(payload.keys()) != _MANIFEST_KEYS:
        raise ValueError("Backup manifest schema has unexpected or missing keys")
    if payload["format"] != WORKSPACE_BACKUP_FORMAT:
        raise ValueError(f"Unsupported backup format: {payload['format']!r}")
    schema_version = payload["schema_version"]
    if (
        isinstance(schema_version, bool)
        or not isinstance(schema_version, int)
        or schema_version != WORKSPACE_BACKUP_SCHEMA_VERSION
    ):
        raise ValueError(f"Unsupported backup schema version: {schema_version!r}")

    for field in ("created_at", "latent_version"):
        value = payload[field]
        if not isinstance(value, str) or not value.strip():
            raise ValueError(f"Backup manifest {field} must be a non-empty string")

    raw_entries = payload["entries"]
    if not isinstance(raw_entries, list):
        raise ValueError("Backup manifest entries must be a list")

    validated_entries: list[dict[str, Any]] = []
    seen_paths: set[str] = set()
    for raw_entry in raw_entries:
        if not isinstance(raw_entry, dict) or set(raw_entry.keys()) != _ENTRY_KEYS:
            raise ValueError("Backup manifest entry has invalid schema")
        rel_path = raw_entry["path"]
        if not isinstance(rel_path, str):
            raise ValueError("Backup manifest entry path must be a string")
        expected_kind = _classify_workspace_path(rel_path)
        if expected_kind is None:
            raise ValueError(f"Backup manifest contains disallowed workspace path: {rel_path}")
        if rel_path in seen_paths:
            raise ValueError(f"Backup manifest contains duplicate entry path: {rel_path}")
        seen_paths.add(rel_path)

        kind = raw_entry["kind"]
        if kind != expected_kind:
            raise ValueError(
                f"Backup manifest kind mismatch for {rel_path}: "
                f"expected {expected_kind!r}, got {kind!r}"
            )
        size_bytes = raw_entry["size_bytes"]
        if isinstance(size_bytes, bool) or not isinstance(size_bytes, int) or size_bytes < 0:
            raise ValueError(f"Backup manifest size_bytes invalid for {rel_path}")
        digest = raw_entry["sha256"]
        if not isinstance(digest, str) or not _SHA256_RE.match(digest):
            raise ValueError(f"Backup manifest sha256 invalid for {rel_path}")

        validated_entries.append(
            {
                "path": rel_path,
                "kind": kind,
                "size_bytes": size_bytes,
                "sha256": digest,
            }
        )

    return {
        "format": payload["format"],
        "schema_version": schema_version,
        "created_at": payload["created_at"],
        "latent_version": payload["latent_version"],
        "entries": validated_entries,
    }


def _classify_workspace_path(rel_path: str) -> str | None:
    if not rel_path or "\x00" in rel_path or "\\" in rel_path:
        return None
    if rel_path.startswith("/") or rel_path.startswith("~"):
        return None
    parts = rel_path.split("/")
    if any(part in ("", ".", "..") or part.startswith(".") for part in parts):
        return None
    filename = parts[-1]
    if _is_ignored_filename(filename):
        return None

    if len(parts) == 1:
        if filename in WORKSPACE_SQLITE_FILES:
            return "sqlite"
        if filename == "locations.json":
            return "json"
        return None

    if parts[0] == "trash":
        if len(parts) == 2 and filename.endswith(".json"):
            return "json"
        return None

    if parts[0] in ("editing", "embedding-runs"):
        if len(parts) >= 2 and filename.endswith(".json"):
            return "json"
        return None

    return None


def _is_ignored_filename(name: str) -> bool:
    return (
        not name
        or name.startswith(".")
        or name.endswith(".tmp")
        or name.endswith(".partial")
        or any(name.endswith(suffix) for suffix in SQLITE_SIDECAR_SUFFIXES)
    )


def _component_for_path(rel_path: str) -> str:
    parts = PurePosixPath(rel_path).parts
    if len(parts) == 1:
        name = parts[0]
        if name.endswith(".sqlite"):
            return name[: -len(".sqlite")]
        if name.endswith(".json"):
            return name[: -len(".json")]
        return name
    return parts[0]


def _discover_durable_files(workspace_dir: Path) -> list[tuple[str, str, Path]]:
    found: dict[str, tuple[str, Path]] = {}

    # Top-level SQLite databases and locations.json.
    for filename in (*WORKSPACE_SQLITE_FILES, "locations.json"):
        candidate = workspace_dir / filename
        if _is_regular_file(candidate):
            kind = _classify_workspace_path(filename)
            if kind is not None:
                found[filename] = (kind, candidate)

    # trash/*.json (single level).
    trash_dir = workspace_dir / "trash"
    if _is_real_dir(trash_dir):
        for child in sorted(trash_dir.iterdir(), key=lambda p: p.name):
            if not _is_regular_file(child):
                continue
            rel = f"trash/{child.name}"
            kind = _classify_workspace_path(rel)
            if kind is not None:
                found[rel] = (kind, child)

    # editing/**/*.json and embedding-runs/**/*.json (recursive, never following symlinks).
    for dirname in ("editing", "embedding-runs"):
        subdir = workspace_dir / dirname
        if not _is_real_dir(subdir):
            continue
        for dirpath, dirnames, filenames in os.walk(subdir, followlinks=False):
            current = Path(dirpath)
            # Prune hidden and symlinked directories in-place.
            dirnames[:] = sorted(
                d
                for d in dirnames
                if not d.startswith(".") and _is_real_dir(current / d)
            )
            for filename in sorted(filenames):
                candidate = current / filename
                if not _is_regular_file(candidate):
                    continue
                rel = candidate.relative_to(workspace_dir).as_posix()
                kind = _classify_workspace_path(rel)
                if kind is not None:
                    found[rel] = (kind, candidate)

    return [(rel, kind, path) for rel, (kind, path) in sorted(found.items())]


def _is_regular_file(path: Path) -> bool:
    try:
        mode = path.lstat().st_mode
    except OSError:
        return False
    return stat.S_ISREG(mode)


def _is_real_dir(path: Path) -> bool:
    try:
        mode = path.lstat().st_mode
    except OSError:
        return False
    return stat.S_ISDIR(mode)


def _snapshot_sqlite(source: Path, destination: Path, rel_path: str) -> None:
    try:
        with source.open("rb") as handle:
            header = handle.read(len(_SQLITE_HEADER_MAGIC))
    except OSError as error:
        raise ValueError(f"Unable to read SQLite database {rel_path}: {error}") from error
    if header != _SQLITE_HEADER_MAGIC:
        raise ValueError(f"SQLite backup failed for {rel_path}: invalid SQLite header")

    destination.parent.mkdir(parents=True, exist_ok=True)
    source_conn: sqlite3.Connection | None = None
    dest_conn: sqlite3.Connection | None = None
    try:
        source_conn = sqlite3.connect(source, timeout=5)
        source_conn.execute("PRAGMA busy_timeout=5000")
        source_conn.execute("PRAGMA query_only=ON")
        dest_conn = sqlite3.connect(destination)
        source_conn.backup(dest_conn)
        _check_sqlite_integrity(dest_conn, rel_path)
    except sqlite3.DatabaseError as error:
        raise ValueError(f"SQLite backup failed for {rel_path}: {error}") from error
    finally:
        if dest_conn is not None:
            dest_conn.close()
        if source_conn is not None:
            source_conn.close()


def _verify_sqlite_file(path: Path, rel_path: str) -> None:
    try:
        with path.open("rb") as handle:
            header = handle.read(len(_SQLITE_HEADER_MAGIC))
    except OSError as error:
        raise ValueError(f"Unable to read SQLite database {rel_path}: {error}") from error
    if header != _SQLITE_HEADER_MAGIC:
        raise ValueError(f"SQLite integrity check failed for {rel_path}: invalid SQLite header")

    conn: sqlite3.Connection | None = None
    try:
        conn = sqlite3.connect(path.as_uri() + "?mode=ro", uri=True)
        _check_sqlite_integrity(conn, rel_path)
    except sqlite3.DatabaseError as error:
        raise ValueError(f"SQLite integrity check failed for {rel_path}: {error}") from error
    finally:
        if conn is not None:
            conn.close()


def _check_sqlite_integrity(conn: sqlite3.Connection, rel_path: str) -> None:
    rows = conn.execute("PRAGMA integrity_check").fetchall()
    messages = [str(row[0]) for row in rows]
    if messages != ["ok"]:
        detail = "; ".join(messages) if messages else "empty integrity_check result"
        raise ValueError(f"SQLite integrity check failed for {rel_path}: {detail}")


def _verify_json_file(path: Path, rel_path: str) -> None:
    try:
        json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as error:
        raise ValueError(f"Invalid JSON in {rel_path}: {error}") from error


def _copy_regular_file(source: Path, destination: Path) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    with source.open("rb") as src, destination.open("wb") as dst:
        while chunk := src.read(_COPY_CHUNK_BYTES):
            dst.write(chunk)


def _hash_file(path: Path) -> tuple[int, str]:
    hasher = hashlib.sha256()
    total = 0
    with path.open("rb") as handle:
        while chunk := handle.read(_COPY_CHUNK_BYTES):
            total += len(chunk)
            hasher.update(chunk)
    return total, hasher.hexdigest()


def _extract_stream_with_hash(stream: Any, destination: Path) -> tuple[int, str]:
    hasher = hashlib.sha256()
    total = 0
    try:
        with destination.open("wb") as handle:
            os.chmod(destination, 0o600)
            while chunk := stream.read(_COPY_CHUNK_BYTES):
                total += len(chunk)
                hasher.update(chunk)
                handle.write(chunk)
    except (tarfile.TarError, OSError, EOFError) as error:
        raise ValueError(f"Failed to extract backup file {destination.name}: {error}") from error
    return total, hasher.hexdigest()


def _write_backup_archive_atomic(
    destination: Path,
    manifest_bytes: bytes,
    staging_files: Path,
    entries: list[dict[str, Any]],
) -> None:
    destination.parent.mkdir(parents=True, exist_ok=True)
    temporary_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="wb",
            dir=destination.parent,
            prefix=f".{destination.name}.",
            suffix=".tmp",
            delete=False,
        ) as handle:
            temporary_path = Path(handle.name)
            os.chmod(temporary_path, 0o600)
            with tarfile.open(fileobj=handle, mode="w:gz") as tar:
                manifest_info = tarfile.TarInfo(name=MANIFEST_MEMBER)
                manifest_info.size = len(manifest_bytes)
                manifest_info.mode = 0o600
                manifest_info.uid = 0
                manifest_info.gid = 0
                manifest_info.uname = ""
                manifest_info.gname = ""
                tar.addfile(manifest_info, io.BytesIO(manifest_bytes))

                for entry in entries:
                    rel_path = str(entry["path"])
                    staged_path = staging_files / rel_path
                    info = tarfile.TarInfo(name=f"{FILES_PREFIX}{rel_path}")
                    info.size = int(entry["size_bytes"])
                    info.mode = 0o600
                    info.uid = 0
                    info.gid = 0
                    info.uname = ""
                    info.gname = ""
                    with staged_path.open("rb") as payload_handle:
                        tar.addfile(info, payload_handle)
            handle.flush()
            os.fsync(handle.fileno())

        os.replace(temporary_path, destination)
        _fsync_dir(destination.parent)
    finally:
        if temporary_path is not None and temporary_path.exists():
            temporary_path.unlink()


def _stage_file_in_dir(source: Path, destination: Path) -> Path:
    temporary_path: Path | None = None
    try:
        with tempfile.NamedTemporaryFile(
            mode="wb",
            dir=destination.parent,
            prefix=f".{destination.name}.",
            suffix=".restore.tmp",
            delete=False,
        ) as handle:
            temporary_path = Path(handle.name)
            os.chmod(temporary_path, 0o600)
            with source.open("rb") as src:
                while chunk := src.read(_COPY_CHUNK_BYTES):
                    handle.write(chunk)
            handle.flush()
            os.fsync(handle.fileno())
        return temporary_path
    except BaseException:
        if temporary_path is not None and temporary_path.exists():
            temporary_path.unlink()
        raise


def _ensure_no_symlinks_under(root: Path, rel_path: str) -> None:
    current = root
    for part in PurePosixPath(rel_path).parts:
        current = current / part
        if current.is_symlink():
            raise ValueError(f"Refusing to restore through symlink inside workspace: {rel_path}")


def _remove_sqlite_sidecars(workspace_dir: Path) -> None:
    for db_name in WORKSPACE_SQLITE_FILES:
        for suffix in SQLITE_SIDECAR_SUFFIXES:
            sidecar = workspace_dir / f"{db_name}{suffix}"
            if sidecar.exists() and not sidecar.is_symlink() and sidecar.is_file():
                sidecar.unlink()


def _prune_empty_workspace_subdirs(workspace_dir: Path) -> None:
    for dirname in ("editing", "embedding-runs"):
        root = workspace_dir / dirname
        if not _is_real_dir(root):
            continue
        for dirpath, _dirnames, _filenames in os.walk(root, topdown=False, followlinks=False):
            current = Path(dirpath)
            if current == root:
                continue
            try:
                if not any(current.iterdir()):
                    current.rmdir()
            except OSError:
                pass


def _fsync_dir(directory: Path) -> None:
    descriptor = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)
