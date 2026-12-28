"""Photo formats accepted by local import and preview generation."""

import re

HEIF_EXTENSIONS = {"hif", "heic", "heif"}
JPEG_EXTENSIONS = {"jpg", "jpeg"}
# A camera writes these beside a RAW file of the same name for the same shot.
CAMERA_PICTURE_EXTENSIONS = JPEG_EXTENSIONS | HEIF_EXTENSIONS
# Camera RAW formats whose embedded JPEG previews Latent extracts through ExifTool.
RAW_PHOTO_EXTENSIONS = {
    "arw",
    "cr2",
    "cr3",
    "nef",
    "nrw",
    "raf",
    "dng",
    "orf",
    "rw2",
    "pef",
    "srw",
}
PHOTO_EXTENSIONS = RAW_PHOTO_EXTENSIONS | JPEG_EXTENSIONS | {"png", "tif", "tiff"} | HEIF_EXTENSIONS
SIDECAR_EXTENSIONS = {"dop", "xmp"}
# Images derived from an original are archived but never shown as photos: Sony video
# thumbnails (C0423T01.JPG), DxO PhotoLab exports (DSC00605_DxO.jpg, DSC00605_DxO_1.tif), and
# Latent's own exports (DSC00605_Latent.heic, DSC00605_Latent_2.jpg).
VIDEO_THUMBNAIL_STEM = re.compile(r"^c\d+t\d+$", re.IGNORECASE)
EXPORT_SUFFIX = re.compile(r"_(?:dxo(?:[-_\d].*)?|latent(?:_\d+)?)$", re.IGNORECASE)


def is_derivative(stem: str) -> bool:
    return bool(VIDEO_THUMBNAIL_STEM.fullmatch(stem) or EXPORT_SUFFIX.search(stem))
