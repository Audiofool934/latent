import Foundation
import Synchronization
import Testing
@testable import LatentCore

private func photoJSON(
    id: Int,
    name: String,
    captureAt: String? = "2025:09:11 22:28:30",
    camera: String? = "ILCE-7RM2",
    lens: String? = "FE 35mm F1.4 GM",
    similarity: Double? = nil,
    rank: Int? = nil
) -> String {
    let capture = captureAt.map { "\"\($0)\"" } ?? "null"
    let cameraVal = camera.map { "\"\($0)\"" } ?? "null"
    let lensVal = lens.map { "\"\($0)\"" } ?? "null"
    var extra = ""
    if let similarity { extra += ",\"similarity\":\(similarity)" }
    if let rank { extra += ",\"rank\":\(rank)" }
    return """
    {"id":\(id),"name":"\(name)","remote_path":"/Archive/\(name)","provider":"local","fingerprint":"fp-\(id)",
     "size_bytes":44000,"capture_at":\(capture),"camera_model":\(cameraVal),"lens_model":\(lensVal),
     "preview_width":1616,"preview_height":1080,
     "contact_url":"/media/contact/\(id).jpg","preview_url":"/media/preview/\(id).jpg",
     "preview_available":true\(extra)}
    """
}

private let sampleCuratorJSON = """
{
  "mode": "grounded_curator",
  "source": \(photoJSON(id: 10, name: "source.ARW", captureAt: "2024:05:01 18:10:00")),
  "neighbors": [
    \(photoJSON(id: 22, name: "neighbor_1.ARW", captureAt: "2025:06:14 07:45:00", similarity: 0.912, rank: 1)),
    \(photoJSON(id: 35, name: "neighbor_2.ARW", captureAt: "2025:06:15 08:00:00", lens: nil, similarity: 0.844, rank: 2))
  ],
  "report": {
    "source_asset_id": 10,
    "headline": "Visual neighborhood across 3 capture dates",
    "observations": [
      {
        "kind": "visual",
        "statement": "The closest indexed neighbor has cosine 0.912; 2 ranked visual neighbors are included.",
        "asset_ids": [22, 35],
        "facts": {"metric": "cosine_similarity", "nearest": 0.912, "lowest_included": 0.844}
      },
      {
        "kind": "time",
        "statement": "These 3 indexed frames span 3 capture dates from 2024-05-01 to 2025-06-15.",
        "asset_ids": [10, 22, 35],
        "facts": {"capture_dates": ["2024-05-01", "2025-06-14", "2025-06-15"], "multi_year": true, "extra": null}
      },
      {
        "kind": "camera",
        "statement": "3 of 3 frames report camera \\"ILCE-7RM2\\".",
        "asset_ids": [10, 22, 35],
        "facts": {"value": "ILCE-7RM2", "matching_frames": 3}
      },
      {
        "kind": "lens",
        "statement": "2 of 3 frames report lens \\"FE 35mm F1.4 GM\\".",
        "asset_ids": [10, 22],
        "facts": {"value": "FE 35mm F1.4 GM", "matching_frames": 2, "meta": {"focal_mm": 35}}
      }
    ],
    "sequence_seed": {
      "ordering": "source_then_similarity",
      "description": "Source first, then visual neighbors in descending cosine order.",
      "items": [
        {"position": 1, "asset_id": 10, "role": "source"},
        {"position": 2, "asset_id": 22, "role": "visual_neighbor", "similarity": 0.912},
        {"position": 3, "asset_id": 35, "role": "visual_neighbor", "similarity": 0.844}
      ]
    },
    "limitations": [
      "This report describes local embedding distance and recorded EXIF only.",
      "It does not establish place, identity, event, intention, or story."
    ]
  },
  "basis": {
    "model_id": "embeddinggemma-2",
    "metric": "cosine_similarity",
    "source": "local_contact_embeddings",
    "embedding_provider": "local",
    "interpretation": "Similarity is model evidence, not proof of place, identity, or story."
  },
  "cloud_access": false
}
"""

private let sampleMotifsJSON = """
{
  "mode": "grounded_motif_clusters",
  "indexed_assets": 420,
  "cluster_count": 2,
  "motifs": [
    {
      "id": "motif-101",
      "rank": 1,
      "representative_asset_id": 101,
      "cohesion": 0.876,
      "report": {
        "headline": "Unlabeled visual motif across 2 recorded years",
        "cross_year": true,
        "member_count": 14,
        "capture_date_count": 5,
        "years": ["2024", "2025"],
        "observations": [
          {
            "kind": "visual_cluster",
            "statement": "14 indexed frames share a spherical embedding cluster; mean cosine to its centroid is 0.876.",
            "asset_ids": [101, 202],
            "facts": {
              "algorithm": "deterministic_spherical_kmeans",
              "metric": "cosine_similarity_to_centroid",
              "member_count": 14,
              "representative_asset_id": 101,
              "mean_centroid_similarity": 0.876
            }
          },
          {
            "kind": "time",
            "statement": "Recorded capture dates span 5 dates and 2 years from 2024-03-10 to 2025-11-02.",
            "asset_ids": [101, 202],
            "facts": {"capture_dates": ["2024-03-10", "2025-11-02"], "years": ["2024", "2025"]}
          }
        ],
        "sequence_seed": {
          "ordering": "representative_then_distinct_years_then_centroid_similarity",
          "description": "Centroid representative first, then strongest evidence from distinct recorded years, then remaining members by centroid cosine.",
          "items": [
            {"position": 1, "asset_id": 101, "role": "centroid_representative", "centroid_similarity": 0.93},
            {"position": 2, "asset_id": 202, "role": "distinct_year_evidence", "centroid_similarity": 0.84}
          ]
        },
        "limitations": [
          "This is an unlabeled grouping from local image embeddings and recorded EXIF only.",
          "A cluster is a visual hypothesis, not a named subject or an artistic conclusion."
        ]
      },
      "assets": [
        \(photoJSON(id: 202, name: "year2.ARW", captureAt: "2025:11:02 10:00:00", similarity: 0.84, rank: 2)),
        \(photoJSON(id: 101, name: "rep.ARW", captureAt: "2024:03:10 09:00:00", similarity: 0.93, rank: 1))
      ]
    },
    {
      "id": "motif-303",
      "rank": 2,
      "representative_asset_id": 303,
      "cohesion": 0.901,
      "report": {
        "headline": "Unlabeled visual motif within 2026",
        "cross_year": false,
        "member_count": 6,
        "capture_date_count": 1,
        "years": ["2026"],
        "observations": [],
        "sequence_seed": {
          "ordering": "representative_then_distinct_years_then_centroid_similarity",
          "description": "Centroid representative first.",
          "items": [
            {"position": 1, "asset_id": 303, "role": "centroid_representative", "centroid_similarity": 0.95}
          ]
        },
        "limitations": [
          "This is an unlabeled grouping from local image embeddings and recorded EXIF only."
        ]
      },
      "assets": [
        \(photoJSON(id: 303, name: "single_year.ARW", captureAt: "2026:01:20 15:00:00", similarity: 0.95, rank: 1))
      ]
    }
  ],
  "basis": {
    "model_id": "embeddinggemma-2",
    "metric": "cosine_similarity",
    "source": "local_contact_embeddings",
    "embedding_provider": "local",
    "interpretation": "Similarity is model evidence, not proof of place, identity, or story.",
    "algorithm": "deterministic_spherical_kmeans",
    "labeling": "unlabeled"
  },
  "cloud_access": false,
  "archive_modified": false
}
"""

private final class CuratorStubProtocol: URLProtocol, @unchecked Sendable {
    static let recordedURLs = Mutex<[URL]>([])

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        Self.recordedURLs.withLock { $0.append(url) }
        let body: String
        if url.path == "/api/assets/10/curator" {
            body = sampleCuratorJSON
        } else if url.path == "/api/curator/motifs" {
            body = sampleMotifsJSON
        } else {
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{\"message\":\"Not found\"}".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private func curatorStubClient() throws -> LibraryClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [CuratorStubProtocol.self]
    return try LibraryClient(baseURL: URL(string: "http://127.0.0.1:8766")!, session: URLSession(configuration: configuration))
}

@Suite(.serialized)
struct CuratorCoreTests {
    @Test func decodesGroundedCuratorReportWithHeterogeneousFactsAndSeedOrder() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode(CuratorReportResponse.self, from: Data(sampleCuratorJSON.utf8))

        #expect(decoded.mode == "grounded_curator")
        #expect(decoded.source.id == 10)
        #expect(decoded.neighbors.map(\.id) == [22, 35])
        #expect(decoded.neighbors[0].similarity == 0.912)
        #expect(decoded.report.sourceAssetId == 10)
        #expect(decoded.report.headline == "Visual neighborhood across 3 capture dates")
        #expect(decoded.report.observations.count == 4)
        #expect(decoded.report.observations[0].facts?["metric"] == .string("cosine_similarity"))
        #expect(decoded.report.observations[0].facts?["nearest"] == .double(0.912))
        #expect(decoded.report.observations[1].facts?["capture_dates"] == .array([
            .string("2024-05-01"), .string("2025-06-14"), .string("2025-06-15"),
        ]))
        #expect(decoded.report.observations[1].facts?["multi_year"] == .bool(true))
        #expect(decoded.report.observations[1].facts?["extra"] == .null)
        #expect(decoded.report.observations[2].facts?["matching_frames"] == .int(3))
        #expect(decoded.report.observations[3].facts?["meta"] == .object(["focal_mm": .int(35)]))
        #expect(decoded.report.sequenceSeed.items[0].similarity == nil)
        #expect(decoded.report.sequenceSeed.items[1].score == 0.912)
        #expect(decoded.seedPhotos.map(\.id) == [10, 22, 35])
        #expect(decoded.basis.modelId == "embeddinggemma-2")
        #expect(decoded.basis.algorithm == nil)
        #expect(decoded.cloudAccess == false)
    }

    @Test func decodesMotifClustersWithCrossYearAndSingleYearMotifs() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let decoded = try decoder.decode(MotifClustersResponse.self, from: Data(sampleMotifsJSON.utf8))

        #expect(decoded.mode == "grounded_motif_clusters")
        #expect(decoded.indexedAssets == 420)
        #expect(decoded.clusterCount == 2)
        #expect(decoded.archiveModified == false)
        #expect(decoded.cloudAccess == false)
        #expect(decoded.basis.algorithm == "deterministic_spherical_kmeans")
        #expect(decoded.basis.labeling == "unlabeled")

        #expect(decoded.motifs.count == 2)
        let crossYear = decoded.motifs[0]
        #expect(crossYear.id == "motif-101")
        #expect(crossYear.rank == 1)
        #expect(crossYear.report.crossYear == true)
        #expect(crossYear.report.years == ["2024", "2025"])
        #expect(crossYear.report.memberCount == 14)
        #expect(crossYear.report.captureDateCount == 5)
        #expect(crossYear.representativePhoto?.id == 101)
        // `assets` in JSON was intentionally reversed (202, 101); `seedPhotos` follows `sequence_seed.items` (101, 202).
        #expect(crossYear.seedPhotos.map(\.id) == [101, 202])
        #expect(crossYear.report.sequenceSeed.items[0].centroidSimilarity == 0.93)
        #expect(crossYear.report.sequenceSeed.items[0].score == 0.93)

        let singleYear = decoded.motifs[1]
        #expect(singleYear.report.crossYear == false)
        #expect(singleYear.report.years == ["2026"])
        #expect(singleYear.seedPhotos.map(\.id) == [303])
    }

    @Test func clientConstructsExpectedCuratorAndMotifQueriesWithClamping() async throws {
        CuratorStubProtocol.recordedURLs.withLock { $0.removeAll() }
        let client = try curatorStubClient()

        let report = try await client.curatorReport(for: 10, limit: 18)
        #expect(report.source.id == 10)
        _ = try await client.curatorReport(for: 10, limit: 99)

        let motifs = try await client.curatorMotifs(clusters: 20, limit: 10)
        #expect(motifs.clusterCount == 2)
        _ = try await client.curatorMotifs(clusters: 0, limit: 50)

        let urls = CuratorStubProtocol.recordedURLs.withLock { $0 }
        #expect(urls.count == 4)

        let queryMap: (URL) -> [String: String] = { url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return Dictionary(uniqueKeysWithValues: items.compactMap { item in item.value.map { (item.name, $0) } })
        }

        #expect(urls[0].path == "/api/assets/10/curator")
        #expect(queryMap(urls[0]) == ["limit": "18"])

        #expect(urls[1].path == "/api/assets/10/curator")
        #expect(queryMap(urls[1]) == ["limit": "40"])

        #expect(urls[2].path == "/api/curator/motifs")
        #expect(queryMap(urls[2]) == ["clusters": "20", "limit": "10"])

        #expect(urls[3].path == "/api/curator/motifs")
        #expect(queryMap(urls[3]) == ["clusters": "1", "limit": "24"])
    }
}
