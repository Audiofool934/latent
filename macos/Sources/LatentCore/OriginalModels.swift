import Foundation

struct LocalOriginals: Decodable, Sendable { let originals: [LocalOriginal] }

/// Whether the full resolution of a photo is on this Mac: the original, or the full-size picture inside it.
public struct LocalOriginal: Decodable, Equatable, Sendable {
    public enum Status: String, Decodable, Sendable { case missing, queued, downloading, ready, failed }
    public let assetId: Int
    public let status: Status
    public let path: String?
    public let error: String?
    public let bytesDone: Int64
    public let bytesTotal: Int64
    public let bytesPerSecond: Int64?
    public let retrying: Bool?
    /// What this download waits for, while it is queued behind another one.
    public let waitingFor: DownloadQueue?
    /// The original itself is on this Mac, and not only the picture inside it.
    public let originalIsLocal: Bool?
    /// The camera's own full-size picture, which opens faster than the RAW data.
    public let embedded: PictureFile.Embedded?

    /// It takes seconds to download, also on a slow drive. The service uses the same limit.
    public var isSmall: Bool { embedded != nil || bytesTotal <= 16 * 1024 * 1024 }

    public var file: PictureFile? {
        status == .ready ? path.map { PictureFile(url: URL(fileURLWithPath: $0), embedded: embedded) } : nil
    }
}

/// The service copies one file at a time, so a download can wait for one of these.
public enum DownloadQueue: String, Decodable, Sendable { case photo, selection }

struct CloudPreviews: Decodable, Sendable { let previews: [CloudPreview] }

/// The state of one photo's large preview, which the service fetches when the photo is viewed.
public struct CloudPreview: Decodable, Equatable, Sendable {
    public enum Status: String, Decodable, Sendable { case missing, loading, ready, failed }
    public let assetId: Int
    public let status: Status
    public let previewUrl: String?
    public let error: String?
    /// The original is on a cloud drive, so opening it means a download.
    public let inCloud: Bool
}

/// The progress of originals that the user asked to download.
public struct OriginalsDownload: Decodable, Equatable, Sendable {
    public let total: Int
    public let ready: Int
    public let failed: Int
    public let active: Bool
    public let bytesDone: Int64
    public let bytesTotal: Int64
    public let error: String?
    public let bytesPerSecond: Int64?
    public let retrying: Bool?
    public let waitingFor: DownloadQueue?
}
