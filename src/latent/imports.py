"""Explicit folder imports with resumable previews and verified archive copies."""

from __future__ import annotations

import json
import os
import re
import shutil
import sqlite3
import subprocess
import threading
import time
from collections import Counter, deque
from contextlib import contextmanager
from pathlib import Path, PurePosixPath
from uuid import UUID, uuid4

from .archive_copies import ArchiveCopies
from .editing import EditingCloud, file_hashes
from .errors import CloudUnavailableError, ConfigurationError
from .filesystem import filesystem_asset, range_source
from .folder_output import copy_finished_photo, sha256
from .folder_output import destination as copy_destination
from .formats import (
    CAMERA_PICTURE_EXTENSIONS,
    EXPORT_SUFFIX,
    PHOTO_EXTENSIONS,
    RAW_PHOTO_EXTENSIONS,
    SIDECAR_EXTENSIONS,
    is_derivative,
)
from .locations import LocationsStore, check_folder, contained_path, folder_identity, row_asset
from .originals import is_temporary
from .preview import PreviewPipeline
from .sequence_links import filename
from .storage import CacheManager, StateStore
from .workspace import utc_now

NO_PHOTOS = "No supported photos were found in these folders"
SCAN_STOPPED = (
    "The folder scan stopped before it finished. Remove this batch, then add the folders again"
)
# A batch has no inventory until its folder scan finishes.
SCAN_STATUSES = {"scanning", "canceling", "scan_failed"}


# A slow upload is not a failure, so a larger file gets more time for its cloud confirmation.
_CONFIRMATION_BYTES = 32 * 1024 * 1024
# Most of the time for a small preview is the wait for the cloud. Drives limit connections,
# and the viewer needs some as well, so this stays low.
CLOUD_PREVIEW_WORKERS = 2


def move_to_trash(path: Path) -> None:
    """Move one file to the macOS Trash, where the user can still put it back."""
    result = subprocess.run(
        ["/usr/bin/trash", "-s", str(path)], capture_output=True, text=True, timeout=120
    )
    if result.returncode or path.exists():
        reason = re.search(r'Code=-?\d+ "([^"]+)"', result.stderr)
        detail = reason.group(1) if reason else result.stderr.strip() or "no reason given"
        raise ConfigurationError(f"macOS could not move {path.name} to the Trash: {detail}")


class ImportPaused(Exception):
    pass


class CloudConfirmationPending(Exception):
    pass


class ImportManager:
    def __init__(
        self,
        locations: LocationsStore,
        *,
        cloud=None,
        trash=move_to_trash,
        verification_timeout: float = 90,
        verification_interval: float = 3,
    ) -> None:
        self.locations = locations
        self.path = locations.path.parent / "imports.sqlite"
        self.copies = ArchiveCopies(locations.state_dir)
        self.cloud = cloud or EditingCloud()
        self.trash = trash
        self.verification_timeout = verification_timeout
        self.verification_interval = verification_interval
        self.lock = threading.RLock()
        self.stop = threading.Event()
        self.worker: threading.Thread | None = None
        self.active_id: str | None = None
        self.scan_id: str | None = None
        with self._db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS batches (
                    id TEXT PRIMARY KEY, created_at TEXT NOT NULL, revision TEXT NOT NULL,
                    status TEXT NOT NULL, phase TEXT NOT NULL, sources_json TEXT NOT NULL,
                    destination_json TEXT, error TEXT, current_path TEXT NOT NULL DEFAULT '',
                    ignored INTEGER NOT NULL DEFAULT 0,
                    scanned_files INTEGER NOT NULL DEFAULT 0,
                    scanned_photos INTEGER NOT NULL DEFAULT 0
                );
                CREATE TABLE IF NOT EXISTS files (
                    id INTEGER PRIMARY KEY, batch_id TEXT NOT NULL REFERENCES batches(id),
                    source_id TEXT NOT NULL, relative TEXT NOT NULL, name TEXT NOT NULL,
                    extension TEXT NOT NULL, role TEXT NOT NULL, size_bytes INTEGER NOT NULL,
                    mtime_ns INTEGER NOT NULL, asset_id INTEGER, capture_day TEXT,
                    preview_state TEXT NOT NULL DEFAULT 'pending', preview_error TEXT,
                    archive_state TEXT NOT NULL DEFAULT 'pending', archive_error TEXT,
                    archive_relative TEXT, hashes_json TEXT,
                    UNIQUE(batch_id, source_id, relative)
                );
                CREATE INDEX IF NOT EXISTS import_files_batch ON files(batch_id, id);
                CREATE TABLE IF NOT EXISTS import_requests (
                    id TEXT PRIMARY KEY, batch_id TEXT NOT NULL REFERENCES batches(id),
                    paths_json TEXT NOT NULL
                );
            """)
            columns = {row["name"] for row in db.execute("PRAGMA table_info(batches)")}
            for column in ("scanned_files", "scanned_photos"):
                if column not in columns:
                    db.execute(
                        f"ALTER TABLE batches ADD COLUMN {column} INTEGER NOT NULL DEFAULT 0"
                    )
            columns = {row["name"] for row in db.execute("PRAGMA table_info(files)")}
            if "local_state" not in columns:
                db.execute(
                    "ALTER TABLE files ADD COLUMN local_state TEXT NOT NULL DEFAULT 'present'"
                )
                db.execute("ALTER TABLE files ADD COLUMN local_error TEXT")
            # Every file left is still complete, so the user can simply start again.
            db.execute(
                "UPDATE batches SET status='archived',current_path='' WHERE status='releasing'"
            )
            db.execute(
                "UPDATE batches SET status='interrupted', "
                "error='Import interrupted. Resume when the source is available.' "
                "WHERE status IN ('indexing','archiving','verifying')"
            )
            for row in db.execute("SELECT id FROM batches WHERE status='canceling'").fetchall():
                self._discard(db, row["id"])
            db.execute(
                "UPDATE batches SET status='scan_failed',error=?,current_path='' "
                "WHERE status='scanning'",
                (SCAN_STOPPED,),
            )
        self.reconcile_cached_previews()

    @contextmanager
    def _db(self):
        db = sqlite3.connect(self.path, timeout=30)
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        try:
            with db:
                yield db
        finally:
            db.close()

    @property
    def busy(self) -> bool:
        return self.worker is not None and self.worker.is_alive()

    def close(self) -> None:
        self.stop.set()
        if self.worker:
            # A restart reports an unfinished scan, so a slow listing must not delay quitting.
            self.worker.join(timeout=1 if self.scan_id else 35)

    @staticmethod
    def _discard(db: sqlite3.Connection, identifier: str) -> None:
        """Delete a batch whose folder scan did not produce an inventory."""
        db.execute("DELETE FROM import_requests WHERE batch_id=?", (identifier,))
        db.execute("DELETE FROM files WHERE batch_id=?", (identifier,))
        db.execute("DELETE FROM batches WHERE id=?", (identifier,))

    def resolve(self, identifier: str) -> str:
        """The batch a request produced; unchanged folders reopen an earlier batch."""
        with self._db() as db:
            row = db.execute(
                "SELECT batch_id FROM import_requests WHERE id=?", (identifier,)
            ).fetchone()
        return row["batch_id"] if row else identifier

    def _batch(self, identifier: str) -> dict:
        if not isinstance(identifier, str) or str(UUID(identifier)) != identifier:
            raise ValueError("Invalid import ID")
        with self._db() as db:
            row = db.execute("SELECT * FROM batches WHERE id=?", (identifier,)).fetchone()
        if row is None:
            raise KeyError("Import batch not found")
        batch = dict(row)
        batch["sources"] = json.loads(batch.pop("sources_json"))
        batch["destination"] = json.loads(batch.pop("destination_json") or "null")
        return batch

    def files(self, identifier: str) -> list[dict]:
        with self._db() as db:
            return [
                dict(row)
                for row in db.execute(
                    "SELECT * FROM files WHERE batch_id=? ORDER BY id", (identifier,)
                )
            ]

    def asset_ids(self, identifier: str) -> list[int]:
        self._batch(identifier)
        with self._db() as db:
            return [
                row[0]
                for row in db.execute(
                    "SELECT asset_id FROM files WHERE batch_id=? "
                    "AND asset_id IS NOT NULL ORDER BY id",
                    (identifier,),
                )
            ]

    def get(self, identifier: str) -> dict:
        batch = self._batch(identifier)
        items = self.files(identifier)
        photos = [i for i in items if i["role"] == "photo"]
        batch.update(
            file_count=len(items),
            photo_count=len(photos),
            sidecar_count=sum(i["role"] == "sidecar" for i in items),
            paired_count=sum(i["role"] == "pair" for i in items),
            derivative_count=sum(i["role"] == "derivative" for i in items),
            other_count=sum(i["role"] == "other" for i in items),
            bytes_total=sum(i["size_bytes"] for i in items),
            preview_ready=sum(i["preview_state"] == "ready" for i in photos),
            preview_failed=sum(i["preview_state"] == "failed" for i in photos),
            archived=sum(i["archive_state"] == "verified" for i in items),
            skipped=sum(i["archive_state"] == "skipped" for i in items),
            copied=sum(i["archive_state"] == "copied" for i in items),
            archived_bytes=sum(i["size_bytes"] for i in items if i["archive_state"] == "verified"),
            released=sum(i["local_state"] == "released" for i in items),
            released_bytes=sum(i["size_bytes"] for i in items if i["local_state"] == "released"),
            undated=sum(i["role"] == "photo" and not i["capture_day"] for i in items),
            failures=[
                {
                    "name": i["name"],
                    "message": i["archive_error"] or i["preview_error"] or i["local_error"],
                }
                for i in items
                if i["archive_error"] or i["preview_error"] or i["local_error"]
            ][:12],
            extensions=dict(Counter(i["extension"] for i in items)),
        )
        return batch

    def batches(self) -> list[dict]:
        with self._db() as db:
            ids = [row[0] for row in db.execute("SELECT id FROM batches ORDER BY created_at DESC")]
        return [self.get(identifier) for identifier in ids]

    def reconcile_cached_previews(self) -> None:
        """Adopt matching local previews, including work done by the former folder scanner."""
        with self._db() as db:
            identifiers = [
                row[0]
                for row in db.execute(
                    "SELECT id FROM batches WHERE phase='preview' AND status!='indexing'"
                )
            ]
        for identifier in identifiers:
            self._reuse_cached_previews(identifier)

    def _reuse_cached_previews(self, identifier: str) -> None:
        batch = self._batch(identifier)
        sources = {source["id"]: source for source in batch["sources"]}
        pending = [
            item
            for item in self.files(identifier)
            if item["role"] == "photo" and item["preview_state"] in {"pending", "ready"}
        ]
        if not pending:
            return
        ready = []
        unavailable = []
        with StateStore(self.locations.state_dir) as store:
            cache_root = (self.locations.state_dir / "cache").resolve()
            for item in pending:
                if item["preview_state"] == "ready":
                    unavailable.append((item["id"],))
                source = sources[item["source_id"]]
                if self._hidden(store, source, item):
                    continue
                remote_path = str(PurePosixPath(source["logical_root"]) / item["relative"])
                row = store.connection.execute(
                    "SELECT a.*,c.relative_path AS contact_path,c.size_bytes AS contact_bytes "
                    "FROM assets a JOIN cache_entries c ON c.asset_id=a.id "
                    "AND c.variant='contact' AND c.fingerprint=a.fingerprint "
                    "WHERE a.provider=? AND a.remote_path=? AND a.size_bytes=?",
                    (source["provider"], remote_path, item["size_bytes"]),
                ).fetchone()
                if row is None:
                    continue
                hashes = json.loads(row["file_hashes_json"])
                if not source["legacy"] and hashes.get("mtime_ns") != str(item["mtime_ns"]):
                    continue
                path = (cache_root / row["contact_path"]).resolve()
                if not path.is_relative_to(cache_root):
                    continue
                try:
                    if not path.is_file() or path.stat().st_size != row["contact_bytes"]:
                        continue
                except OSError:
                    continue
                ready.append((row["id"], self._capture_day(row["capture_at"]), item["id"]))
                if item["preview_state"] == "ready":
                    unavailable.pop()
        with self._db() as db:
            db.executemany(
                "UPDATE files SET preview_state='pending',asset_id=NULL,capture_day=NULL "
                "WHERE id=?",
                unavailable,
            )
            db.executemany(
                "UPDATE files SET preview_state='ready',preview_error=NULL,asset_id=?,"
                "capture_day=? WHERE id=? AND preview_state='pending'",
                ready,
            )
            remaining = db.execute(
                "SELECT count(*) FROM files WHERE batch_id=? AND role='photo' "
                "AND preview_state NOT IN ('ready','skipped')",
                (identifier,),
            ).fetchone()[0]
            if not remaining:
                db.execute(
                    "UPDATE batches SET status='ready',error=NULL,current_path='' "
                    "WHERE id=? AND phase='preview' AND status!='indexing'",
                    (identifier,),
                )
            elif unavailable:
                db.execute(
                    "UPDATE batches SET status='prepared' WHERE id=? AND phase='preview' "
                    "AND status='ready'",
                    (identifier,),
                )

    @staticmethod
    def _capture_day(value: str | None) -> str | None:
        day = (value or "")[:10].replace(":", "-")
        return day if re.fullmatch(r"\d{4}-\d{2}-\d{2}", day) else None

    def prepare(self, identifier: str, paths: list[str], *, start_previews: bool = False) -> dict:
        """Record the folders, then inventory them on the import worker.

        The batch starts as scanning and becomes prepared once its inventory is complete.
        With start_previews, the worker goes on to build previews, as the legacy folder scan did.
        """
        if not paths or len(paths) > 16 or any(not isinstance(p, str) for p in paths):
            raise ValueError("Choose between one and sixteen source folders")
        if str(UUID(identifier)) != identifier:
            raise ValueError("Invalid import ID")
        with self.locations.lock, self.lock:
            roots = [folder_identity(path) for path in paths]
            normalized = [r["path"] for r in roots]
            if len(set(normalized)) != len(normalized) or any(
                Path(a).is_relative_to(Path(b)) for a in normalized for b in normalized if a != b
            ):
                raise ValueError("Choose distinct source folders that do not contain one another")
            with self._db() as db:
                request = db.execute(
                    "SELECT * FROM import_requests WHERE id=?", (identifier,)
                ).fetchone()
            if request:
                if json.loads(request["paths_json"]) != normalized:
                    raise ValueError("This import request already refers to different folders")
                return self.get(request["batch_id"])
            try:
                existing = self._batch(identifier)
            except KeyError:
                existing = None
            if existing:
                if [s["folder"]["path"] for s in existing["sources"]] != normalized:
                    raise ValueError("This import request already refers to different folders")
                return self.get(identifier)
            if self.busy:
                raise ValueError(
                    "Wait for the folder scan to finish, or cancel it, before adding another batch"
                    if self.scan_id
                    else "Pause the active import before adding another batch"
                )
            sources = []
            for root in roots:
                config = self.locations.update(
                    {
                        "action": "add_source",
                        "path": root["path"],
                        "expected_revision": self.locations.get()["revision"],
                    }
                )
                source = dict(self.locations.source(config["active_source_id"], config))
                source["label"] = filename(source["name"])
                sources.append(source)
            labels = Counter(s["label"].casefold() for s in sources)
            for source in sources:
                if labels[source["label"].casefold()] > 1:
                    source["label"] += "-" + source["id"][:8]
            exclusions = self.locations.exclusions(self.locations.get())
            with self._db() as db:
                db.execute(
                    "INSERT INTO batches(id,created_at,revision,status,phase,sources_json) "
                    "VALUES (?,?,?,'scanning','preview',?)",
                    (identifier, utc_now(), str(uuid4()), json.dumps(sources)),
                )
                db.execute(
                    "INSERT INTO import_requests(id,batch_id,paths_json) VALUES (?,?,?)",
                    (identifier, identifier, json.dumps(normalized)),
                )
            self.stop.clear()
            self.active_id = self.scan_id = identifier
            self.worker = threading.Thread(
                target=self._scan,
                args=(identifier, sources, exclusions, start_previews),
                name="latent-import-scan",
                daemon=True,
            )
            self.worker.start()
            return self.get(identifier)

    def _scan(
        self, identifier: str, sources: list[dict], exclusions: list[Path], start_previews: bool
    ) -> None:
        target = None
        try:
            files, ignored = self._inventory(identifier, sources, exclusions)
            with self.lock:
                self._checkpoint()
                target = self._record_inventory(identifier, sources, files, ignored)
                self.scan_id = None
                if start_previews:
                    self.active_id = target
                    self._update(
                        target, phase="preview", status="indexing", error=None, current_path=""
                    )
        except ImportPaused:
            self._end_scan(identifier)
        except Exception as error:
            self._update(identifier, status="scan_failed", error=str(error), current_path="")
        finally:
            self.scan_id = None
            if target is None or not start_previews:
                self.active_id = None
        if target is not None and start_previews:
            self._run(target, "preview")

    def _inventory(
        self, identifier: str, sources: list[dict], exclusions: list[Path]
    ) -> tuple[list[tuple], int]:
        """List the source folders without holding a lock; a slow cloud listing waits only here."""
        all_files = []
        ignored = photos = 0
        archived_paths = self.copies.paths()
        reported = 0.0

        def report(folder: str, *, force: bool = False) -> None:
            nonlocal reported
            if force or time.monotonic() - reported >= 0.5:
                reported = time.monotonic()
                self._update(
                    identifier,
                    scanned_files=len(all_files),
                    scanned_photos=photos,
                    current_path=folder,
                )

        def walk_error(error):
            raise error

        for source in sources:
            report(source["name"], force=True)
            root = check_folder(source["folder"])
            for directory, names, files in os.walk(root, followlinks=False, onerror=walk_error):
                self._checkpoint()
                folder = str(PurePosixPath(source["name"]) / Path(directory).relative_to(root))
                report(folder, force=True)
                names[:] = sorted(
                    n
                    for n in names
                    if not n.startswith((".", "_"))
                    and n.casefold() != "sequences"
                    and not (Path(directory) / n).is_symlink()
                    and not any((Path(directory) / n).is_relative_to(p) for p in exclusions)
                )
                included = []
                for name in sorted(files):
                    self._checkpoint()
                    path = Path(directory) / name
                    if (
                        name.startswith(".")
                        or path.is_symlink()
                        or str(path) in archived_paths
                        or any(path.is_relative_to(p) for p in exclusions)
                    ):
                        ignored += 1
                        continue
                    info = path.stat()
                    if not path.is_file():
                        continue
                    included.append((path, name, path.suffix.lower().lstrip("."), info))
                # A camera JPEG or HEIF beside a RAW of the same name is the same shot.
                raw_stems = {
                    path.stem.casefold()
                    for path, _, ext, _ in included
                    if ext in RAW_PHOTO_EXTENSIONS
                }
                for path, name, ext, info in included:
                    role = (
                        "pair"
                        if ext in CAMERA_PICTURE_EXTENSIONS and path.stem.casefold() in raw_stems
                        else "derivative"
                        if ext in PHOTO_EXTENSIONS - RAW_PHOTO_EXTENSIONS
                        and is_derivative(path.stem)
                        else "photo"
                        if ext in PHOTO_EXTENSIONS
                        else "sidecar"
                        if ext in SIDECAR_EXTENSIONS
                        else "other"
                    )
                    if role == "photo":
                        photos += 1
                    all_files.append(
                        (
                            identifier,
                            source["id"],
                            path.relative_to(root).as_posix(),
                            name,
                            ext,
                            role,
                            info.st_size,
                            info.st_mtime_ns,
                        )
                    )
                    if len(all_files) > 100_000:
                        raise ValueError("Choose a smaller import batch (at most 100,000 files)")
                    report(folder)
        if not photos:
            raise ValueError(NO_PHOTOS)
        return all_files, ignored

    def _record_inventory(
        self, identifier: str, sources: list[dict], files: list[tuple], ignored: int
    ) -> str:
        """Freeze a finished scan. Unchanged folders reopen their earlier preview batch."""
        source_ids = {source["id"] for source in sources}
        inventory = {tuple(item[1:]) for item in files}
        for previous in self.batches():
            if (
                previous["id"] == identifier
                or previous["status"] in SCAN_STATUSES
                or previous["phase"] != "preview"
                or previous["destination"] is not None
            ):
                continue
            if {source["id"] for source in previous["sources"]} != source_ids:
                continue
            prior_inventory = {
                tuple(
                    item[key]
                    for key in (
                        "source_id",
                        "relative",
                        "name",
                        "extension",
                        "role",
                        "size_bytes",
                        "mtime_ns",
                    )
                )
                for item in self.files(previous["id"])
            }
            if prior_inventory == inventory:
                with self._db() as db:
                    db.execute(
                        "UPDATE import_requests SET batch_id=? WHERE id=?",
                        (previous["id"], identifier),
                    )
                    self._discard(db, identifier)
                self._reuse_cached_previews(previous["id"])
                return previous["id"]
        with self._db() as db:
            db.execute(
                "UPDATE batches SET status='prepared',ignored=?,current_path='',"
                "scanned_files=?,scanned_photos=? WHERE id=?",
                (ignored, len(files), sum(item[5] == "photo" for item in files), identifier),
            )
            db.executemany(
                "INSERT INTO files(batch_id,source_id,relative,name,extension,role,"
                "size_bytes,mtime_ns) VALUES (?,?,?,?,?,?,?,?)",
                files,
            )
        self._reuse_cached_previews(identifier)
        return identifier

    def _end_scan(self, identifier: str) -> None:
        """A canceled scan leaves nothing behind; a scan stopped by quitting explains itself."""
        with self.lock, self._db() as db:
            row = db.execute("SELECT status FROM batches WHERE id=?", (identifier,)).fetchone()
            if row is None:
                return
            if row["status"] == "canceling":
                self._discard(db, identifier)
            else:
                db.execute(
                    "UPDATE batches SET status='scan_failed',error=?,current_path='' WHERE id=?",
                    (SCAN_STOPPED, identifier),
                )

    def _scan_action(self, batch: dict, action: str) -> dict:
        identifier = batch["id"]
        if batch["status"] == "scan_failed":
            if action != "remove":
                raise ValueError(
                    "This folder scan did not finish. Remove this batch, then add the folders again"
                )
        elif action != "cancel":
            raise ValueError("Wait for the folder scan to finish, or cancel it")
        elif self.scan_id == identifier and self.busy:
            self._update(identifier, status="canceling")
            self.stop.set()
            return self.get(identifier)
        # No worker holds this batch any more, so remove it here.
        removed = self.get(identifier)
        with self._db() as db:
            self._discard(db, identifier)
        return {**removed, "status": "removed"}

    def action(self, identifier: str, action: str, revision: str, path: str | None = None) -> dict:
        with self.lock:
            batch = self._batch(identifier)
            if batch["revision"] != revision:
                raise ValueError("Import settings changed. Refresh the batch before continuing")
            if batch["status"] in SCAN_STATUSES:
                return self._scan_action(batch, action)
            if action in {"cancel", "remove"}:
                raise ValueError("Only a folder scan can be canceled or removed")
            if action == "pause":
                if self.active_id == identifier:
                    self.stop.set()
                return self.get(identifier)
            if self.busy:
                if self.active_id == identifier and action in {"start", "resume"}:
                    return self.get(identifier)
                raise ValueError(
                    "Wait for the folder scan to finish, or cancel it, before starting another "
                    "operation"
                    if self.scan_id
                    else "Pause the current import before starting another operation"
                )
            if action == "destination":
                if not isinstance(path, str):
                    raise ValueError("Choose an archive destination folder")
                if any(
                    i["archive_state"] in {"copied", "verified"} for i in self.files(identifier)
                ):
                    raise ValueError(
                        "This batch has already started archiving. Resume its recorded destination"
                    )
                destination = folder_identity(path)
                root = Path(destination["path"])
                for source in batch["sources"]:
                    original = Path(source["folder"]["path"])
                    if root.is_relative_to(original) or original.is_relative_to(root):
                        raise ValueError(
                            "Choose an archive folder separate from the import sources"
                        )
                if any(
                    root.is_relative_to(p) or p.is_relative_to(root)
                    for p in (self.locations.path.parent, self.locations.state_dir)
                ):
                    raise ValueError(
                        "The archive destination must be outside Latent's data folders"
                    )
                self._update(
                    identifier, destination_json=json.dumps(destination), revision=str(uuid4())
                )
                with self._db() as db:
                    db.execute(
                        "UPDATE files SET archive_relative=NULL WHERE batch_id=?", (identifier,)
                    )
                return self.get(identifier)
            if action in {"start", "retry_previews"}:
                phase = "preview"
            elif action == "archive":
                if batch["destination"] is None:
                    raise ValueError("Choose an archive destination first")
                if any(
                    i["role"] == "photo" and i["preview_state"] == "pending"
                    for i in self.files(identifier)
                ):
                    raise ValueError(
                        "Finish generating previews before reviewing the archive destination"
                    )
                check_folder(batch["destination"])
                phase = "archive"
            elif action == "release":
                if batch["status"] != "archived" or not (batch["destination"] or {}).get("cloud"):
                    raise ValueError(
                        "Only originals with a verified cloud copy can leave this Mac. "
                        "Finish the cloud archive first"
                    )
                phase = "release"
            elif action == "resume":
                phase = batch["phase"]
            else:
                raise ValueError("Unknown import action")
            self.stop.clear()
            self.active_id = identifier
            self._update(
                identifier,
                phase="archive" if phase == "release" else phase,
                status={"preview": "indexing", "archive": "archiving"}.get(phase, "releasing"),
                error=None,
                current_path="",
            )
            self.worker = threading.Thread(
                target=self._run, args=(identifier, phase), name="latent-import", daemon=True
            )
            self.worker.start()
            return self.get(identifier)

    def _run(self, identifier: str, phase: str) -> None:
        if phase == "release":
            # The archive stays complete whatever happens here, so the batch stays archived.
            error = None
            try:
                error = self._release(identifier)
            except ImportPaused:
                pass
            except Exception as failure:
                error = str(failure)
            finally:
                self._update(identifier, status="archived", error=error, current_path="")
                self.active_id = None
            return
        try:
            if phase == "preview":
                self._previews(identifier)
                self.reconcile_cached_previews()
            else:
                self._archive(identifier)
        except ImportPaused:
            self._update(identifier, status="paused", error=None, current_path="")
        except CloudConfirmationPending:
            self._update(
                identifier,
                status="waiting_for_cloud",
                error=(
                    "The copy is saved, but cloud confirmation is still pending. "
                    "Resume to verify it."
                ),
            )
        except Exception as error:
            self._update(identifier, status="needs_attention", error=str(error))
        finally:
            self.active_id = None

    def _checkpoint(self) -> None:
        if self.stop.is_set():
            raise ImportPaused()

    def _update(self, identifier: str, **values) -> None:
        with self._db() as db:
            db.execute(
                "UPDATE batches SET " + ",".join(f"{key}=?" for key in values) + " WHERE id=?",
                (*values.values(), identifier),
            )

    def _file_update(self, identifier: int, **values) -> None:
        with self._db() as db:
            db.execute(
                "UPDATE files SET " + ",".join(f"{key}=?" for key in values) + " WHERE id=?",
                (*values.values(), identifier),
            )

    def _source(self, batch: dict, item: dict) -> dict:
        original = next(s for s in batch["sources"] if s["id"] == item["source_id"])
        current = self.locations.source(original["id"], self.locations.get())
        if (current["provider"], current["logical_root"]) != (
            original["provider"],
            original["logical_root"],
        ):
            raise ConfigurationError("The import source identity changed")
        return {**current, "label": original["label"]}

    def _local(self, source: dict, item: dict) -> Path:
        path = contained_path(check_folder(source["folder"]), item["relative"])
        info = path.stat()
        if not path.is_file() or (info.st_size, info.st_mtime_ns) != (
            item["size_bytes"],
            item["mtime_ns"],
        ):
            raise ConfigurationError(
                f"File changed after import review: {item['name']}. "
                "Add a new batch for the changed files"
            )
        return path

    @staticmethod
    def _hidden(store: StateStore, source: dict, item: dict) -> bool:
        return (
            store.connection.execute(
                "SELECT 1 FROM hidden_assets WHERE provider=? AND remote_path=?",
                (source["provider"], str(PurePosixPath(source["logical_root"]) / item["relative"])),
            ).fetchone()
            is not None
        )

    def _previews(self, identifier: str) -> None:
        batch = self._batch(identifier)
        waiting = deque(
            item for item in self.files(identifier)
            if item["role"] == "photo" and item["preview_state"] != "ready"
        )
        in_cloud = any((source.get("folder") or {}).get("cloud") for source in batch["sources"])
        retry: list[dict] = []
        stopped: list[Exception] = []

        def work(again: list[dict] | None) -> None:
            try:
                with StateStore(self.locations.state_dir) as store:
                    pipeline = PreviewPipeline(store, CacheManager(store))
                    while not stopped:
                        self._checkpoint()
                        try:
                            item = waiting.popleft()
                        except IndexError:
                            return
                        self._preview(identifier, batch, item, store, pipeline, again)
            except Exception as error:  # Raised again below, for the whole import.
                stopped.append(error)

        helpers = [
            threading.Thread(target=work, args=(retry,), name="latent-import-preview", daemon=True)
            for _ in range(min(CLOUD_PREVIEW_WORKERS if in_cloud else 1, len(waiting)) - 1)
        ]
        for helper in helpers:
            helper.start()
        work(retry)
        for helper in helpers:
            helper.join()
        # A busy drive can refuse a photo. By now it has had a pause, so ask once more.
        if retry and not stopped:
            waiting.extend(retry)
            work(None)
        if stopped:
            raise stopped[0]
        failed = self.get(identifier)["preview_failed"]
        self._update(
            identifier,
            status="needs_attention" if failed else "ready",
            current_path="",
            error=f"{failed} photos need preview attention. Other photos are available."
            if failed
            else None,
        )

    def _preview(
        self, identifier: str, batch: dict, item: dict, store: StateStore,
        pipeline: PreviewPipeline, again: list[dict] | None,
    ) -> None:
        """Index one photo. A temporary failure goes on the `again` list, if there is one."""
        source = self._source(batch, item)
        if self._hidden(store, source, item):
            self._file_update(item["id"], preview_state="skipped", archive_state="skipped")
            return
        self._update(identifier, current_path=item["name"])
        try:
            self._local(source, item)
            asset = filesystem_asset(source, item["relative"])
            if source["legacy"]:
                existing = store.connection.execute(
                    "SELECT * FROM assets WHERE provider=? AND remote_path=?",
                    (source["provider"], asset.remote_path),
                ).fetchone()
                if existing and existing["size_bytes"] == asset.size_bytes:
                    asset = row_asset(existing)
            result = pipeline.run(range_source(source, asset), reuse_contact=True)
            row = store.connection.execute(
                "SELECT capture_at FROM assets WHERE id=?", (result.asset_id,)
            ).fetchone()
            self._file_update(
                item["id"],
                preview_state="ready",
                preview_error=None,
                asset_id=result.asset_id,
                capture_day=self._capture_day(row[0]),
            )
        except Exception as error:
            in_cloud = bool((source.get("folder") or {}).get("cloud"))
            if again is not None and in_cloud and is_temporary(error):
                again.append(item)
                return
            self._file_update(item["id"], preview_state="failed", preview_error=str(error))

    @staticmethod
    def _companion(item: dict, items: list[dict]) -> dict | None:
        """The file a sidecar, paired camera picture or DxO export is archived beside."""
        if item["role"] not in {"sidecar", "pair", "derivative"}:
            return None
        relative = PurePosixPath(item["relative"])
        candidates = [
            i
            for i in items
            if i["role"] in ({"photo", "pair"} if item["role"] == "sidecar" else {"photo"})
            and i["source_id"] == item["source_id"]
            and PurePosixPath(i["relative"]).parent == relative.parent
        ]
        if item["extension"] == "dop":
            return next(
                (i for i in candidates if i["name"].casefold() == relative.stem.casefold()), None
            )
        # An export belongs to the original it was made from; a video thumbnail has none.
        stem = relative.stem
        if item["role"] == "derivative":
            stem = EXPORT_SUFFIX.sub("", stem)
        return next(
            (
                i
                for i in sorted(
                    candidates,
                    key=lambda i: i["extension"] not in RAW_PHOTO_EXTENSIONS,
                )
                if PurePosixPath(i["relative"]).stem.casefold() == stem.casefold()
            ),
            None,
        )

    def _archive(self, identifier: str) -> None:
        batch = self._batch(identifier)
        destination = batch["destination"]
        if destination is None:
            raise ValueError("Choose an archive destination first")
        root = check_folder(destination)
        # Companions are copied after the file whose archived name they follow.
        order = {"pair": 1, "derivative": 1, "sidecar": 2}
        items = sorted(self.files(identifier), key=lambda i: (order.get(i["role"], 0), i["id"]))
        cloud = destination.get("cloud")
        with StateStore(self.locations.state_dir) as store:
            for item in items:
                self._checkpoint()
                if item["archive_state"] == "verified":
                    continue
                source = self._source(batch, item)
                companion = self._companion(item, items)
                if self._hidden(store, source, companion or item):
                    self._file_update(item["id"], archive_state="skipped", archive_error=None)
                    continue
                self._update(identifier, status="archiving", current_path=item["name"], error=None)
                try:
                    if item["archive_state"] != "copied":
                        local = self._local(source, item)
                        hashes = file_hashes(local)
                        self._checkpoint()
                        self._local(source, item)
                        day = (companion or item)["capture_day"]
                        prefix = f"{day[:4]}/{day}" if day else "Undated"
                        relative = str(PurePosixPath(prefix) / source["label"] / item["relative"])
                        if companion and companion.get("archive_relative"):
                            original = PurePosixPath(companion["archive_relative"])
                            if item["extension"] == "dop":
                                relative = str(original) + ".dop"
                            elif item["role"] == "pair":
                                suffix = PurePosixPath(item["name"]).suffix
                                relative = str(original.with_suffix(suffix))
                            elif item["role"] == "derivative":
                                relative = str(original.parent / item["name"])
                            else:
                                relative = str(original.with_suffix(".xmp"))
                        target = (
                            str(contained_path(root, item["archive_relative"]))
                            if item["archive_relative"]
                            else copy_destination(
                                {"folder": destination, "prefix": ""}, relative, hashes["sha256"]
                            )
                        )
                        relative = Path(target).relative_to(root).as_posix()
                        # Record the destination before publishing so retries reuse it.
                        self._file_update(
                            item["id"],
                            archive_relative=relative,
                            hashes_json=json.dumps(hashes),
                            archive_error=None,
                        )
                        item.update(archive_relative=relative, hashes_json=json.dumps(hashes))
                        # CloudDrive's upload cache and local staging share the Mac's disk budget.
                        if shutil.disk_usage(root).free < item["size_bytes"] + 512 * 1024 * 1024:
                            raise ConfigurationError(
                                "Not enough free space to archive the next file"
                            )
                        if (
                            cloud
                            and shutil.disk_usage(self.locations.state_dir).free
                            < item["size_bytes"] + 1024**3
                        ):
                            raise ConfigurationError(
                                "Free space on this Mac is too low for the cloud upload cache"
                            )
                        copy_finished_photo(
                            local,
                            target,
                            {"folder": destination},
                            hashes["sha256"],
                            checkpoint=self._checkpoint,
                        )
                        self._file_update(item["id"], archive_state="copied")
                        item["archive_state"] = "copied"
                    hashes = json.loads(item["hashes_json"])
                    if cloud:
                        remote = str(PurePosixPath(cloud["remote_path"]) / item["archive_relative"])
                        self._update(identifier, status="verifying")
                        deadline = time.monotonic() + self.verification_timeout * (
                            1 + item["size_bytes"] / _CONFIRMATION_BYTES
                        )
                        while not self.cloud.verified(remote, item["size_bytes"], hashes):
                            self._checkpoint()
                            if time.monotonic() >= deadline:
                                raise CloudConfirmationPending()
                            if self.stop.wait(
                                min(self.verification_interval, max(0, deadline - time.monotonic()))
                            ):
                                raise ImportPaused()
                    elif (
                        sha256(contained_path(check_folder(destination), item["archive_relative"]))
                        != hashes["sha256"]
                    ):
                        raise ConfigurationError("The archive copy changed before verification")
                    self._checkpoint()
                    if item["asset_id"] is not None:
                        row = store.connection.execute(
                            "SELECT * FROM assets WHERE id=?", (item["asset_id"],)
                        ).fetchone()
                        asset = row_asset(row)
                    else:
                        # Sidecars retain logical source paths too, enabling later editing recovery.
                        logical = str(PurePosixPath(source["logical_root"]) / item["relative"])
                        from .models import RemoteAsset

                        asset = RemoteAsset(
                            source["provider"],
                            logical,
                            logical,
                            item["name"],
                            item["size_bytes"],
                            file_hashes=hashes,
                        )
                    self.copies.register(asset, destination, item["archive_relative"], hashes)
                    self._file_update(item["id"], archive_state="verified", archive_error=None)
                    item["archive_state"] = "verified"
                except (ImportPaused, CloudConfirmationPending):
                    raise
                except Exception as error:
                    self._file_update(item["id"], archive_error=str(error))
                    raise
            self._update(identifier, status="archived", current_path="", error=None)

    def _release(self, identifier: str) -> str | None:
        """Move local originals to the Trash, each one only after its cloud copy is checked again.

        A photo and its companions leave together, or all of them stay.
        """
        batch = self._batch(identifier)
        items = self.files(identifier)
        groups: dict[int, list[dict]] = {}
        for item in items:
            companion = self._companion(item, items)
            # An edit of a paired JPEG follows the JPEG, which follows its RAW.
            if companion is not None:
                companion = self._companion(companion, items) or companion
            groups.setdefault((companion or item)["id"], []).append(item)
        listed = {(i["source_id"], i["relative"].casefold()) for i in items}
        kept = 0
        for group in groups.values():
            self._checkpoint()
            waiting = [i for i in group if i["local_state"] != "released"]
            if not waiting or any(i["archive_state"] == "skipped" for i in group):
                continue
            self._update(identifier, current_path=waiting[0]["name"])
            try:
                paths = [self._releasable(batch, item, listed) for item in waiting]
            except CloudUnavailableError:
                raise
            except ConfigurationError as error:
                kept += len(waiting)
                self._file_update(waiting[0]["id"], local_error=str(error))
                continue
            self._checkpoint()
            for item, path in zip(waiting, paths, strict=True):
                if path is not None:
                    self._local(self._source(batch, item), item)
                    self.trash(path)
                self._file_update(item["id"], local_state="released", local_error=None)
        if kept:
            return (
                f"{kept} {'file stays' if kept == 1 else 'files stay'} on this Mac, because the "
                "cloud copy does not hold exactly what is here"
            )
        return None

    def _releasable(self, batch: dict, item: dict, listed: set[tuple[str, str]]) -> Path | None:
        """The local file whose bytes the cloud holds, or nothing when the user removed it."""
        source = self._source(batch, item)
        root = check_folder(source["folder"])
        path = contained_path(root, item["relative"])
        relative = PurePosixPath(item["relative"])
        logical = str(PurePosixPath(source["logical_root"]) / relative)
        remote = str(
            PurePosixPath(batch["destination"]["cloud"]["remote_path"]) / item["archive_relative"]
        )
        receipt = self.copies.get(source["provider"], logical)
        if receipt is None or receipt["cloud_path"] != remote:
            raise ConfigurationError("The record of the cloud copy is missing")
        hashes = json.loads(item["hashes_json"])
        if path.exists():
            self._local(source, item)
            for name in (f"{relative.name}.dop", f"{relative.stem}.xmp"):
                sidecar = relative.with_name(name)
                key = (item["source_id"], str(sidecar).casefold())
                if key not in listed and contained_path(root, str(sidecar)).exists():
                    raise ConfigurationError(f"{name} is newer than the archive")
            if file_hashes(path) != hashes:
                raise ConfigurationError("The file changed after it was archived")
        try:
            confirmed = self.cloud.verified(remote, item["size_bytes"], hashes)
        except Exception as error:  # One answer covers every file: nothing can be checked now.
            raise CloudUnavailableError(
                f"The other originals stay on this Mac. {error}"
            ) from error
        if not confirmed:
            raise ConfigurationError("The cloud copy could not be confirmed")
        return path if path.exists() else None
