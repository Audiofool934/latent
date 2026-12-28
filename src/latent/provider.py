"""Read-only byte-range providers for archived media."""

from __future__ import annotations

import plistlib
import re
import threading
import time
from collections.abc import Iterator, Mapping
from contextlib import contextmanager
from pathlib import Path, PurePosixPath
from typing import Any, Protocol
from urllib.error import HTTPError
from urllib.parse import urlsplit
from urllib.request import Request, urlopen

from .errors import ArchiveSafetyError, CloudUnavailableError, ConfigurationError
from .models import DirectoryListing, RemoteAsset

DEFAULT_CLOUDDRIVE_ENDPOINT = "127.0.0.1:29798"
DEFAULT_CLOUDDRIVE_PLIST = Path.home() / (
    "Library/Group Containers/"
    "group.com.clouddrive2.CloudDrive2/Library/Preferences/"
    "group.com.clouddrive2.CloudDrive2.plist"
)
# A cold request to a cloud provider waits several seconds, and longer behind other requests.
RPC_TIMEOUT_SECONDS = 60.0
# Cloud links stay valid for minutes. Keep one for less time when CloudDrive reports no expiry.
_LINK_SECONDS = 120.0
_LINK_MARGIN_SECONDS = 30.0
# A 403 can mean an expired link or too many connections. `_renew` decides which one is likely.
_YOUNG_LINK_SECONDS = 60.0
_LINK_GONE = {401, 404, 410}
_BUSY = {403, 429, 500, 502, 503, 504}
_BUSY_WAITS = (1.0, 2.0, 4.0)
STREAM_PIECE = 256 * 1024
_GOOGLE_SIZE = re.compile(r"=s\d+$")
_CONTENT_RANGE = re.compile(r"^bytes (\d+)-(\d+)/(\d+|\*)$")


@contextmanager
def cloud_client(client: Any, path: str) -> Iterator[Any]:
    """Close the client afterwards, and turn its technical errors into ones a person can read."""
    from grpc import RpcError, StatusCode

    try:
        yield client
    except RpcError as error:
        code = error.code() if hasattr(error, "code") else None
        if code == StatusCode.NOT_FOUND:
            raise ConfigurationError(
                f"CloudDrive did not find the requested path: {path}"
            ) from error
        if code in {StatusCode.UNAUTHENTICATED, StatusCode.PERMISSION_DENIED}:
            raise ConfigurationError(
                "CloudDrive refused access to this file. Check its sign-in"
            ) from error
        raise CloudUnavailableError(
            "CloudDrive is not answering. Check its connection"
        ) from error
    finally:
        client.close()


class RangeSource(Protocol):
    asset: RemoteAsset
    range_requests: int
    bytes_transferred: int
    metadata_elapsed_ms: int

    def read_range(self, start: int, length: int) -> bytes: ...


class CloudDriveRangeSource:
    """Reads exact HTTP ranges through CloudDrive without touching the mount."""

    remote = True  # Every byte is a download.

    def __init__(
        self,
        remote_path: str,
        *,
        endpoint: str = DEFAULT_CLOUDDRIVE_ENDPOINT,
        plist_path: Path = DEFAULT_CLOUDDRIVE_PLIST,
        timeout_seconds: float = 30.0,
    ) -> None:
        self.remote_path = remote_path
        self.endpoint, self.http_scheme = _normalize_endpoint(endpoint)
        self.plist_path = plist_path.expanduser()
        self.timeout_seconds = timeout_seconds
        self._token = _load_device_token(self.plist_path)
        self.range_requests = 0
        self.bytes_transferred = 0
        self._lock = threading.Lock()
        self._link_lock = threading.Lock()
        self._cached_link: tuple[float, str, dict[str, str]] | None = None
        self._link_issued = 0.0
        self._link_worked = False
        self._renewed_unused = False  # The link before this one was refused without any use.
        self._open_ranges = 0
        metadata_started = time.perf_counter()
        self.asset = self._load_asset()
        self.metadata_elapsed_ms = round((time.perf_counter() - metadata_started) * 1000)

    def __enter__(self) -> CloudDriveRangeSource:
        return self

    def __exit__(self, *_: object) -> None:
        return None

    def _client(self):
        from clouddrive2_client import CloudDriveClient

        client = CloudDriveClient(self.endpoint)
        client.jwt_token = self._token
        return client

    def _load_asset(self) -> RemoteAsset:
        from clouddrive2_client.proto import clouddrive_pb2

        remote = self._call(
            "FindFileByPath",
            clouddrive_pb2.FindFileByPathRequest(parentPath="", path=self.remote_path),
        )
        if not remote or not remote.name:
            raise ConfigurationError(
                f"CloudDrive did not find the requested path: {self.remote_path}"
            )
        if remote.isDirectory:
            raise ConfigurationError(
                f"expected a file but received a directory: {self.remote_path}"
            )
        # Signed provider URLs stay in memory and never enter the catalog or logs.
        self._preview_url = _large_preview_url(str(remote.previewUrl or remote.thumbnailUrl))
        return _remote_asset(remote, self.remote_path)

    def _call(self, method: str, request: Any) -> Any:
        """One bounded CloudDrive request, so a lost connection cannot hold a worker forever."""
        with cloud_client(self._client(), self.remote_path) as client:
            return getattr(client.stub, method)(
                request, metadata=client._create_authorized_metadata(),
                timeout=RPC_TIMEOUT_SECONDS,
            )

    def read_preview(self, maximum_bytes: int) -> bytes:
        """Read the provider's display-ready preview, never the original download URL."""
        if maximum_bytes <= 0:
            raise ValueError("preview byte limit must be positive")
        url = self._preview_url
        if not url or urlsplit(url).scheme not in {"http", "https"}:
            raise ConfigurationError("CloudDrive did not provide a photo preview URL")
        request = Request(url, headers={"Accept-Encoding": "identity"})
        with urlopen(request, timeout=self.timeout_seconds) as response:
            if response.status != 200:
                raise ArchiveSafetyError("CloudDrive preview returned an unexpected status")
            length = response.headers.get("Content-Length")
            if length is not None and int(length) > maximum_bytes:
                raise ArchiveSafetyError("CloudDrive preview exceeds the download limit")
            body = response.read(maximum_bytes + 1)
        self.bytes_transferred += len(body)
        if len(body) > maximum_bytes:
            raise ArchiveSafetyError("CloudDrive preview exceeds the download limit")
        if length is not None and len(body) != int(length):
            raise ArchiveSafetyError("CloudDrive preview response was incomplete")
        return body

    def read_range(self, start: int, length: int) -> bytes:
        return b"".join(self.stream_range(start, length))

    def stream_range(self, start: int, length: int) -> Iterator[bytes]:
        """Yield an exact range in small pieces, so a caller can show progress and stop early.

        Several threads can stream from one source; they share its download link.
        """
        if start < 0 or length <= 0:
            raise ValueError("range start must be non-negative and length must be positive")
        if start >= self.asset.size_bytes:
            raise ArchiveSafetyError("range starts beyond the remote file")
        expected_length = min(length, self.asset.size_bytes - start)
        end = start + expected_length - 1
        with self._opened(start, end) as response:
            if response.status != 206:
                raise ArchiveSafetyError(
                    "CloudDrive ignored the byte range; refusing a possible full-file download"
                )
            content_range = response.headers.get("Content-Range", "")
            match = _CONTENT_RANGE.fullmatch(content_range)
            if match is None:
                raise ArchiveSafetyError("CloudDrive returned an invalid Content-Range header")
            actual_start, actual_end = int(match.group(1)), int(match.group(2))
            if actual_start != start or actual_end != end:
                raise ArchiveSafetyError(
                    "CloudDrive returned a different byte range than requested"
                )
            content_length = response.headers.get("Content-Length")
            if content_length is None or int(content_length) != expected_length:
                raise ArchiveSafetyError("CloudDrive returned an unexpected range length")
            with self._lock:
                self.range_requests += 1
            remaining = expected_length
            while remaining:
                data = response.read(min(STREAM_PIECE, remaining))
                if not data:
                    raise CloudUnavailableError("The cloud connection closed early. Try again")
                remaining -= len(data)
                with self._lock:
                    self.bytes_transferred += len(data)
                yield data

    @contextmanager
    def _opened(self, start: int, end: int) -> Iterator[Any]:
        response = self._open_range(start, end)
        try:
            with response:
                yield response
        finally:
            self._count_open(-1)

    def _open_range(self, start: int, end: int):
        """Open a range. Renew a refused link once, and wait for a busy provider."""
        waits = iter(_BUSY_WAITS)
        renewed = waited = False
        while True:
            url, headers = self._link()
            request = Request(url, headers={
                **headers, "Range": f"bytes={start}-{end}", "Accept-Encoding": "identity",
            })
            self._count_open(1)
            try:
                response = urlopen(request, timeout=self.timeout_seconds)
                self._count_open(0, url)
                return response
            except HTTPError as error:
                self._count_open(-1)
                error.close()
                if error.code in _LINK_GONE and not renewed:
                    renewed = True
                    self._forget_link(url)
                    continue
                if error.code == 403 and not renewed and self._renew(url, waited=waited):
                    renewed = True
                    continue
                wait = next(waits, None) if error.code in _BUSY else None
                if wait is None:
                    raise CloudUnavailableError(
                        f"The cloud drive refused this download (HTTP {error.code}). "
                        "Try again in a moment"
                    ) from None
            except BaseException:
                self._count_open(-1)
                raise
            time.sleep(wait)
            waited = True

    def _link(self) -> tuple[str, dict[str, str]]:
        """Asking for a link is the slow step on a cloud drive, so one link serves all ranges."""
        with self._link_lock:
            if self._cached_link is None or time.monotonic() >= self._cached_link[0]:
                info = self._download_info()
                headers = dict(info.additionalHeaders)
                if info.HasField("userAgent") and info.userAgent:
                    headers["User-Agent"] = info.userAgent
                seconds = _LINK_SECONDS
                if info.HasField("expiresIn") and info.expiresIn:
                    seconds = max(0.0, float(info.expiresIn) - _LINK_MARGIN_SECONDS)
                self._cached_link = (
                    time.monotonic() + seconds, self._download_url(info, preview=False), headers,
                )
                self._link_issued, self._link_worked = time.monotonic(), False
            return self._cached_link[1], self._cached_link[2]

    def _renew(self, url: str, *, waited: bool) -> bool:
        """Drop a link that a 403 refused. False means that the provider is probably just busy.

        A new link costs seconds, and a young one has rarely expired. The connections share
        the link, so what one of them saw counts for all.
        """
        with self._link_lock:
            if self._cached_link is None or self._cached_link[1] != url:
                return True  # Another connection renewed it already.
            with self._lock:
                young = time.monotonic() - self._link_issued < _YOUNG_LINK_SECONDS
                if young and self._link_worked:
                    # It can have expired when no other range is open now. But a provider can
                    # also need a moment to see that the last range has ended.
                    if self._open_ranges or not waited:
                        return False
                elif young and (self._open_ranges or self._renewed_unused):
                    return False
                self._renewed_unused = not self._link_worked
            self._cached_link = None
            return True

    def _forget_link(self, url: str) -> None:
        with self._link_lock:
            if self._cached_link is not None and self._cached_link[1] == url:
                self._cached_link = None

    def _count_open(self, change: int, url: str | None = None) -> None:
        with self._lock:  # Not the link lock: a finished range must not wait for a new link.
            self._open_ranges += change
            link = self._cached_link
            if url is not None and link is not None and link[1] == url:
                self._link_worked, self._renewed_unused = True, False

    def _download_info(self):
        from clouddrive2_client.proto import clouddrive_pb2

        return self._call(
            "GetDownloadUrlPath",
            clouddrive_pb2.GetDownloadUrlPathRequest(
                path=self.remote_path, preview=False, lazy_read=True, get_direct_url=True,
            ),
        )

    def _download_url(self, info, *, preview: bool) -> str:
        if info.HasField("directUrl") and info.directUrl:
            direct = urlsplit(info.directUrl)
            if direct.scheme in {"http", "https"}:
                return info.directUrl
        relative = (
            info.downloadUrlPath.replace("{SCHEME}", self.http_scheme)
            .replace("{HOST}", self.endpoint)
            .replace("{PREVIEW}", str(preview).lower())
        )
        if not relative.startswith("/"):
            relative = "/" + relative
        return f"{self.http_scheme}://{self.endpoint}{relative}"


class CloudDriveCatalog:
    """Lists remote directory metadata without opening file bodies."""

    def __init__(
        self,
        *,
        endpoint: str = DEFAULT_CLOUDDRIVE_ENDPOINT,
        plist_path: Path = DEFAULT_CLOUDDRIVE_PLIST,
    ) -> None:
        self.endpoint, self.http_scheme = _normalize_endpoint(endpoint)
        self.plist_path = plist_path.expanduser()
        self._token = _load_device_token(self.plist_path)

    def _client(self):
        from clouddrive2_client import CloudDriveClient

        client = CloudDriveClient(self.endpoint)
        client.jwt_token = self._token
        return client

    def list_directory(
        self,
        remote_path: str,
        *,
        extensions: set[str] | None = None,
        force_refresh: bool = False,
        limit: int | None = None,
    ) -> list[RemoteAsset]:
        listing = self.list_directory_contents(
            remote_path,
            extensions=extensions,
            force_refresh=force_refresh,
        )
        assets = list(listing.assets)
        return assets if limit is None else assets[:limit]

    def list_directory_contents(
        self,
        remote_path: str,
        *,
        extensions: set[str] | None = None,
        force_refresh: bool = False,
    ) -> DirectoryListing:
        normalized_extensions = (
            {extension.lower().lstrip(".") for extension in extensions}
            if extensions is not None
            else None
        )
        with cloud_client(self._client(), remote_path) as client:
            entries = list(client.get_sub_files(remote_path, force_refresh=force_refresh))
        assets: list[RemoteAsset] = []
        directories: list[str] = []
        for remote in sorted(entries, key=lambda entry: entry.name.casefold()):
            if remote.isDirectory:
                directories.append(
                    str(remote.fullPathName or f"{remote_path.rstrip('/')}/{remote.name}")
                )
                continue
            full_path = remote.fullPathName or f"{remote_path.rstrip('/')}/{remote.name}"
            asset = _remote_asset(remote, full_path)
            if normalized_extensions is not None and asset.extension not in normalized_extensions:
                continue
            assets.append(asset)
        return DirectoryListing(
            remote_path=remote_path,
            directories=tuple(directories),
            assets=tuple(assets),
        )


def cloud_folder_identity(path: Path, mount_point: Path) -> dict:
    """Resolve a mounted folder to its stable CloudDrive identity without reading files."""
    from google.protobuf.empty_pb2 import Empty
    from grpc import RpcError

    client = CloudDriveCatalog()._client()
    try:
        mounts = client.stub.GetMountPoints(
            Empty(), metadata=client._create_authorized_metadata(), timeout=10
        )
        mount = next(
            (item for item in mounts.mountPoints
             if item.isMounted and item.localMount and item.mountPoint == str(mount_point)),
            None,
        )
        if mount is None or not mount.sourceDir:
            raise ConfigurationError("CloudDrive has not confirmed this mounted folder")
        remote_path = str(PurePosixPath(mount.sourceDir) / path.relative_to(mount_point))
        # Use the same bounded RPC as the client helper, rather than an unbounded call.
        from clouddrive2_client.proto import clouddrive_pb2

        remote = client.stub.FindFileByPath(
            clouddrive_pb2.FindFileByPathRequest(parentPath="", path=remote_path),
            metadata=client._create_authorized_metadata(), timeout=10,
        )
        if not remote.isDirectory or not remote.id:
            raise ConfigurationError("CloudDrive has not confirmed this folder's identity")
        return {
            "mount_point": str(mount_point), "source_root": mount.sourceDir,
            "remote_path": remote_path, "remote_id": str(remote.id),
        }
    except RpcError as error:
        raise ConfigurationError(
            "CloudDrive could not verify this folder. Check its connection and retry"
        ) from error
    finally:
        client.close()


class MemoryRangeSource:
    """Deterministic in-memory provider used by automated tests."""

    def __init__(self, asset: RemoteAsset, data: bytes) -> None:
        if asset.size_bytes != len(data):
            raise ValueError("asset size must match the in-memory body")
        self.asset = asset
        self.data = data
        self.range_requests = 0
        self.bytes_transferred = 0
        self.metadata_elapsed_ms = 0

    def read_range(self, start: int, length: int) -> bytes:
        body = self.data[start : start + length]
        self.range_requests += 1
        self.bytes_transferred += len(body)
        return body


def _large_preview_url(url: str) -> str:
    """Google Drive links a 220-pixel picture, and its image server scales to the size asked for."""
    host = urlsplit(url).hostname or ""
    if host == "googleusercontent.com" or host.endswith(".googleusercontent.com"):
        return _GOOGLE_SIZE.sub("=s2048", url)
    return url


def _normalize_endpoint(endpoint: str) -> tuple[str, str]:
    if "://" not in endpoint:
        return endpoint.rstrip("/"), "http"
    parsed = urlsplit(endpoint)
    if parsed.scheme not in {"http", "https"} or not parsed.netloc:
        raise ConfigurationError("CloudDrive endpoint must be an HTTP(S) host and port")
    return parsed.netloc, parsed.scheme


def _load_device_token(plist_path: Path) -> str:
    try:
        if not plist_path.is_file():
            raise ConfigurationError(f"CloudDrive preferences were not found: {plist_path}")
        with plist_path.open("rb") as handle:
            preferences: Mapping[str, object] = plistlib.load(handle)
    except PermissionError as error:
        # macOS protects another app's group container until the user allows access.
        raise ConfigurationError(
            "macOS blocked access to CloudDrive's local preferences. "
            "Allow access to CloudDrive's data in macOS privacy settings, then retry"
        ) from error
    token = preferences.get("cloudapi.deviceToken")
    if not isinstance(token, str) or not token:
        raise ConfigurationError("CloudDrive device token is missing from local preferences")
    return token


def _timestamp_text(timestamp: object) -> str | None:
    seconds = getattr(timestamp, "seconds", 0)
    nanos = getattr(timestamp, "nanos", 0)
    if not seconds and not nanos:
        return None
    from datetime import UTC, datetime

    return datetime.fromtimestamp(seconds + nanos / 1_000_000_000, UTC).isoformat()


def _remote_asset(remote: object, fallback_path: str) -> RemoteAsset:
    hashes = {str(key): str(value).lower() for key, value in remote.fileHashes.items()}
    cloud_api = remote.CloudAPI
    provider = cloud_api.name or "CloudDrive"
    return RemoteAsset(
        provider=provider,
        remote_id=str(remote.id),
        remote_path=str(remote.fullPathName or fallback_path),
        name=str(remote.name),
        size_bytes=int(remote.size),
        write_time=_timestamp_text(remote.writeTime),
        file_hashes=hashes,
    )
