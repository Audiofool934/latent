"""Bounded archive previews, image normalization, and cache pipeline."""

from __future__ import annotations

import io
import json
import shutil
import struct
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Protocol

from PIL import Image, ImageOps, UnidentifiedImageError

from .errors import (
    ConfigurationError,
    LatentError,
    PreviewDecodeError,
    PreviewMetadataNotFound,
)
from .formats import HEIF_EXTENSIONS, JPEG_EXTENSIONS, PHOTO_EXTENSIONS, RAW_PHOTO_EXTENSIONS
from .models import CacheEntry, PipelineResult, PreviewLocation, ProbeResult
from .provider import RangeSource
from .storage import CacheManager, StateStore, utc_now

KIB = 1024
MIB = 1024**2
_JPEG_SOI = b"\xff\xd8"
# The smallest picture in a RAW file that still serves as its large preview.
MINIMUM_QUICK_PREVIEW = 1600
_RAF_MAGIC = b"FUJIFILMCCD-RAW "
_CR3_PRVW_UUID = bytes.fromhex("eaf42b5e1c984b88b9fbb7dc406e4d16")


class PreviewProbe(Protocol):
    def probe(self, data: bytes, suffix: str) -> ProbeResult: ...


class ExifToolProbe:
    """Uses ExifTool only on a bounded local prefix, never on the mounted RAW."""

    TAGS = (
        "PreviewImageStart",
        "PreviewImageLength",
        "JpgFromRawStart",
        "JpgFromRawLength",
        "OtherImageStart",
        "OtherImageLength",
        "ThumbnailOffset",
        "ThumbnailLength",
        "DateTimeOriginal",
        "SubSecTimeOriginal",
        "OffsetTimeOriginal",
        "CreateDate",
        "Make",
        "Model",
        "CameraModelName",
        "BodySerialNumber",
        "SerialNumber",
        "InternalSerialNumber",
        "LensModel",
        "Lens",
        "LensSerialNumber",
        "Orientation",
        "ISO",
        "FNumber",
        "ExposureTime",
        "FocalLength",
    )
    BINARY_PREVIEW_TAGS = (
        "PreviewImage",
        "JpgFromRaw",
        "OtherImage",
        "ThumbnailImage",
    )
    PRIMARY_CANDIDATES = (
        ("PreviewImage", "PreviewImageStart", "PreviewImageLength"),
        ("JpgFromRaw", "JpgFromRawStart", "JpgFromRawLength"),
        ("OtherImage", "OtherImageStart", "OtherImageLength"),
    )
    FALLBACK_CANDIDATES = (
        ("ThumbnailImage", "ThumbnailOffset", "ThumbnailLength"),
    )
    CANDIDATES = PRIMARY_CANDIDATES + FALLBACK_CANDIDATES

    def __init__(
        self,
        executable: str = "exiftool",
        *,
        maximum_preview_bytes: int | None = None,
    ) -> None:
        resolved = shutil.which(executable)
        if resolved is None:
            raise ConfigurationError("ExifTool is required to probe RAW embedded previews")
        self.executable = resolved
        self.maximum_preview_bytes = maximum_preview_bytes

    def probe(self, data: bytes, suffix: str) -> ProbeResult:
        normalized_suffix = suffix if suffix.startswith(".") else f".{suffix}"
        temporary: Path | None = None
        try:
            with tempfile.NamedTemporaryFile(suffix=normalized_suffix, delete=False) as handle:
                handle.write(data)
                temporary = Path(handle.name)
            command = [self.executable, "-j", "-n"]
            command.extend(f"-{tag}" for tag in self.TAGS)
            command.extend(f"-{tag}" for tag in self.BINARY_PREVIEW_TAGS)
            command.append(str(temporary))
            completed = subprocess.run(
                command,
                capture_output=True,
                text=True,
                check=False,
            )
            try:
                payload = json.loads(completed.stdout)
                metadata = dict(payload[0]) if payload else {}
            except (json.JSONDecodeError, TypeError, IndexError) as error:
                raise PreviewMetadataNotFound(
                    "ExifTool could not read preview metadata from the bounded RAW prefix"
                ) from error
            metadata.pop("SourceFile", None)
            binary_markers = {
                tag: metadata.pop(tag)
                for tag in self.BINARY_PREVIEW_TAGS
                if tag in metadata
            }
            location = self._select_preview_location(data, temporary, metadata, binary_markers)
        finally:
            if temporary is not None:
                temporary.unlink(missing_ok=True)
        if location is None:
            raise PreviewMetadataNotFound(
                "the bounded RAW prefix does not contain a usable embedded JPEG location"
            )
        return ProbeResult(location=location, metadata=metadata)

    def _select_preview_location(
        self,
        data: bytes,
        temporary: Path,
        metadata: Mapping[str, Any],
        binary_markers: Mapping[str, Any],
    ) -> PreviewLocation | None:
        primary = self._collect_candidates(
            data, temporary, metadata, binary_markers, self.PRIMARY_CANDIDATES
        )
        if not any(location.tag == "PreviewImage" for _, location in primary):
            header_preview = _container_preview_location(data)
            if header_preview is not None:
                primary.append((0, header_preview))
        pool = primary
        if not pool:
            pool = self._collect_candidates(
                data,
                temporary,
                metadata,
                binary_markers,
                self.FALLBACK_CANDIDATES,
                priority_offset=len(self.PRIMARY_CANDIDATES),
            )
        if not pool:
            return None
        if self.maximum_preview_bytes is not None:
            within_limit = [
                candidate
                for candidate in pool
                if candidate[1].length <= self.maximum_preview_bytes
            ]
            if within_limit:
                pool = within_limit
        # Pick the largest valid JPEG preview, breaking ties by CANDIDATES precedence
        # (PreviewImage > JpgFromRaw > OtherImage > ThumbnailImage).
        _, chosen = max(pool, key=lambda item: (item[1].length, -item[0]))
        return chosen

    def _collect_candidates(
        self,
        data: bytes,
        temporary: Path,
        metadata: Mapping[str, Any],
        binary_markers: Mapping[str, Any],
        specs: tuple[tuple[str, str, str], ...],
        *,
        priority_offset: int = 0,
    ) -> list[tuple[int, PreviewLocation]]:
        found: list[tuple[int, PreviewLocation]] = []
        for index, (tag, offset_key, length_key) in enumerate(specs):
            priority = priority_offset + index
            offset = _positive_int(metadata.get(offset_key), allow_zero=True)
            length = _positive_int(metadata.get(length_key), allow_zero=False)
            if offset is not None and length is not None:
                if _looks_like_jpeg_at(data, offset):
                    found.append((priority, PreviewLocation(tag=tag, offset=offset, length=length)))
                continue
            if tag in binary_markers:
                extracted = self._extract_binary_location(temporary, tag, data)
                if extracted is not None:
                    found.append((priority, extracted))
        return found

    def _extract_binary_location(
        self, temporary: Path, tag: str, data: bytes
    ) -> PreviewLocation | None:
        completed = subprocess.run(
            [self.executable, "-b", f"-{tag}", str(temporary)],
            capture_output=True,
            check=False,
        )
        if completed.returncode != 0 or not completed.stdout.startswith(_JPEG_SOI):
            return None
        offset = data.find(completed.stdout)
        if offset < 0:
            return None
        return PreviewLocation(tag=tag, offset=offset, length=len(completed.stdout))


@dataclass(frozen=True)
class EncodedImage:
    data: bytes
    width: int
    height: int


@dataclass(frozen=True)
class RenderedVariants:
    preview: EncodedImage
    contact: EncodedImage


def render_variants(
    embedded_jpeg: bytes,
    metadata: Mapping[str, Any],
    *,
    screen_max_pixels: int = 2560,
    contact_max_pixels: int = 512,
) -> RenderedVariants:
    try:
        with Image.open(io.BytesIO(embedded_jpeg)) as opened:
            opened.load()
            embedded_orientation = opened.getexif().get(274)
            image = ImageOps.exif_transpose(opened)
            raw_orientation = _positive_int(metadata.get("Orientation"), allow_zero=False)
            if embedded_orientation in (None, 1) and raw_orientation not in (None, 1):
                image = _apply_orientation(image, raw_orientation)
            image = image.convert("RGB") if image.mode != "RGB" else image.copy()
            icc_profile = opened.info.get("icc_profile")
    except (UnidentifiedImageError, OSError, ValueError) as error:
        raise PreviewDecodeError("the embedded RAW preview is not a decodable JPEG") from error

    screen = image.copy()
    screen.thumbnail((screen_max_pixels, screen_max_pixels), Image.Resampling.LANCZOS)
    contact = screen.copy()
    contact.thumbnail((contact_max_pixels, contact_max_pixels), Image.Resampling.LANCZOS)
    return RenderedVariants(
        preview=_encode_jpeg(screen, quality=92, icc_profile=icc_profile),
        contact=_encode_jpeg(contact, quality=84, icc_profile=icc_profile),
    )


class PreviewPipeline:
    """Turns an original photo into indexed local preview variants."""

    def __init__(
        self,
        store: StateStore,
        cache: CacheManager,
        probe: PreviewProbe | None = None,
        *,
        initial_prefix_bytes: int = 512 * KIB,
        maximum_prefix_bytes: int = 8 * MIB,
        maximum_preview_bytes: int = 16 * MIB,
    ) -> None:
        if initial_prefix_bytes <= 0 or maximum_prefix_bytes < initial_prefix_bytes:
            raise ValueError("invalid RAW prefix bounds")
        self.store = store
        self.cache = cache
        self.probe = probe
        self.initial_prefix_bytes = initial_prefix_bytes
        self.maximum_prefix_bytes = maximum_prefix_bytes
        self.maximum_preview_bytes = maximum_preview_bytes

    def run(
        self, source: RangeSource, *, force: bool = False, reuse_contact: bool = False
    ) -> PipelineResult:
        started_at = utc_now()
        started = time.perf_counter()
        requests_before = source.range_requests
        bytes_before = source.bytes_transferred
        asset = source.asset
        if asset.extension not in PHOTO_EXTENSIONS:
            raise ConfigurationError(
                "Preview indexing supports camera RAW, JPEG, HEIF, PNG and TIFF files"
            )
        asset_id = self.store.upsert_asset(asset)
        if not force:
            preview_hit = self.cache.get(asset_id, "preview", asset.fingerprint)
            contact_hit = self.cache.get(asset_id, "contact", asset.fingerprint)
            if reuse_contact and contact_hit is not None and preview_hit is None:
                preview_hit = contact_hit
            if preview_hit is not None and contact_hit is not None:
                probe_details = self.store.probe_details(asset_id)
                result = PipelineResult(
                    asset_id=asset_id,
                    remote_path=asset.remote_path,
                    source_size_bytes=asset.size_bytes,
                    cache_hit=True,
                    range_requests=source.range_requests - requests_before,
                    bytes_transferred=source.bytes_transferred - bytes_before,
                    provider_metadata_ms=source.metadata_elapsed_ms,
                    elapsed_ms=_elapsed_ms(started),
                    preview_path=preview_hit.path,
                    preview_size_bytes=preview_hit.size_bytes,
                    preview_width=preview_hit.width,
                    preview_height=preview_hit.height,
                    contact_path=contact_hit.path,
                    contact_size_bytes=contact_hit.size_bytes,
                    contact_width=contact_hit.width,
                    contact_height=contact_hit.height,
                    preview_tag=probe_details.get("preview_tag"),
                    preview_offset=probe_details.get("preview_offset"),
                    embedded_preview_bytes=probe_details.get("preview_length"),
                )
                self.store.record_fetch(result, started_at)
                return result

        display_ready = False
        if asset.extension in JPEG_EXTENSIONS and hasattr(source, "read_preview"):
            metadata = self._read_jpeg_metadata(source)
            embedded = source.read_preview(min(self.maximum_preview_bytes, 4 * MIB))
            probe_result = ProbeResult(
                PreviewLocation("ProviderPreview", 0, len(embedded)), metadata
            )
            display_ready = True
        elif asset.extension in RAW_PHOTO_EXTENSIONS:
            prefix, probe_result = self._read_probe_prefix(source)
            if getattr(source, "remote", False):
                probe_result = _quick_preview(prefix, probe_result)
        elif asset.extension in HEIF_EXTENSIONS:
            if asset.size_bytes > 128 * MIB:
                raise ConfigurationError("This image exceeds the 128 MB preview input limit")
            original = self._read_complete_original(source, label="HEIF")
            embedded, metadata = decode_heif(original, asset.extension)
            probe_result = ProbeResult(
                PreviewLocation("HEIFImage", 0, len(embedded)), metadata
            )
            display_ready = True
        else:
            # Large edited PNGs need full decoding; keep that input bounded independently of RAW.
            input_limit_mib = 256 if asset.extension == "png" else 128
            if asset.size_bytes > input_limit_mib * MIB:
                raise ConfigurationError(
                    f"This image exceeds the {input_limit_mib} MB preview input limit"
                )
            prefix = self._read_complete_original(source)
            with Image.open(io.BytesIO(prefix)) as original:
                metadata = _image_metadata(original)
            probe_result = ProbeResult(PreviewLocation("OriginalImage", 0, len(prefix)), metadata)
        location = probe_result.location
        if asset.extension in RAW_PHOTO_EXTENSIONS:
            if location.length > self.maximum_preview_bytes:
                raise PreviewMetadataNotFound(
                    "embedded preview exceeds the configured bounded-download limit"
                )
            if location.offset + location.length > asset.size_bytes:
                raise PreviewMetadataNotFound(
                    "embedded preview range extends beyond the RAW file size"
                )
        if not display_ready:
            embedded = self._read_preview(source, prefix, location)
        # Provider thumbnails already have their display orientation applied.
        # Keep the original EXIF in the catalog without rotating the thumbnail twice.
        rendered = render_variants(embedded, {} if display_ready else probe_result.metadata)
        preview_entry, preview_evicted = self.cache.put(
            asset_id=asset_id,
            variant="preview",
            fingerprint=asset.fingerprint,
            data=rendered.preview.data,
            width=rendered.preview.width,
            height=rendered.preview.height,
        )
        contact_entry, contact_evicted = self.cache.put(
            asset_id=asset_id,
            variant="contact",
            fingerprint=asset.fingerprint,
            data=rendered.contact.data,
            width=rendered.contact.width,
            height=rendered.contact.height,
        )
        self.store.update_probe(
            asset_id,
            probe_result,
            width=rendered.preview.width,
            height=rendered.preview.height,
        )
        result = PipelineResult(
            asset_id=asset_id,
            remote_path=asset.remote_path,
            source_size_bytes=asset.size_bytes,
            cache_hit=False,
            range_requests=source.range_requests - requests_before,
            bytes_transferred=source.bytes_transferred - bytes_before,
            provider_metadata_ms=source.metadata_elapsed_ms,
            elapsed_ms=_elapsed_ms(started),
            preview_path=preview_entry.path,
            preview_size_bytes=preview_entry.size_bytes,
            preview_width=preview_entry.width,
            preview_height=preview_entry.height,
            contact_path=contact_entry.path,
            contact_size_bytes=contact_entry.size_bytes,
            contact_width=contact_entry.width,
            contact_height=contact_entry.height,
            preview_tag=location.tag,
            preview_offset=location.offset,
            embedded_preview_bytes=location.length,
            evicted_paths=preview_evicted + contact_evicted,
        )
        self.store.record_fetch(result, started_at)
        return result

    def restore_preview(
        self, asset_id: int, fingerprint: str, source: RangeSource, *,
        checkpoint: Callable[[], None] = lambda: None,
    ) -> CacheEntry:
        """Fetch only the large preview of a cataloged photo, in as few reads as possible.

        The catalog remembers where a RAW keeps its preview, so one exact range is enough.
        """
        if cached := self.cache.get(asset_id, "preview", fingerprint):
            return cached
        asset = source.asset
        rendered = None
        if asset.extension in RAW_PHOTO_EXTENSIONS:
            rendered = self._remembered_preview(asset_id, source)
            checkpoint()
            if rendered is None:
                prefix, probe = self._read_probe_prefix(source)
                if getattr(source, "remote", False):
                    probe = _quick_preview(prefix, probe)
                checkpoint()
                if probe.location.length > self.maximum_preview_bytes:
                    raise PreviewMetadataNotFound(
                        "embedded preview exceeds the configured bounded-download limit"
                    )
                embedded = self._read_preview(source, prefix, probe.location)
                rendered = render_variants(embedded, probe.metadata)
        elif hasattr(source, "read_preview"):
            try:
                body = source.read_preview(min(self.maximum_preview_bytes, 4 * MIB))
                rendered = render_variants(body, {})
            except (LatentError, OSError):
                if asset.extension in JPEG_EXTENSIONS:
                    raise
            checkpoint()
            # A provider can offer a thumbnail that is no sharper than the contact image.
            if (rendered and asset.extension not in JPEG_EXTENSIONS
                    and max(rendered.preview.width, rendered.preview.height) <= 512):
                rendered = None
        if rendered is None:
            limit_mib = 256 if asset.extension == "png" else 128
            if asset.size_bytes > limit_mib * MIB:
                raise ConfigurationError(
                    f"This image exceeds the {limit_mib} MB preview input limit"
                )
            original = self._read_complete_original(source)
            checkpoint()
            if asset.extension in HEIF_EXTENSIONS:
                original, _ = decode_heif(original, asset.extension)
            rendered = render_variants(original, {})
        entry, _ = self.cache.put(
            asset_id=asset_id, variant="preview", fingerprint=fingerprint,
            data=rendered.preview.data, width=rendered.preview.width,
            height=rendered.preview.height,
        )
        return entry

    def _remembered_preview(self, asset_id: int, source: RangeSource) -> RenderedVariants | None:
        details = self.store.probe_details(asset_id)
        metadata = self.store.asset_metadata(asset_id)
        places = [(details.get("preview_offset"), details.get("preview_length"), 0)]
        if getattr(source, "remote", False):
            places.insert(0, (metadata.get("PreviewImageStart"),
                              metadata.get("PreviewImageLength"), MINIMUM_QUICK_PREVIEW))
        for start, size, minimum in places:
            offset = _positive_int(start, allow_zero=False)
            length = _positive_int(size, allow_zero=False)
            if (offset is None or length is None or length > self.maximum_preview_bytes
                    or offset + length > source.asset.size_bytes):
                continue
            data = source.read_range(offset, length)
            if not data.startswith(_JPEG_SOI) or _long_side(data) < minimum:
                continue
            try:
                return render_variants(data, metadata)
            except PreviewDecodeError:
                continue
        return None

    @staticmethod
    def _read_complete_original(source: RangeSource, *, label: str = "image") -> bytes:
        """Avoid large cloud ranges while retaining the complete bounded original."""
        chunks = []
        for offset in range(0, source.asset.size_bytes, 4 * MIB):
            length = min(4 * MIB, source.asset.size_bytes - offset)
            chunk = source.read_range(offset, length)
            if len(chunk) != length:
                raise PreviewDecodeError(f"The {label} original could not be read completely")
            chunks.append(chunk)
        return b"".join(chunks)

    @staticmethod
    def _read_jpeg_metadata(source: RangeSource) -> dict[str, Any]:
        """Read JPEG/MPO EXIF from a small header without decoding original pixels."""
        maximum = min(source.asset.size_bytes, 512 * KIB)
        target = min(maximum, 64 * KIB)
        prefix = b""
        while True:
            prefix += source.read_range(len(prefix), target - len(prefix))
            try:
                with Image.open(io.BytesIO(prefix)) as original:
                    if original.format not in {"JPEG", "MPO"}:
                        raise ConfigurationError("The JPEG file does not contain JPEG image data")
                    return _image_metadata(original)
            except (UnidentifiedImageError, OSError, ValueError) as error:
                if target >= maximum:
                    raise PreviewMetadataNotFound(
                        "JPEG metadata was not readable within the 512 KiB header limit"
                    ) from error
                target = min(maximum, target * 2)

    def _read_probe_prefix(self, source: RangeSource) -> tuple[bytes, ProbeResult]:
        if self.probe is None:
            self.probe = ExifToolProbe(maximum_preview_bytes=self.maximum_preview_bytes)
        asset_size = source.asset.size_bytes
        maximum = min(asset_size, self.maximum_prefix_bytes)
        target = min(asset_size, self.initial_prefix_bytes)
        prefix = b""
        while True:
            if len(prefix) < target:
                prefix += source.read_range(len(prefix), target - len(prefix))
            try:
                return prefix, self.probe.probe(prefix, f".{source.asset.extension}")
            except PreviewMetadataNotFound:
                if target >= maximum:
                    raise
                target = min(maximum, target * 2)

    @staticmethod
    def _read_preview(
        source: RangeSource,
        prefix: bytes,
        location: PreviewLocation,
    ) -> bytes:
        preview_end = location.offset + location.length
        if preview_end <= len(prefix):
            return prefix[location.offset : preview_end]
        if location.offset < len(prefix):
            available = prefix[location.offset :]
            remainder = source.read_range(len(prefix), preview_end - len(prefix))
            return available + remainder
        return source.read_range(location.offset, location.length)


def _long_side(jpeg: bytes) -> int:
    """The size from the header of a JPEG, whose end can be missing."""
    try:
        with Image.open(io.BytesIO(jpeg)) as image:
            return max(image.size)
    except (UnidentifiedImageError, OSError, ValueError):
        return 0


def _quick_preview(prefix: bytes, probe: ProbeResult) -> ProbeResult:
    """Choose the camera's screen-sized picture over its full-size one for a RAW on a cloud drive.

    The full-size picture is 7 to 13 MB, and the viewer downloads it separately when it is needed.
    """
    offset = _positive_int(probe.metadata.get("PreviewImageStart"), allow_zero=False)
    length = _positive_int(probe.metadata.get("PreviewImageLength"), allow_zero=False)
    if (offset is None or length is None or length >= probe.location.length
            or _long_side(prefix[offset:]) < MINIMUM_QUICK_PREVIEW):
        return probe
    return ProbeResult(PreviewLocation("PreviewImage", offset, length), probe.metadata)


def _image_metadata(image: Image.Image) -> dict[str, Any]:
    """Retain shooting identity/timing from EXIF already present in the bounded header."""
    exif = image.getexif()
    details = exif.get_ifd(34665)
    metadata = {
        name: details.get(tag) for name, tag in (
            ("DateTimeOriginal", 36867), ("SubSecTimeOriginal", 37521),
            ("OffsetTimeOriginal", 36881), ("BodySerialNumber", 42033),
            ("LensModel", 42036), ("LensSerialNumber", 42037),
            ("ExposureTime", 33434), ("FNumber", 33437),
            ("ISO", 34855), ("FocalLength", 37386),
        )
    }
    metadata.update({
        "Make": exif.get(271), "Model": exif.get(272), "Orientation": exif.get(274),
        "Software": exif.get(305), "ImageWidth": image.width, "ImageHeight": image.height,
    })
    return metadata


def decode_heif(data: bytes, extension: str) -> tuple[bytes, dict[str, Any]]:
    """Decode a bounded local HEIF copy through macOS ImageIO, retaining original EXIF."""
    if sys.platform != "darwin":
        raise ConfigurationError("HEIF previews currently require macOS ImageIO")
    exiftool = shutil.which("exiftool")
    if exiftool is None:
        raise ConfigurationError("ExifTool is required to read HEIF shooting metadata")
    with tempfile.TemporaryDirectory(prefix="latent-heif-") as directory:
        original = Path(directory) / f"original.{extension}"
        preview = Path(directory) / "preview.jpg"
        original.write_bytes(data)
        converted = subprocess.run(
            ["/usr/bin/sips", "-s", "format", "jpeg", "-Z", "2560", str(original),
             "--out", str(preview)],
            capture_output=True, text=True, timeout=45, check=False,
        )
        if converted.returncode or not preview.is_file():
            raise PreviewDecodeError("macOS could not decode this HEIF photo")
        result = subprocess.run(
            [exiftool, "-j", "-n", *(f"-{tag}" for tag in ExifToolProbe.TAGS),
             "-ImageWidth", "-ImageHeight", str(original)],
            capture_output=True, text=True, timeout=20, check=True,
        )
        metadata = json.loads(result.stdout)[0]
        metadata.pop("SourceFile", None)
        # ImageIO applies display orientation; original EXIF is stored separately.
        return preview.read_bytes(), metadata


def _encode_jpeg(image: Image.Image, *, quality: int, icc_profile: bytes | None) -> EncodedImage:
    output = io.BytesIO()
    save_options: dict[str, Any] = {
        "format": "JPEG",
        "quality": quality,
        "optimize": True,
        "progressive": True,
    }
    if icc_profile:
        save_options["icc_profile"] = icc_profile
    image.save(output, **save_options)
    return EncodedImage(data=output.getvalue(), width=image.width, height=image.height)


def _apply_orientation(image: Image.Image, orientation: int) -> Image.Image:
    operations = {
        2: Image.Transpose.FLIP_LEFT_RIGHT,
        3: Image.Transpose.ROTATE_180,
        4: Image.Transpose.FLIP_TOP_BOTTOM,
        5: Image.Transpose.TRANSPOSE,
        6: Image.Transpose.ROTATE_270,
        7: Image.Transpose.TRANSVERSE,
        8: Image.Transpose.ROTATE_90,
    }
    operation = operations.get(orientation)
    return image.transpose(operation) if operation is not None else image


def _looks_like_jpeg_at(data: bytes, offset: int) -> bool:
    if offset < 0:
        return False
    if offset + len(_JPEG_SOI) <= len(data):
        return data[offset : offset + len(_JPEG_SOI)] == _JPEG_SOI
    return True


def _container_preview_location(data: bytes) -> PreviewLocation | None:
    """Locate embedded JPEG ranges in non-TIFF RAW headers when truncated in a bounded prefix."""
    if len(data) >= 92 and data[:16] == _RAF_MAGIC:
        offset, length = struct.unpack(">II", data[84:92])
        if offset > 0 and length > 0 and _looks_like_jpeg_at(data, offset):
            return PreviewLocation(tag="PreviewImage", offset=offset, length=length)
        return None
    if len(data) >= 16 and data[4:8] == b"ftyp" and b"crx " in data[8 : min(len(data), 32)]:
        return _cr3_preview_location(data)
    return None


def _cr3_preview_location(data: bytes) -> PreviewLocation | None:
    pos = 0
    total = len(data)
    while pos + 8 <= total:
        box_size, box_type = struct.unpack(">I4s", data[pos : pos + 8])
        header_size = 8
        if box_size == 1:
            if pos + 16 > total:
                break
            box_size = struct.unpack(">Q", data[pos + 8 : pos + 16])[0]
            header_size = 16
        elif box_size != 0 and box_size < header_size:
            break
        if box_type == b"uuid":
            uuid_start = pos + header_size
            sub_pos = uuid_start + 16 + 8
            if (
                sub_pos + 24 <= total
                and data[uuid_start : uuid_start + 16] == _CR3_PRVW_UUID
                and data[sub_pos + 4 : sub_pos + 8] == b"PRVW"
            ):
                jpeg_length = struct.unpack(">I", data[sub_pos + 20 : sub_pos + 24])[0]
                jpeg_offset = sub_pos + 24
                if jpeg_length > 0 and _looks_like_jpeg_at(data, jpeg_offset):
                    return PreviewLocation(
                        tag="PreviewImage", offset=jpeg_offset, length=jpeg_length
                    )
        if box_size == 0:
            break
        pos += box_size
    return None


def _positive_int(value: object, *, allow_zero: bool) -> int | None:
    try:
        parsed = int(value)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return None
    if parsed < 0 or (parsed == 0 and not allow_zero):
        return None
    return parsed


def _elapsed_ms(started: float) -> int:
        return max(0, round((time.perf_counter() - started) * 1000))
