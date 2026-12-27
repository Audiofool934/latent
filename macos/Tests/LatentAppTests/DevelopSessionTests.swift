import Foundation
import LatentCore
import LatentDevelop
import SampleRAW
import Synchronization
import Testing
@testable import LatentApp

private final class DevelopProtocol: URLProtocol, @unchecked Sendable {
    struct Fixture: Sendable {
        var exposures: [Double] = []
        var expected: [String?] = []
        /// The version stamp that the workspace holds.
        var stored: String?
        var original = ""
        /// Holds back the answer to a save, and to a request for an original, as a busy service does.
        var saveDelay = 0.0, originalDelay = 0.0
    }
    static let fixture = Mutex(Fixture())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var sent: [String: Any]?
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var body = Data(), bytes = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&bytes, maxLength: bytes.count), count > 0 { body.append(contentsOf: bytes.prefix(count)) }
            sent = try! JSONSerialization.jsonObject(with: body) as? [String: Any]
        }
        let isOriginal = request.url!.path == "/api/develop/originals"
        let delay = Self.fixture.withLock { isOriginal ? $0.originalDelay : sent == nil ? 0 : $0.saveDelay }
        guard delay > 0 else { answer(sent, isOriginal: isOriginal); return }
        let body = SentBody(value: sent)
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { self.answer(body.value, isOriginal: isOriginal) }
    }

    private struct SentBody: @unchecked Sendable { let value: [String: Any]? }

    private func answer(_ sent: [String: Any]?, isOriginal: Bool) {
        let (status, object) = Self.fixture.withLock { fixture -> (Int, [String: Any]) in
            if isOriginal {
                return (200, ["originals": [["asset_id": 1, "status": "ready", "path": fixture.original,
                                             "error": NSNull(), "bytes_done": 1, "bytes_total": 1]]])
            }
            guard let sent else {
                return (200, ["asset_id": 1, "recipe": ["version": 1], "updated_at": fixture.stored ?? NSNull(), "data_id": "fixture"])
            }
            let expected = sent["expected_updated_at"] as? String
            guard expected == fixture.stored else { return (409, ["message": "Changed somewhere else"]) }
            let recipe = sent["recipe"] as! [String: Any]
            fixture.exposures.append(recipe["exposure"] as? Double ?? 0)
            fixture.expected.append(expected)
            fixture.stored = "save-\(fixture.exposures.count)"
            return (200, ["asset_id": 1, "recipe": recipe, "updated_at": fixture.stored!, "data_id": "fixture"])
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                            headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: object))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor @Suite(.serialized) struct DevelopSessionTests {
    private let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }()

    private func makeClient() throws -> LibraryClient {
        DevelopProtocol.fixture.withLock { $0 = .init() }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DevelopProtocol.self]
        return try LibraryClient(baseURL: URL(string: "http://127.0.0.1:1")!, session: URLSession(configuration: configuration))
    }

    private func makePhoto(_ name: String = "1.ARW") throws -> Photo {
        try decoder.decode(Photo.self, from: Data(#"""
            {"id":1,"name":"\#(name)","remote_path":"/1.ARW","provider":"fixture","fingerprint":"f","size_bytes":1,
             "capture_at":null,"contact_url":"/c","preview_url":"/p","preview_available":false}
            """#.utf8))
    }

    private func makeSession() throws -> DevelopSession {
        let client = try makeClient()
        let saved = try decoder.decode(SavedDevelop<DevelopRecipe>.self,
            from: Data(#"{"asset_id":1,"recipe":null,"updated_at":null,"data_id":"fixture"}"#.utf8))
        return DevelopSession(photo: try makePhoto(), saved: saved, client: client)
    }

    private func exposure(_ value: Double) -> DevelopRecipe {
        var recipe = DevelopRecipe()
        recipe.exposure = value
        return recipe
    }

    @Test func oneDragIsOneUndoStep() async throws {
        let session = try makeSession()
        session.beginAdjusting()
        for value in [0.1, 0.5, 0.9] { session.change(exposure(value)) }
        session.endAdjusting()
        session.change(exposure(2))
        session.undo()
        #expect(session.recipe.exposure == 0.9)
        session.undo()
        #expect(session.recipe.isNeutral && session.undoSteps.isEmpty)
        session.redo()
        #expect(session.recipe.exposure == 0.9)
        session.change(exposure(-1))
        #expect(session.redoSteps.isEmpty)
        // A click on a slider that changes nothing leaves no empty step behind.
        let steps = session.undoSteps
        session.beginAdjusting()
        session.endAdjusting()
        #expect(session.undoSteps == steps)
        await session.save()
    }

    @Test func savesShortlyAfterTheLastChangeAndTracksTheStoredVersion() async throws {
        let session = try makeSession()
        for value in [0.1, 0.2, 0.3] { session.change(exposure(value)) }
        #expect(session.saveState == .waiting)
        try await waitUntil { session.saveState == .saved }
        session.change(exposure(1))
        #expect(await session.save())
        #expect(DevelopProtocol.fixture.withLock { $0.exposures } == [0.3, 1])
        #expect(DevelopProtocol.fixture.withLock { $0.expected } == [nil, "save-1"])
        #expect(!session.needsSave)
    }

    @Test func aConflictKeepsTheEditAndSavingAgainWins() async throws {
        let session = try makeSession()
        DevelopProtocol.fixture.withLock { $0.stored = "someone-else" }
        session.change(exposure(1))
        #expect(await !session.save())
        #expect(session.saveState == .failed("Changed somewhere else"))
        #expect(session.recipe.exposure == 1 && session.needsSave)
        #expect(await session.saveAgain())
        #expect(DevelopProtocol.fixture.withLock { $0.exposures } == [1])
        #expect(session.saveState == .saved && !session.needsSave)
    }

    @Test(.enabled(if: DevelopRenderer.device != nil, "This Mac has no graphics processor for tests"))
    func quittingWaitsForTheEditAndTheExport() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LatentDevelopModel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appendingPathComponent("sample.dng")
        try SampleRAW.write(to: raw)
        let model = DevelopModel(client: try makeClient(), preferences: MemoryPreferences())
        DevelopProtocol.fixture.withLock { $0.original = raw.path }
        var notices: [String] = []
        model.notify = { notices.append($0) }
        model.fitLongEdge = 640
        model.open(try makePhoto(), next: [], dataID: "fixture")
        try await waitUntil { model.phase == .ready }
        #expect(!model.isBusy)

        model.set(.exposure, to: 1)
        model.exportFolder = folder
        model.export()
        #expect(model.isBusy && model.isExporting && model.hasUnsavedEdits)
        // Leaving the photo keeps both running, and the result is still reported.
        model.close()
        await model.finishWork()
        #expect(!model.isBusy)
        #expect(DevelopProtocol.fixture.withLock { $0.exposures } == [1])
        #expect(notices == ["Exported 1_Latent.heic"])
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() == ["1_Latent.heic", "sample.dng"])
    }

    /// The settings were once read while the save was still running, so the photo came back without its edit.
    @Test(.enabled(if: DevelopRenderer.device != nil, "This Mac has no graphics processor for tests"))
    func reopeningAPhotoWhileItsEditIsSavingKeepsTheEdit() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LatentDevelopReopen-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appendingPathComponent("sample.dng")
        try SampleRAW.write(to: raw)
        let model = DevelopModel(client: try makeClient(), preferences: MemoryPreferences())
        DevelopProtocol.fixture.withLock { $0.original = raw.path }
        model.fitLongEdge = 640
        model.open(try makePhoto(), next: [], dataID: "fixture")
        try await waitUntil { model.phase == .ready }

        DevelopProtocol.fixture.withLock { $0.saveDelay = 0.2; $0.originalDelay = 0.6 }
        model.set(.exposure, to: 1)
        model.close()
        model.open(try makePhoto(), next: [], dataID: "fixture")
        try await waitUntil { model.phase == .ready }
        #expect(model.recipe.exposure == 1)
        model.set(.exposure, to: 2)
        #expect(await model.session?.save() == true)
        #expect(DevelopProtocol.fixture.withLock { $0.exposures } == [1, 2])
        model.close()
    }

    @Test func aPhotoThatIsNotRAWIsRefusedWithoutARequest() throws {
        let model = DevelopModel(client: try makeClient(), preferences: MemoryPreferences())
        model.open(try makePhoto("1.JPG"), next: [], dataID: "fixture")
        #expect(model.phase == .unsupported && !model.canEdit)
        model.close()
        #expect(model.phase == .idle && model.photo == nil)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test(arguments: DevelopSetting.allCases) func aTypedValueReadsBackAsShown(_ setting: DevelopSetting) {
        for position in [0, 0.3, 0.5, 0.77, 1] {
            let value = setting.value(at: position)
            #expect(setting.number(from: setting.text(for: value)) == value)
        }
        #expect(setting.number(from: "abc") == nil)
        #expect(setting.number(from: "") == nil)
    }
}
