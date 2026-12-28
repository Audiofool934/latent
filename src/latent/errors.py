"""Domain errors with user-safe messages."""


class LatentError(Exception):
    """Base class for expected Latent failures."""


class ConfigurationError(LatentError):
    """Raised when a required local configuration value is unavailable."""


class CloudUnavailableError(ConfigurationError):
    """CloudDrive or its provider did not answer in time; the same request can succeed later."""


class EmbeddingServiceError(ConfigurationError):
    """An API failure that must leave unfinished embedding jobs recoverable."""


class ArchiveSafetyError(LatentError):
    """Raised when a provider response could trigger an unsafe full download."""


class PreviewMetadataNotFound(LatentError):
    """Raised when the fetched RAW prefix does not expose a usable JPEG preview."""


class PreviewDecodeError(LatentError):
    """Raised when an embedded preview cannot be decoded as an image."""
