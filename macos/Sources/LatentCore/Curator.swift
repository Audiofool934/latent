import Foundation

/// Flexible JSON value used for heterogeneous `observations[].facts` payloads from Curator endpoints.
public enum CuratorFactValue: Codable, Equatable, Sendable {
    case string(String)
    case int(Int)
    case double(Double)
    case bool(Bool)
    case array([CuratorFactValue])
    case object([String: CuratorFactValue])
    case null

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([CuratorFactValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: CuratorFactValue].self) {
            self = .object(value)
        } else {
            self = .null
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .bool(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

public struct CuratorBasis: Codable, Equatable, Sendable {
    public let modelId: String?
    public let metric: String?
    public let source: String?
    public let embeddingProvider: String?
    public let interpretation: String?
    public let algorithm: String?
    public let labeling: String?
}

public struct CuratorObservation: Codable, Equatable, Sendable, Identifiable {
    public let kind: String
    public let statement: String
    public let assetIds: [Int]
    public let facts: [String: CuratorFactValue]?

    public var id: String { "\(kind):\(statement)" }
}

public struct CuratorSeedItem: Codable, Equatable, Sendable, Identifiable {
    public let position: Int
    public let assetId: Int
    public let role: String
    public let similarity: Double?
    public let centroidSimilarity: Double?

    public var id: String { "\(position)-\(assetId)" }
    public var score: Double? { similarity ?? centroidSimilarity }
}

public struct CuratorSequenceSeed: Codable, Equatable, Sendable {
    public let ordering: String
    public let description: String
    public let items: [CuratorSeedItem]
}

public struct CuratorReport: Codable, Equatable, Sendable {
    public let sourceAssetId: Int
    public let headline: String
    public let observations: [CuratorObservation]
    public let sequenceSeed: CuratorSequenceSeed
    public let limitations: [String]
}

public struct CuratorReportResponse: Codable, Equatable, Sendable {
    public let mode: String
    public let source: Photo
    public let neighbors: [Photo]
    public let report: CuratorReport
    public let basis: CuratorBasis
    public let cloudAccess: Bool

    /// Ordered photos corresponding to `report.sequenceSeed.items`, resolved from `[source] + neighbors`.
    public var seedPhotos: [Photo] {
        var byID: [Int: Photo] = [source.id: source]
        for photo in neighbors where byID[photo.id] == nil {
            byID[photo.id] = photo
        }
        let ordered = report.sequenceSeed.items.compactMap { byID[$0.assetId] }
        return ordered.isEmpty ? [source] + neighbors : ordered
    }
}

public struct MotifReport: Codable, Equatable, Sendable {
    public let headline: String
    public let crossYear: Bool
    public let memberCount: Int
    public let captureDateCount: Int
    public let years: [String]
    public let observations: [CuratorObservation]
    public let sequenceSeed: CuratorSequenceSeed
    public let limitations: [String]
}

public struct VisualMotif: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let rank: Int
    public let representativeAssetId: Int
    public let cohesion: Double
    public let report: MotifReport
    public let assets: [Photo]

    public var representativePhoto: Photo? {
        assets.first { $0.id == representativeAssetId } ?? assets.first
    }

    /// Ordered seed photos matching `report.sequenceSeed.items`, falling back to `assets`.
    public var seedPhotos: [Photo] {
        let byID = Dictionary(assets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let ordered = report.sequenceSeed.items.compactMap { byID[$0.assetId] }
        return ordered.isEmpty ? assets : ordered
    }
}

public struct MotifClustersResponse: Codable, Equatable, Sendable {
    public let mode: String
    public let indexedAssets: Int
    public let clusterCount: Int
    public let motifs: [VisualMotif]
    public let basis: CuratorBasis
    public let cloudAccess: Bool
    public let archiveModified: Bool
}
