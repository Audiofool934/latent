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

    public var fileURL: URL? { status == .ready ? path.map { URL(fileURLWithPath: $0) } : nil }
}
