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
        /// Files that are on this Mac, or will be after `pollsUntilDownloaded` questions.
        var files: [Int: String] = [:]
        var downloads: [Int: String] = [:]
        var hasEmbedded = false
        var waitsForSelection = false
        var pollsUntilDownloaded = 2
        var originalPolls = 0
        var originalFailure: String?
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
            case "/api/originals":
                let asked = ids ?? request.url!.query!.dropFirst(4).split(separator: ",").map { Int($0)! }
                if let ids { fixture.originalRequests.append(ids); fixture.originalPolls = 0 }
                else if !fixture.originalRequests.isEmpty { fixture.originalPolls += 1 }
                let isRequested = !fixture.originalRequests.isEmpty
                if isRequested, fixture.originalPolls >= fixture.pollsUntilDownloaded {
                    fixture.files.merge(fixture.downloads) { $1 }
                }
                return json(["originals": asked.map { id -> [String: Any] in
                    let path = fixture.files[id], failure = isRequested ? fixture.originalFailure : nil
                    return ["asset_id": id, "status": path != nil ? "ready" : failure != nil ? "failed" : isRequested ? "downloading" : "missing",
                            "path": path ?? NSNull(), "error": failure ?? NSNull(), "bytes_done": 10_000_000, "bytes_total": 40_000_000,
                            "waiting_for": fixture.waitsForSelection ? "selection" : NSNull(),
                            "embedded": fixture.hasEmbedded ? ["offset": 0, "length": 1, "orientation": 1] : NSNull()]
                }])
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
                                             decode: .milliseconds(5), poll: .milliseconds(20),
                                             shortDwell: .milliseconds(60), dwell: .milliseconds(300)),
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

    private func load(_ photo: Photo?, neighbors: [Photo] = []) -> Task<Void, Never> {
        Task { await loader.load(photo, neighbors: neighbors, client: client, dataID: "d") }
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
        await work.value
        #expect(loader.image?.width == 240 && loader.isLarge && loader.sharpening == .idle)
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
        CloudProtocol.fixture.withLock { $0.contactDelay = 0.6 }
        let work = load(try photo(2))
        try await Task.sleep(for: .milliseconds(30))
        #expect(loader.photoID == 1 && loader.image != nil)
        try await waitUntil { loader.image == nil }
        #expect(loader.photoID == nil)
        try await waitUntil { loader.photoID == 2 }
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

    // MARK: Full resolution

    private func loadFull(_ photo: Photo?, neighbors: [Photo] = [], urgent: Bool = false, automatic: Bool = true) -> Task<Void, Never> {
        Task {
            await loader.loadFull(photo, neighbors: neighbors, client: client, dataID: "d",
                                  request: .init(view: CGSize(width: 300, height: 200), isUrgent: urgent, isAutomatic: automatic))
        }
    }

    private func withFile(_ body: (String) async throws -> Void) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LatentFull-\(UUID().uuidString).jpg")
        try CloudProtocol.jpeg(width: 1200).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try await body(url.path)
    }

    private var requests: [[Int]] { CloudProtocol.fixture.withLock { $0.originalRequests } }

    @Test(.enabled(if: PictureDecoder.isAvailable)) func aPhotoOnThisMacOpensAtFullResolutionWithoutADownload() async throws {
        try await withFile { path in
            CloudProtocol.fixture.withLock { $0.files = [1: path, 2: path] }
            await loadFull(try photo(1), neighbors: [try photo(2)]).value
            #expect(loader.full == .ready && loader.photoID == 1 && loader.picture?.pixelSize == CGSize(width: 1200, height: 800))
            #expect(loader.shownSize?.width == 1200 && requests.isEmpty)
            // The next photo is ready before anybody pages to it, and shows at once.
            #expect(loader.store.storedIDs == [1, 2])
            let work = load(try photo(2))
            try await waitUntil { loader.photoID == 2 }
            #expect(loader.picture != nil && loader.full == .ready)
            await work.value
            #expect(loader.picture != nil)
        }
    }

    @Test(.enabled(if: PictureDecoder.isAvailable)) func zoomingInDownloadsACloudPhotoAtOnceAndShowsProgress() async throws {
        try await withFile { path in
            CloudProtocol.fixture.withLock { $0.downloads = [1: path]; $0.pollsUntilDownloaded = 5 }
            let started = ContinuousClock.now
            let work = loadFull(try photo(1), urgent: true, automatic: false)
            try await waitUntil { if case .downloading(let original) = loader.full { original.bytesDone == 10_000_000 } else { false } }
            #expect(ContinuousClock.now - started < .milliseconds(290) && requests == [[1]])
            await work.value
            #expect(loader.full == .ready && loader.picture != nil)
        }
    }

    @Test func aCloudPhotoDownloadsByItselfOnlyWhenItStaysOnScreen() async throws {
        CloudProtocol.fixture.withLock { $0.originalFailure = "The drive is offline" }
        // A setting turns it off.
        await loadFull(try photo(1), automatic: false).value
        #expect(loader.full == .waiting(bytes: 40_000_000) && requests.isEmpty)
        // Paging on before the time is over asks for nothing.
        let passing = loadFull(try photo(2))
        try await Task.sleep(for: .milliseconds(100))
        passing.cancel()
        await passing.value
        #expect(requests.isEmpty)
        // A whole original is large, so the next photo has to wait until somebody looks at it.
        await loadFull(try photo(5), neighbors: [try photo(6)]).value
        #expect(requests == [[5]])
        CloudProtocol.fixture.withLock { $0.originalRequests = [] }
        // The camera's own picture is small, so it takes less patience than a whole original.
        CloudProtocol.fixture.withLock { $0.hasEmbedded = true }
        let started = ContinuousClock.now
        await loadFull(try photo(3), neighbors: [try photo(4)]).value
        #expect(ContinuousClock.now - started < .milliseconds(280) && requests == [[3, 4]])
        #expect(loader.full == .failed("The drive is offline"))
    }

    @Test func aLargePhotoSaysAtOnceThatItWaitsForTheChosenFiles() async throws {
        CloudProtocol.fixture.withLock { $0.waitsForSelection = true }
        let task = loadFull(try photo(1))
        try await waitUntil { if case .downloading(let own) = loader.full { own.waitingFor == .selection } else { false } }
        #expect(requests.isEmpty)
        task.cancel()
        await task.value
    }

    @Test func aFailedDownloadKeepsThePreview() async throws {
        CloudProtocol.fixture.withLock { $0.originalFailure = "The drive is offline" }
        await load(try photo(1, available: true)).value
        await loadFull(try photo(1), urgent: true).value
        #expect(loader.full == .failed("The drive is offline") && loader.image?.width == 240 && loader.errorMessage == nil)
    }

    @Test func aFileThatIsNoPhotoIsAnErrorAndNotACrash() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("LatentFull-\(UUID().uuidString).ARW")
        try Data("not a photo".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        CloudProtocol.fixture.withLock { $0.files = [1: url.path]; $0.hasEmbedded = true }
        await loadFull(try photo(1)).value
        guard case .failed = loader.full else { Issue.record("The photo did not fail: \(loader.full)"); return }
    }

    @Test(.enabled(if: PictureDecoder.isAvailable)) func theStoreKeepsThePhotosThatPagingNeeds() async throws {
        try await withFile { path in
            let file = PictureFile(url: URL(fileURLWithPath: path)), view = CGSize(width: 300, height: 200)
            let cost = try PictureDecoder.decode(file, fitting: view).cost
            let store = FullPictureStore(budget: cost * 5 / 2)
            let photos = try (1...4).map { try photo($0) }
            store.want([1, 2])
            _ = try await store.picture(photos[0], file: file, view: view)
            _ = try await store.picture(photos[1], file: file, view: view, isAhead: true)
            #expect(store.storedIDs == [1, 2])
            store.want([2, 3])
            #expect(store.hasRoom(for: photos[2]))
            _ = try await store.picture(photos[2], file: file, view: view, isAhead: true)
            #expect(store.storedIDs == [2, 3])
            store.want([2, 3, 4])
            #expect(!store.hasRoom(for: photos[3]))
            // A photo that changed on disk is a different photo.
            #expect(store.ready(photos[1]) != nil)
            store.close(after: .milliseconds(10))
            try await waitUntil { store.storedIDs.isEmpty }
        }
    }

    @Test func aSelectionReportsItsProgressAndResult() async throws {
        let download = OriginalsDownloadModel(client: client, poll: .milliseconds(20))
        download.start([1, 2], dataID: "d")
        try await waitUntil { download.progress != nil }
        #expect(DownloadText.line(try #require(download.progress)).hasPrefix("0 of 2 RAW files on this Mac"))
        try await waitUntil { download.result != nil }
        #expect(download.progress == nil && download.result == "2 RAW files are on this Mac")

        // The result leaves with the photos it belongs to.
        let model = LibraryModel(client: client, preferences: MemoryPreferences())
        model.originalsDownload.start([1, 2], dataID: "d")
        try await waitUntil { model.originalsDownload.result != nil }
        model.source = .library(date: nil)
        #expect(model.originalsDownload.result != nil)
        model.source = .starred
        #expect(model.originalsDownload.result == nil)

        CloudProtocol.fixture.withLock { $0.selectionFails = true }
        download.start([1, 2], dataID: "d")
        try await waitUntil { download.errorMessage != nil }
        #expect(download.errorMessage == "The drive is offline" && download.progress?.ready == 1)
        download.stop()
        try await waitUntil { CloudProtocol.fixture.withLock { $0.selections.last == [] } }
        #expect(download.progress == nil && download.errorMessage == nil)
    }

    @Test func aDownloadSaysHowLongItStillTakesOrWhyItWaits() throws {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        func line(_ done: Int, speed: String = "null", retrying: Bool = false, status: String = "downloading",
                  waitingFor: String = "null") throws -> String {
            DownloadText.line(try decoder.decode(LocalOriginal.self, from: Data(#"""
                {"asset_id":1,"status":"\#(status)","path":null,"error":null,"bytes_done":\#(done),"bytes_total":40000000,
                 "bytes_per_second":\#(speed),"retrying":\#(retrying),"waiting_for":\#(waitingFor)}
                """#.utf8)))
        }
        #expect(try line(0).hasPrefix("Waiting for full resolution"))
        #expect(try line(20_000_000, speed: "2000000").hasSuffix("/s · 10 s left"))
        #expect(try line(1_000_000, speed: "100000").hasSuffix("7 min left"))
        #expect(try line(1_000_000, speed: "100000", retrying: true).hasPrefix("Connection lost"))
        #expect(try line(0, status: "queued", waitingFor: #""selection""#).hasPrefix("Full resolution waits for the RAW files you chose"))

        func chosen(_ done: Int, waitingFor: String = "null", speed: String = "null") throws -> String {
            DownloadText.line(try decoder.decode(OriginalsDownload.self, from: Data(#"""
                {"total":1,"ready":0,"failed":0,"active":true,"bytes_done":\#(done),"bytes_total":80000000,"error":null,
                 "bytes_per_second":\#(speed),"retrying":false,"waiting_for":\#(waitingFor)}
                """#.utf8)))
        }
        #expect(try chosen(0, waitingFor: #""photo""#).contains("Waiting for the photo on screen"))
        #expect(try chosen(0).contains("Waiting for the cloud drive"))
        #expect(try chosen(40_000_000, speed: "1000000").hasSuffix("40 s left"))
    }
}
