import Foundation

/// Develop settings as the workspace holds them. A missing recipe means the photo is as shot.
public struct SavedDevelop<Recipe: Decodable & Sendable>: Decodable, Sendable {
    public let assetId: Int
    public let recipe: Recipe?
    public let updatedAt: String?
    public let dataId: String
}

struct LocalOriginals: Decodable, Sendable { let originals: [LocalOriginal] }

/// The state of one original's copy on this Mac.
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

    public var fileURL: URL? { status == .ready ? path.map { URL(fileURLWithPath: $0) } : nil }
}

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
}
