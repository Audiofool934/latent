import Foundation
import LatentCore
import Synchronization
import Testing
@testable import LatentApp

private struct CancellableCuratorWork: @unchecked Sendable { let item: DispatchWorkItem }

private struct CuratorServerState: Sendable {
    var ready = true
    var instanceID = "11111111-2222-3333-4444-555555555555"
    var dataID = "lib-alpha"
    var curatorDelayByAsset: [Int: TimeInterval] = [:]
    var curatorErrorByAsset: [Int: (Int, String)] = [:]
    var motifsDelayByClusters: [Int: TimeInterval] = [:]
    var motifsErrorByClusters: [Int: (Int, String)] = [:]
}

private func makePhotoJSON(id: Int, name: String, captureAt: String, similarity: Double? = nil) -> String {
    let sim = similarity.map { ",\"similarity\":\($0)" } ?? ""
    return """
    {"id":\(id),"name":"\(name)","remote_path":"/Archive/\(name)","provider":"local","fingerprint":"fp-\(id)",
     "size_bytes":2048,"capture_at":"\(captureAt)","camera_model":"ILCE-7RM2","lens_model":"FE 35mm",
     "preview_width":1600,"preview_height":1066,"contact_url":"/media/contact/\(id).jpg",
     "preview_url":"/media/preview/\(id).jpg","preview_available":true\(sim)}
    """
}

private func makeCuratorPayload(sourceID: Int, neighborIDs: [Int]) -> String {
    let source = makePhotoJSON(id: sourceID, name: "photo-\(sourceID).ARW", captureAt: "2024:05:01 10:00:00")
    let neighbors = neighborIDs.enumerated().map { index, id in
        let score = max(0.5, 0.95 - Double(index) * 0.05)
        return makePhotoJSON(id: id, name: "photo-\(id).ARW", captureAt: "2025:06:0\(index + 1) 12:00:00", similarity: score)
    }.joined(separator: ",")
    let seedItems = (["""
      {"position":1,"asset_id":\(sourceID),"role":"source"}
      """] + neighborIDs.enumerated().map { index, id in
        let score = max(0.5, 0.95 - Double(index) * 0.05)
        return """
        {"position":\(index + 2),"asset_id":\(id),"role":"visual_neighbor","similarity":\(score)}
        """
    }).joined(separator: ",")
    return """
    {
      "mode":"grounded_curator",
      "source":\(source),
      "neighbors":[\(neighbors)],
      "report":{
        "source_asset_id":\(sourceID),
        "headline":"Visual neighborhood for photo \(sourceID)",
        "observations":[
          {"kind":"visual","statement":"Closest neighbor matches photo \(sourceID).","asset_ids":[\(neighborIDs.map(String.init).joined(separator: ","))],"facts":{"nearest":0.95}}
        ],
        "sequence_seed":{
          "ordering":"source_then_similarity",
          "description":"Source first, then visual neighbors.",
          "items":[\(seedItems)]
        },
        "limitations":["Local embeddings and EXIF only."]
      },
      "basis":{"model_id":"local-test","metric":"cosine_similarity","source":"local_contact_embeddings","embedding_provider":"local","interpretation":"Evidence only."},
      "cloud_access":false
    }
    """
}

private func makeMotifsPayload(clusters: Int, firstAssetIDs: [Int]) -> String {
    let repID = firstAssetIDs[0]
    let assetsJSON = firstAssetIDs.enumerated().map { index, id in
        makePhotoJSON(id: id, name: "motif-\(clusters)-\(id).ARW", captureAt: "202\(4 + (index % 2)):04:10 09:00:00", similarity: 0.92 - Double(index) * 0.03)
    }.joined(separator: ",")
    let seedItems = firstAssetIDs.enumerated().map { index, id in
        let role = index == 0 ? "centroid_representative" : "distinct_year_evidence"
        return """
        {"position":\(index + 1),"asset_id":\(id),"role":"\(role)","centroid_similarity":\(0.92 - Double(index) * 0.03)}
        """
    }.joined(separator: ",")
    return """
    {
      "mode":"grounded_motif_clusters",
      "indexed_assets":120,
      "cluster_count":\(clusters),
      "motifs":[
        {
          "id":"motif-\(repID)",
          "rank":1,
          "representative_asset_id":\(repID),
          "cohesion":0.89,
          "report":{
            "headline":"Unlabeled visual motif (\(clusters) clusters)",
            "cross_year":true,
            "member_count":\(firstAssetIDs.count),
            "capture_date_count":2,
            "years":["2024","2025"],
            "observations":[
              {"kind":"visual_cluster","statement":"Clustered \(firstAssetIDs.count) frames.","asset_ids":[\(firstAssetIDs.map(String.init).joined(separator: ","))],"facts":{"member_count":\(firstAssetIDs.count)}}
            ],
            "sequence_seed":{
              "ordering":"representative_then_distinct_years_then_centroid_similarity",
              "description":"Representative first, then distinct years.",
              "items":[\(seedItems)]
            },
            "limitations":["Unlabeled visual grouping only."]
          },
          "assets":[\(assetsJSON)]
        }
      ],
      "basis":{"model_id":"local-test","metric":"cosine_similarity","source":"local_contact_embeddings","embedding_provider":"local","interpretation":"Evidence only.","algorithm":"deterministic_spherical_kmeans","labeling":"unlabeled"},
      "cloud_access":false,
      "archive_modified":false
    }
    """
}

private final class CuratorAppStubProtocol: URLProtocol, @unchecked Sendable {
    static let state = Mutex<CuratorServerState>(CuratorServerState())
    private let work = Mutex<CancellableCuratorWork?>(nil)

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let snapshot = Self.state.withLock { $0 }

        if url.path == "/health" {
            guard snapshot.ready else {
                client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
                return
            }
            let body = """
            {"status":"ok","service":"latent","protocol_version":1,"service_version":"0.1.0",
             "instance_id":"\(snapshot.instanceID)","pid":99,"data_id":"\(snapshot.dataID)"}
            """
            respond(url: url, status: 200, body: body)
            return
        }

        if url.path == "/api/library" {
            let body = """
            {"dates":[{"capture_date":"2024-05-01","asset_count":2}],"cached_assets":2,"workspace":{"writable":true}}
            """
            respond(url: url, status: 200, body: body)
            return
        }

        if url.path == "/api/sequences" {
            respond(url: url, status: 200, body: "{\"sequences\":[],\"folders\":[]}")
            return
        }

        if url.path == "/api/assets" {
            let body = """
            {"total":2,"has_more":false,"next_offset":null,"assets":[
              \(makePhotoJSON(id: 1, name: "photo-1.ARW", captureAt: "2024:05:01 10:00:00")),
              \(makePhotoJSON(id: 2, name: "photo-2.ARW", captureAt: "2024:05:01 11:00:00"))
            ]}
            """
            respond(url: url, status: 200, body: body)
            return
        }

        if url.path.hasPrefix("/api/assets/"), url.path.hasSuffix("/curator") {
            let parts = url.path.split(separator: "/")
            let assetID = Int(parts[2]) ?? 0
            let delay = snapshot.curatorDelayByAsset[assetID] ?? 0
            let responsePair: (Int, String)
            if let err = snapshot.curatorErrorByAsset[assetID] {
                responsePair = (err.0, "{\"message\":\"\(err.1)\"}")
            } else {
                let neighbors = assetID == 1 ? [11, 12] : [21, 22, 23]
                responsePair = (200, makeCuratorPayload(sourceID: assetID, neighborIDs: neighbors))
            }
            scheduleResponse(url: url, delay: delay, status: responsePair.0, body: responsePair.1)
            return
        }

        if url.path == "/api/curator/motifs" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let clusters = Int(query.first(where: { $0.name == "clusters" })?.value ?? "12") ?? 12
            let delay = snapshot.motifsDelayByClusters[clusters] ?? 0
            let responsePair: (Int, String)
            if let err = snapshot.motifsErrorByClusters[clusters] {
                responsePair = (err.0, "{\"message\":\"\(err.1)\"}")
            } else {
                let ids = clusters == 8 ? [801, 802, 803] : [2001, 2002, 2003]
                responsePair = (200, makeMotifsPayload(clusters: clusters, firstAssetIDs: ids))
            }
            scheduleResponse(url: url, delay: delay, status: responsePair.0, body: responsePair.1)
            return
        }

        respond(url: url, status: 404, body: "{\"message\":\"Unhandled path \(url.path)\"}")
    }

    private func scheduleResponse(url: URL, delay: TimeInterval, status: Int, body: String) {
        if delay <= 0 {
            respond(url: url, status: status, body: body)
            return
        }
        let item = DispatchWorkItem { [weak self] in
            self?.respond(url: url, status: status, body: body)
        }
        work.withLock { $0 = CancellableCuratorWork(item: item) }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func respond(url: URL, status: Int, body: String) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {
        work.withLock { $0?.item.cancel() }
    }
}

@MainActor private func makeModel() throws -> LibraryModel {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [CuratorAppStubProtocol.self]
    let client = try LibraryClient(
        baseURL: URL(string: "http://127.0.0.1:8766")!,
        session: URLSession(configuration: configuration)
    )
    return LibraryModel(client: client, preferences: MemoryPreferences())
}

private func makePhoto(id: Int) throws -> Photo {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(Photo.self, from: Data(makePhotoJSON(id: id, name: "photo-\(id).ARW", captureAt: "2024:05:01 10:00:00").utf8))
}

@MainActor
private func waitUntil(_ condition: @escaping @MainActor () -> Bool, timeout: Duration = .seconds(5)) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while !condition() {
        guard ContinuousClock.now < deadline else {
            throw CancellationError()
        }
        try await Task.sleep(for: .milliseconds(25))
    }
}

@MainActor @Suite(.serialized)
struct CuratorAppTests {
    @Test func loadsCuratorReportAndCreatesOrderedSequenceDraftBoundToLibrary() async throws {
        CuratorAppStubProtocol.state.withLock { $0 = CuratorServerState(dataID: "lib-alpha") }
        let model = try makeModel()
        try await model.service.connect()
        defer { model.shutdownService() }

        let photo = try makePhoto(id: 1)
        await model.loadCuratorReport(for: photo)

        #expect(model.curatorError == nil)
        #expect(!model.curatorLoading)
        #expect(model.curatorDataID == "lib-alpha")
        #expect(model.curatorReport?.source.id == 1)
        #expect(model.curatorReport?.neighbors.map(\.id) == [11, 12])

        let draft = try #require(model.createSequenceFromCuratorSeed())
        #expect(model.sequenceEditor?.id == draft.id)
        #expect(draft.adding.map(\.id) == [1, 11, 12])
        #expect(draft.dataID == "lib-alpha")

        // Switching libraries must prevent saving a draft bound to the old library.
        CuratorAppStubProtocol.state.withLock { $0.ready = false }
        try await waitUntil { !model.service.isConnected }
        model.serviceStateChanged()
        CuratorAppStubProtocol.state.withLock {
            $0.ready = true
            $0.instanceID = "22222222-3333-4444-5555-666666666666"
            $0.dataID = "lib-beta"
        }
        try await model.service.connect()
        #expect(model.service.identity?.dataId == "lib-beta")
        draft.name = "Wrong library test"
        let saved = await model.saveSequence(draft)
        #expect(!saved)
        #expect(draft.errorMessage?.contains("another library") == true)
    }

    @Test func loadsMotifsAndCreatesOrderedSequenceDraftBoundToLibrary() async throws {
        CuratorAppStubProtocol.state.withLock { $0 = CuratorServerState(dataID: "lib-motifs") }
        let model = try makeModel()
        try await model.service.connect()
        defer { model.shutdownService() }

        await model.loadMotifs(clusters: 8)

        #expect(model.motifsError == nil)
        #expect(!model.motifsLoading)
        #expect(model.motifsDataID == "lib-motifs")
        #expect(model.motifClusterCount == 8)
        let motif = try #require(model.motifClusters?.motifs.first)
        #expect(motif.id == "motif-801")
        #expect(motif.seedPhotos.map(\.id) == [801, 802, 803])

        let draft = try #require(model.createSequenceFromMotif(motif))
        #expect(model.sequenceEditor?.id == draft.id)
        #expect(draft.adding.map(\.id) == [801, 802, 803])
        #expect(draft.dataID == "lib-motifs")
    }

    @Test func newerCuratorAndMotifRequestsWinOverSlowerEarlierRequests() async throws {
        CuratorAppStubProtocol.state.withLock {
            $0 = CuratorServerState(
                dataID: "lib-race",
                curatorDelayByAsset: [1: 0.22, 2: 0.02],
                motifsDelayByClusters: [8: 0.22, 20: 0.02]
            )
        }
        let model = try makeModel()
        try await model.service.connect()
        defer { model.shutdownService() }

        let photo1 = try makePhoto(id: 1)
        let photo2 = try makePhoto(id: 2)

        async let slowCurator: Void = model.loadCuratorReport(for: photo1)
        try await Task.sleep(for: .milliseconds(25))
        async let fastCurator: Void = model.loadCuratorReport(for: photo2)
        _ = await (slowCurator, fastCurator)

        #expect(model.curatorReport?.source.id == 2)
        #expect(model.curatorReport?.neighbors.map(\.id) == [21, 22, 23])
        #expect(!model.curatorLoading)
        #expect(model.curatorError == nil)

        async let slowMotifs: Void = model.loadMotifs(clusters: 8)
        try await Task.sleep(for: .milliseconds(25))
        async let fastMotifs: Void = model.loadMotifs(clusters: 20)
        _ = await (slowMotifs, fastMotifs)

        #expect(model.motifClusters?.clusterCount == 20)
        #expect(model.motifClusters?.motifs.first?.id == "motif-2001")
        #expect(!model.motifsLoading)
        #expect(model.motifsError == nil)
    }

    @Test func libraryDataIDChangeDiscardsInFlightCuratorAndMotifResponses() async throws {
        CuratorAppStubProtocol.state.withLock {
            $0 = CuratorServerState(
                dataID: "lib-old",
                curatorDelayByAsset: [1: 2.6],
                motifsDelayByClusters: [12: 2.6]
            )
        }
        let model = try makeModel()
        try await model.service.connect()
        defer { model.shutdownService() }

        let photo1 = try makePhoto(id: 1)
        let curatorTask = Task { await model.loadCuratorReport(for: photo1) }
        let motifsTask = Task { await model.loadMotifs(clusters: 12) }

        try await Task.sleep(for: .milliseconds(50))
        CuratorAppStubProtocol.state.withLock {
            $0.instanceID = "33333333-4444-5555-6666-777777777777"
            $0.dataID = "lib-new"
        }
        // Wait for the health monitor to detect the changed service instance, then reconnect to lib-new
        // without bumping curator/motif generations, verifying the dataID guard itself discards stale data.
        try await waitUntil { !model.service.isConnected }
        try await model.service.connect()
        #expect(model.service.identity?.dataId == "lib-new")

        await curatorTask.value
        await motifsTask.value

        #expect(model.curatorReport == nil)
        #expect(model.curatorDataID == nil)
        #expect(model.motifClusters == nil)
        #expect(model.motifsDataID == nil)
        #expect(!model.curatorLoading)
        #expect(!model.motifsLoading)
    }

    @Test func surfacesServerErrorsWithoutStaleOverwrite() async throws {
        CuratorAppStubProtocol.state.withLock {
            $0 = CuratorServerState(
                dataID: "lib-err",
                curatorErrorByAsset: [1: (400, "curator index has no completed vectors")],
                motifsErrorByClusters: [12: (400, "curator index has no completed vectors")]
            )
        }
        let model = try makeModel()
        try await model.service.connect()
        defer { model.shutdownService() }

        let photo1 = try makePhoto(id: 1)
        await model.loadCuratorReport(for: photo1)
        #expect(model.curatorReport == nil)
        #expect(model.curatorError == "curator index has no completed vectors")
        #expect(!model.curatorLoading)

        await model.loadMotifs(clusters: 12)
        #expect(model.motifClusters == nil)
        #expect(model.motifsError == "curator index has no completed vectors")
        #expect(!model.motifsLoading)
    }
}
