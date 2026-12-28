import CoreGraphics
import Foundation
import ImageIO
import LatentCore
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import LatentApp

/// A service whose large previews and originals live on a slow cloud drive.
private final class CloudProtocol: URLProtocol, @unchecked Sendable {
    struct Fixture: Sendable {
        var contactDelay = 0.0
        /// Answers of `/api/previews` before the large preview is ready.
        var pollsUntilReady = 2
        var failure: String?
        var missingLarge = false
        var inCloud = true
        var previewRequests: [[Int]] = []
        var originalRequests: [[Int]] = []
        var selections: [[Int]] = []
        var selectionPolls = 0
        var selectionFails = false
        var polls = 0
    }
    static let fixture = Mutex(Fixture())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    static func jpeg(width: Int) -> Data {
        let context = CGContext(data: nil, width: width, height: width * 2 / 3, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 0.3, green: 0.5, blue: 0.4, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: width))
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        CGImageDestinationFinalize(destination)
        return data as Data
    }

    override func startLoading() {
        var ids: [Int]?
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data(), bytes = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&bytes, maxLength: bytes.count), count > 0 { body.append(contentsOf: bytes.prefix(count)) }
            ids = (try! JSONSerialization.jsonObject(with: body) as? [String: Any])?["asset_ids"] as? [Int]
        }
        let path = request.url!.path
        let (status, data, delay) = Self.fixture.withLock { fixture -> (Int, Data, Double) in
            func json(_ object: [String: Any]) -> (Int, Data, Double) { (200, try! JSONSerialization.data(withJSONObject: object), 0) }
            switch path {
            case _ where path.hasPrefix("/media/contact/"): return (200, Self.jpeg(width: 48), fixture.contactDelay)
            case _ where path.hasPrefix("/media/large/"): return (fixture.missingLarge ? 404 : 200, Self.jpeg(width: 240), 0)
            case "/media/fetched": return (200, Self.jpeg(width: 240), 0)
            case "/api/previews":
                if let ids { fixture.previewRequests.append(ids); fixture.polls = 0 } else { fixture.polls += 1 }
                let id = ids?.first ?? Int(request.url!.query!.split(separator: "=")[1])!
                let ready = fixture.polls >= fixture.pollsUntilReady
                let state = fixture.failure != nil ? "failed" : ready ? "ready" : "loading"
                return json(["previews": [["asset_id": id, "status": state, "error": fixture.failure ?? NSNull(),
                                           "preview_url": state == "ready" ? "/media/fetched" : NSNull(), "in_cloud": fixture.inCloud]]])
            case "/api/develop/originals":
                fixture.originalRequests.append(ids ?? [])
                return json(["originals": []])
            case "/api/originals/selection":
                if let ids { fixture.selections.append(ids); fixture.selectionPolls = 0 } else { fixture.selectionPolls += 1 }
                let done = fixture.selectionPolls >= 2, failed = done && fixture.selectionFails
                return json(["total": 2, "ready": failed ? 1 : done ? 2 : 0, "failed": failed ? 1 : 0, "active": !done,
                             "bytes_done": done ? 80 : 20, "bytes_total": 80, "error": failed ? "The drive is offline" : NSNull()])
            default: return (404, Data(), 0)
            }
        }
        let respond = { @Sendable [self] in
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                                headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        if delay > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: respond) } else { respond() }
    }
}

@MainActor @Suite(.serialized) struct PreviewLoaderTests {
    private let client: LibraryClient
    private let loader: PreviewLoader

    init() throws {
        CloudProtocol.fixture.withLock { $0 = .init() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CloudProtocol.self]
        let session = URLSession(configuration: configuration)
        client = try LibraryClient(baseURL: URL(string: "http://127.0.0.1:1")!, session: session)
        loader = PreviewLoader(timing: .init(previousPhoto: .milliseconds(120), settle: .milliseconds(20),
                                             poll: .milliseconds(20), dwell: .milliseconds(60)),
                               pipeline: ImagePipeline(session: session))
    }

    private func photo(_ id: Int, available: Bool = false, name: String = "A.ARW") throws -> Photo {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(Photo.self, from: Data(#"""
            {"id":\#(id),"name":"\#(name)","remote_path":"/\#(id)","provider":"fixture","fingerprint":"f","size_bytes":1,
             "contact_url":"/media/contact/\#(id)","preview_url":"/media/\#(available ? "large" : "contact")/\#(id)","preview_available":\#(available)}
            """#.utf8))
    }

    private func load(_ photo: Photo?, neighbors: [Photo] = [], fetchesOriginals: Bool = false) -> Task<Void, Never> {
        Task { await loader.load(photo, neighbors: neighbors, client: client, dataID: "d", fetchesOriginals: fetchesOriginals) }
    }

    private func waitUntil(line: Int = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out at line \(line)")
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    @Test func aCloudPhotoShowsItsContactImageUntilTheLargePreviewArrives() async throws {
        CloudProtocol.fixture.withLock { $0.pollsUntilReady = 10 }
        let work = load(try photo(1), neighbors: [try photo(2), try photo(3)])
        try await waitUntil { loader.sharpening == .loading }
        #expect(loader.photoID == 1 && loader.image?.width == 48 && !loader.isLarge)
        loader.zoom = 3
        await work.value
        #expect(loader.image?.width == 240 && loader.isLarge && loader.sharpening == .idle)
        #expect(loader.zoom == 3)
        #expect(CloudProtocol.fixture.withLock { $0.previewRequests } == [[1, 2, 3]])
    }

    @Test func aPhotoWithALocalPreviewAsksTheCloudForNothing() async throws {
        await load(try photo(1, available: true), neighbors: [try photo(2, available: true)]).value
        #expect(loader.image?.width == 240 && loader.isLarge)
        #expect(CloudProtocol.fixture.withLock { $0.previewRequests.isEmpty && $0.polls == 0 })
    }

    @Test func aPreviewThatLeftTheCacheIsFetchedAgain() async throws {
        CloudProtocol.fixture.withLock { $0.missingLarge = true }
        await load(try photo(1, available: true)).value
        #expect(loader.image?.width == 240 && loader.isLarge && loader.errorMessage == nil)
        #expect(CloudProtocol.fixture.withLock { $0.previewRequests } == [[1]])
    }

    @Test func thePhotoBeforeStaysOnlyForAMoment() async throws {
        await load(try photo(1, available: true)).value
        loader.zoom = 2
        CloudProtocol.fixture.withLock { $0.contactDelay = 0.6 }
        let work = load(try photo(2))
        try await Task.sleep(for: .milliseconds(30))
        #expect(loader.photoID == 1 && loader.image != nil && loader.zoom == 2)
        try await waitUntil { loader.image == nil }
        #expect(loader.photoID == nil)
        try await waitUntil { loader.photoID == 2 }
        #expect(loader.zoom == 1)
        await work.value
    }

    @Test func pagingOnDoesNotKeepAnOldPhotoLonger() async throws {
        await load(try photo(1, available: true)).value
        CloudProtocol.fixture.withLock { $0.contactDelay = 5 }
        let started = ContinuousClock.now
        for id in 2...40 where loader.image != nil {
            let work = load(try photo(id))
            try await Task.sleep(for: .milliseconds(25))
            work.cancel()
        }
        #expect(loader.image == nil)
        #expect(ContinuousClock.now - started < .milliseconds(800))
        #expect(CloudProtocol.fixture.withLock { $0.previewRequests.isEmpty })
    }

    @Test func aFailedPreviewKeepsTheContactImageAndCanBeTriedAgain() async throws {
        CloudProtocol.fixture.withLock { $0.failure = "The drive is offline" }
        await load(try photo(1)).value
        #expect(loader.sharpening == .failed("The drive is offline"))
        #expect(loader.image?.width == 48 && loader.errorMessage == nil)
        CloudProtocol.fixture.withLock { $0.failure = nil }
        await load(try photo(1)).value
        #expect(loader.isLarge && loader.sharpening == .idle)
    }

    @Test func onlyARAWFileThatStaysOnScreenIsDownloaded() async throws {
        let requests = { CloudProtocol.fixture.withLock { $0.originalRequests } }
        await load(try photo(1)).value
        await load(try photo(2, name: "B.JPG"), fetchesOriginals: true).value
        CloudProtocol.fixture.withLock { $0.inCloud = false }
        await load(try photo(3), fetchesOriginals: true).value
        #expect(requests().isEmpty)
        CloudProtocol.fixture.withLock { $0.inCloud = true }
        await load(try photo(4), fetchesOriginals: true).value
        #expect(requests() == [[4]])
    }

    @Test func aSelectionReportsItsProgressAndResult() async throws {
        let download = OriginalsDownloadModel(client: client, poll: .milliseconds(20))
        var notices: [String] = []
        download.notify = { notices.append($0) }
        download.start([1, 2], dataID: "d")
        try await waitUntil { download.progress != nil }
        #expect(OriginalsDownloadBar.summary(try #require(download.progress)).hasPrefix("0 of 2 RAW files on this Mac"))
        try await waitUntil { !notices.isEmpty }
        #expect(download.progress == nil && notices == ["2 RAW files are on this Mac"])

        CloudProtocol.fixture.withLock { $0.selectionFails = true }
        download.start([1, 2], dataID: "d")
        try await waitUntil { download.errorMessage != nil }
        #expect(download.errorMessage == "The drive is offline" && download.progress?.ready == 1)
        download.stop()
        try await waitUntil { CloudProtocol.fixture.withLock { $0.selections.last == [] } }
        #expect(download.progress == nil && download.errorMessage == nil)
    }

    @Test func aDownloadSaysHowLongItStillTakes() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        func progress(_ done: Int, speed: String, retrying: Bool = false) throws -> OriginalProgress {
            OriginalProgress(original: try decoder.decode(LocalOriginal.self, from: Data(#"""
                {"asset_id":1,"status":"downloading","path":null,"error":null,"bytes_done":\#(done),"bytes_total":40000000,
                 "bytes_per_second":\#(speed),"retrying":\#(retrying)}
                """#.utf8)))
        }
        #expect(try progress(0, speed: "null").title == "Waiting for the original…")
        #expect(try progress(20_000_000, speed: "2000000").detail.hasSuffix("10 s left"))
        #expect(try progress(1_000_000, speed: "100000").detail.hasSuffix("7 min left"))
        #expect(try progress(1_000_000, speed: "100000", retrying: true).title.hasPrefix("The connection stopped"))
    }
}
