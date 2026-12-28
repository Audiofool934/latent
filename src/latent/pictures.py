"""Where the full-resolution picture of a photo comes from, with the smallest download."""

from __future__ import annotations

import json
from collections.abc import Callable, Iterator, Sequence
from pathlib import Path
from types import SimpleNamespace
from typing import Any

from .errors import ConfigurationError
from .formats import RAW_PHOTO_EXTENSIONS
from .originals import OriginalsCache

# A smaller picture inside a RAW file is a preview, not the full resolution.
MINIMUM_EMBEDDED_BYTES = 512 * 1024
# A download of this size takes seconds, also on a slow drive. A whole RAW file is larger.
SMALL_DOWNLOAD_BYTES = 16 * 1024 * 1024
_JPEG_START = b"\xff\xd8"


class EmbeddedPictureSource:
    """Reads the camera's full-size JPEG inside a RAW file as if it were a file of its own."""

    expected_hashes: dict[str, str] = {}

    def __init__(self, source: Any, whole: dict[str, Any], offset: int, length: int) -> None:
        if source.asset.size_bytes != whole["size_bytes"]:
            raise ConfigurationError(
                "Original photo changed since indexing. Scan this source again"
            )
        self.source = source
        self.offset = offset
        self.asset = SimpleNamespace(size_bytes=length, file_hashes={})

    def read_range(self, start: int, length: int) -> bytes:
        return self._checked(start, self.source.read_range(self.offset + start, length))

    def stream_range(self, start: int, length: int) -> Iterator[bytes]:
        if not hasattr(self.source, "stream_range"):
            yield self.read_range(start, length)
            return
        for data in self.source.stream_range(self.offset + start, length):
            yield self._checked(start, data)
            start += len(data)

    @staticmethod
    def _checked(start: int, data: bytes) -> bytes:
        if start == 0 and len(data) >= 2 and not data.startswith(_JPEG_START):
            raise ConfigurationError("The RAW file has no full-size picture where one was expected")
        return data


class FullPictures:
    """Answers with a local file for each photo, and downloads one when there is none.

    The order is the original where it is, a copy on this Mac, the full-size JPEG that many
    cameras put inside a RAW file (a few megabytes), and only then the whole original.
    """

    def __init__(
        self, originals: OriginalsCache, local_original: Callable[[dict[str, Any]], Path | None]
    ) -> None:
        self.originals = originals
        self.local_original = local_original

    def request(self, records: Sequence[dict[str, Any]], *, urgent: bool = False) -> None:
        """Replace the downloads. The first photo is the one on screen.

        With `urgent`, the user zoomed in and waits for it. A whole RAW file that only starts
        by itself comes after the RAW files that the user chose to download.
        """
        first: list[dict[str, Any]] = []
        later: list[dict[str, Any]] = []
        for index, record in enumerate(records):
            if self._local(record) is None:
                item = self._download(record)
                soon = _is_small(item) or (urgent and index == 0)
                (first if soon else later).append(item)
        self.originals.request(first, later)

    def status(self, record: dict[str, Any]) -> dict[str, Any]:
        embedded = embedded_picture(record)
        picture = {"orientation": _orientation(record)}
        if path := self._local(record):
            size = record["size_bytes"]
            return {
                "original_is_local": True, "waiting_for": None,
                "asset_id": record["id"], "status": "ready", "path": str(path), "error": None,
                "bytes_done": size, "bytes_total": size, "bytes_per_second": None,
                "retrying": False, "embedded": embedded and {
                    "offset": embedded[0], "length": embedded[1], **picture,
                },
            }
        item = self._download(record)
        result = self.originals.status(item)
        if (result["status"] == "missing" and not _is_small(item)
                and self.originals.has_selection()):
            # It would wait, so the app can say so before it asks for the download.
            result["waiting_for"] = "selection"
        return {
            **result, "original_is_local": False,
            "embedded": embedded and {"offset": 0, "length": embedded[1], **picture},
        }

    def _local(self, record: dict[str, Any]) -> Path | None:
        return self.originals.local_path(record) or self.local_original(record)

    @staticmethod
    def _download(record: dict[str, Any]) -> dict[str, Any]:
        """What to download: a record of its own for an embedded picture, or the original."""
        if (embedded := embedded_picture(record)) is None:
            return record
        return {
            "id": record["id"], "provider": record["provider"],
            "remote_path": record["remote_path"],
            "fingerprint": f"{record['fingerprint']}#embedded",
            "name": f"{Path(record['name']).stem}.jpg", "size_bytes": embedded[1],
            "whole": record, "offset": embedded[0],
        }


def _is_small(item: dict[str, Any]) -> bool:
    return "whole" in item or item["size_bytes"] <= SMALL_DOWNLOAD_BYTES


def embedded_picture(record: dict[str, Any]) -> tuple[int, int] | None:
    """The place of the full-size JPEG in a RAW file, which indexing kept with its EXIF data."""
    if Path(record["name"]).suffix.lower().lstrip(".") not in RAW_PHOTO_EXTENSIONS:
        return None
    exif = _exif(record)
    offset, length = exif.get("JpgFromRawStart"), exif.get("JpgFromRawLength")
    if type(offset) is not int or type(length) is not int:
        return None
    if offset <= 0 or length < MINIMUM_EMBEDDED_BYTES or offset + length > record["size_bytes"]:
        return None
    return offset, length


def _orientation(record: dict[str, Any]) -> int:
    value = _exif(record).get("Orientation")
    return value if type(value) is int and 1 <= value <= 8 else 1


def _exif(record: dict[str, Any]) -> dict[str, Any]:
    return json.loads(record.get("exif_json") or "{}")
