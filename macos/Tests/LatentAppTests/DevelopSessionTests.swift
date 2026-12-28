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
        var recipes: [Data] = []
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
            fixture.recipes.append(try! JSONSerialization.data(withJSONObject: recipe))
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
        model.canvasSize = CGSize(width: 640, height: 640)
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
        model.canvasSize = CGSize(width: 640, height: 640)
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

    /// A photo opened from a generated RAW file, 2400 x 1600 or turned.
    private func withOpenModel(orientation: UInt16 = 1, _ body: (DevelopModel) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LatentDevelopCrop-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appendingPathComponent("sample.dng")
        try SampleRAW.write(to: raw, orientation: orientation)
        let model = DevelopModel(client: try makeClient(), preferences: MemoryPreferences())
        DevelopProtocol.fixture.withLock { $0.original = raw.path }
        model.canvasSize = CGSize(width: 640, height: 640)
        model.open(try makePhoto(), next: [], dataID: "fixture")
        try await waitUntil { model.phase == .ready }
        try await body(model)
        model.close()
        await model.finishWork()
    }

    @Test(.enabled(if: DevelopRenderer.device != nil, "This Mac has no graphics processor for tests"))
    func reopeningAPhotoWhileItsCropIsSavingKeepsTheCrop() async throws {
        try await withOpenModel { model in
            DevelopProtocol.fixture.withLock { $0.saveDelay = 0.2; $0.originalDelay = 0.6 }
            model.toggleCropping()
            model.chooseCropShape(.square)
            model.straighten(4)
            let crop = try #require(model.recipe.crop)
            model.close()
            #expect(model.cropEditor == nil)
            model.open(try makePhoto(), next: [], dataID: "fixture")
            try await waitUntil { model.phase == .ready }
            #expect(model.recipe.crop == crop)
            let sent = try #require(DevelopProtocol.fixture.withLock { $0.recipes.last })
            #expect(try JSONDecoder().decode(DevelopRecipe.self, from: sent).crop == crop)
        }
    }

    @Test(.enabled(if: DevelopRenderer.device != nil, "This Mac has no graphics processor for tests"))
    func undoStepsThroughTheCropWhileTheToolIsOpen() async throws {
        try await withOpenModel { model in
            model.set(.exposure, to: 1)
            model.toggleCropping()
            #expect(model.cropEditor?.shape == .original && model.recipe.crop == nil)
            model.chooseCropShape(.square)
            let square = try #require(model.recipe.crop)
            // A drag is one step.
            model.session?.beginAdjusting()
            for distance in [-100.0, -300, -500] { model.dragCrop(CropHandle(1, 1), from: square, by: CGSize(width: distance, height: distance)) }
            model.session?.endAdjusting()
            #expect(model.recipe.pixelSize(of: CGSize(width: 2400, height: 1600)) == CGSize(width: 1100, height: 1100))
            model.undo()
            #expect(model.recipe.crop == square && model.cropEditor?.crop == square)
            model.undo()
            #expect(model.recipe.crop == nil && model.recipe.exposure == 1 && model.cropEditor?.shape == .original)
            model.redo()
            #expect(model.recipe.crop == square && model.cropEditor?.shape == .square)
            model.resetCrop()
            #expect(model.recipe.crop == nil && model.recipe.exposure == 1)
            model.finishCropping()
            #expect(model.cropEditor == nil)
        }
    }

    /// Mouse events in a real window, on a landscape photo and on one from a turned camera.
    @Test(.enabled(if: DevelopRenderer.device != nil, "This Mac has no graphics processor for tests"), arguments: [UInt16(1), 6])
    func theCropToolFollowsTheMouse(_ orientation: UInt16) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LatentCropWindow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appendingPathComponent("sample.dng")
        try SampleRAW.write(to: raw, orientation: orientation)
        let library = LibraryModel(client: try makeClient(), preferences: MemoryPreferences(),
                                   annotationStore: FileAnnotationDraftStore(url: folder.appendingPathComponent("drafts.json")))
        DevelopProtocol.fixture.withLock { $0.original = raw.path }
        let develop = library.develop
        let view = DevelopWindow(library, size: CGSize(width: 900, height: 600))
        defer { view.close() }
        develop.open(try makePhoto(), next: [], dataID: "fixture")
        try await view.waitUntil { develop.hasDrawn && develop.histogram != nil }
        let photo = try #require(develop.renderer).info.pixelSize
        develop.toggleCropping()
        try await view.waitUntil { view.canvas?.lastFrame?.showsWholePhoto == true && !view.canvasTakesClicks }
        let viewport = try #require(view.canvas).bounds.size
        func frame() -> (CropStage, CGRect) {
            let crop = develop.recipe.crop ?? .full
            let stage = CropStage(photoSize: photo, angle: crop.angle, viewport: viewport)
            return (stage, stage.frame(of: crop))
        }

        develop.chooseCropShape(.square)
        develop.straighten(-6)
        var (_, shown) = frame()
        // The drag starts before the view has drawn the new angle.
        try await view.drag(from: CGPoint(x: shown.maxX, y: shown.maxY), to: CGPoint(x: shown.maxX - 60, y: shown.maxY - 60))
        // SwiftUI handles the events a little later on a busy Mac.
        try await view.waitUntil { abs(frame().1.width - (shown.width - 60)) < 1 && develop.session?.undoSteps.count == 3 }
        let corner = try #require(develop.recipe.crop)
        #expect(corner.angle == -6 && abs(corner.ratio(in: photo) - 1) < 1e-6)
        let (_, smaller) = frame()
        #expect(abs(smaller.minX - shown.minX) < 1 && abs(smaller.minY - shown.minY) < 1)

        shown = frame().1
        try await view.drag(from: CGPoint(x: shown.midX, y: shown.midY), to: CGPoint(x: shown.midX + 15, y: shown.midY + 10))
        try await view.waitUntil { abs(frame().1.midX - (shown.midX + 15)) < 1 && develop.session?.undoSteps.count == 4 }
        let moved = try #require(develop.recipe.crop)
        #expect(abs(moved.width - corner.width) < 1e-9 && moved != corner)
        // Outside the crop, a drag does nothing.
        let steps = develop.session?.undoSteps
        try await view.drag(from: CGPoint(x: 2, y: 2), to: CGPoint(x: 60, y: 60))
        #expect(develop.recipe.crop == moved && develop.session?.undoSteps == steps)

        // 1:1 is one photo pixel for each screen pixel, also after an undo gives the crop another size.
        develop.finishCropping()
        try await view.waitUntil { view.canvas?.lastFrame?.showsWholePhoto == false }
        develop.zoom = try #require(view.canvas).fullSizeZoom
        try await view.waitUntil { abs(develop.displayScale - 1) < 0.001 }
        develop.undo()
        develop.undo()
        #expect(develop.recipe.crop != corner)
        let size = develop.recipe.pixelSize(of: photo)
        try await view.waitUntil { view.canvas?.geometry.imageSize == size && abs(develop.displayScale - 1) < 0.001 }
        #expect(develop.zoom > 1)
        develop.close()
        await develop.finishWork()
    }

    @Test func turningBackRestoresTheSizeThatTheAngleTookAway() {
        for photo in [CGSize(width: 6000, height: 4000), CGSize(width: 4000, height: 6000)] {
            var editor = CropEditor(crop: nil, photo: photo)
            editor.straighten(10)
            #expect(editor.crop.width < 0.9 && editor.shape == .original)
            editor.straighten(0)
            #expect(editor.crop.isFull)
            editor.choose(.square)
            #expect(editor.crop.pixelSize(in: photo) == CGSize(width: 4000, height: 4000))
            editor.choose(.original)
            #expect(editor.crop.isFull)
            // The shape follows the way the photo stands, until it is swapped.
            editor.choose(.sixteenNine)
            #expect((editor.crop.ratio(in: photo) > 1) == (photo.width > photo.height))
            let ratio = editor.crop.ratio(in: photo)
            editor.turnShape()
            #expect(abs(editor.crop.ratio(in: photo) * ratio - 1) < 1e-9)
            #expect(CropEditor(crop: editor.crop, photo: photo).shape == .sixteenNine)
        }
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
