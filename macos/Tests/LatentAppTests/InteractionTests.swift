import AppKit
import Foundation
import LatentCore
import LatentDevelop
import SampleRAW
import SwiftUI
import Synchronization
import Testing
@testable import LatentApp

/// A small library that keeps what it is told, so undo can be checked where it matters.
struct InteractionLibrary: Sendable {
    struct Asset: Sendable {
        var rating = 0, flag = "unmarked", caption = ""
    }
    static let perDay = 300
    var assets = (1...600).reduce(into: [Int: Asset]()) { $0[$1] = Asset() }
    var recipes: [Int: Data] = [:]
    var versions: [Int: String] = [:]
    var searches = 0
    var added: [Int] = []
    var failingRecipes: Set<Int> = []
    var original = ""

    static func day(_ id: Int) -> String { id <= perDay ? "2026-08-29" : "2026-08-30" }

    func json(_ id: Int) -> [String: Any] {
        let asset = assets[id]!
        // The first ten photos are RAW.
        let name = id <= 10 ? "P\(id).ARW" : "P\(id).JPG"
        return ["id": id, "name": name, "remote_path": "/synthetic/\(name)", "provider": "synthetic",
                "fingerprint": "fixture-\(id)", "size_bytes": 1024, "capture_day": Self.day(id),
                "contact_url": "/media/\(id).jpg", "preview_url": "/media/\(id).jpg", "preview_available": false,
                "preview_width": 480, "preview_height": id % 3 == 0 ? 640 : 320,
                "rating": asset.rating, "flag": asset.flag, "caption": asset.caption]
    }

    mutating func response(_ request: URLRequest, body: [String: Any]?) -> (Int, [String: Any]) {
        let url = request.url!
        let query = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { $1 })
        switch url.path {
        case "/health":
            return (200, ["status": "ok", "service": "latent", "protocol_version": 1, "service_version": "fixture",
                          "instance_id": "f699d3ac-607a-4c96-9bf9-14cd7206feaa", "pid": 42, "data_id": "fixture"])
        case "/api/library":
            return (200, ["dates": ["2026-08-29", "2026-08-30"].map { ["capture_date": $0, "asset_count": Self.perDay] },
                          "cached_assets": 600, "workspace": ["writable": true]])
        case "/api/sequences":
            return (200, ["sequences": [["id": "manual", "name": "Manual", "note": "", "item_count": 0]]])
        case "/api/annotations":
            let ids = body!["asset_ids"] as! [Int]
            for id in ids {
                if let rating = body!["rating"] as? Int { assets[id]!.rating = rating }
                if let flag = body!["flag"] as? String { assets[id]!.flag = flag }
                if let caption = body!["caption"] as? String { assets[id]!.caption = caption }
            }
            return (200, ["assets": ids.map(json)])
        case "/api/search":
            searches += 1
            return (200, ["results": [5, 6, 7].map(json), "total": 3])
        case let path where path.hasPrefix("/api/sequences/manual"):
            added += body?["asset_ids"] as? [Int] ?? []
            return (200, ["sequence": ["id": "manual", "name": "Manual", "note": "", "item_count": added.count]])
        case let path where path.hasSuffix("/similar"):
            return (200, ["results": [8, 9].map(json), "total": 2])
        case "/api/develop/originals":
            return (200, ["originals": [["asset_id": (body?["asset_ids"] as? [Int])?.first ?? 1, "status": "ready", "path": original,
                                         "error": NSNull(), "bytes_done": 1, "bytes_total": 1]]])
        case let path where path.hasPrefix("/api/develop/"):
            let id = Int(url.lastPathComponent)!
            if let recipe = body?["recipe"] {
                guard !failingRecipes.contains(id) else { return (500, ["message": "Synthetic failure"]) }
                guard body?["expected_updated_at"] as? String == versions[id] else { return (409, ["message": "Changed somewhere else"]) }
                recipes[id] = try! JSONSerialization.data(withJSONObject: recipe)
                versions[id] = UUID().uuidString
            }
            return (200, ["asset_id": id, "recipe": recipes[id].map { try! JSONSerialization.jsonObject(with: $0) } ?? NSNull(),
                          "updated_at": versions[id] ?? NSNull(), "data_id": "fixture"])
        default:
            let offset = Int(query["offset"] ?? "0")!, limit = Int(query["limit"] ?? "250")!
            let matches = (1...600).filter { id in
                let asset = assets[id]!
                return (query["date"].map { Self.day(id).hasPrefix($0) } ?? true) && (query["flag"].map { asset.flag == $0 } ?? true)
                    && (query["date_from"].map { Self.day(id) >= $0 } ?? true) && (query["date_to"].map { Self.day(id) <= $0 } ?? true)
                    && (query["starred"] != "yes" || asset.rating > 0)
            }
            let page = matches.dropFirst(offset).prefix(limit)
            let next = offset + page.count
            return (200, ["assets": page.map(json), "total": matches.count, "has_more": next < matches.count,
                          "next_offset": next < matches.count ? next : NSNull()])
        }
    }
}

private final class InteractionProtocol: URLProtocol, @unchecked Sendable {
    static let library = Mutex(InteractionLibrary())
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body: [String: Any]?
        if let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&bytes, maxLength: bytes.count), count > 0 { data.append(contentsOf: bytes.prefix(count)) }
            body = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        }
        let (status, data) = Self.library.withLock { library in
            let (status, object) = library.response(request, body: body)
            return (status, try! JSONSerialization.data(withJSONObject: object))
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                                            headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

/// Suites that share this library run one after another, inside `SharedLibraryTests`.
@MainActor enum InteractionFixture {
    static var added: [Int] { InteractionProtocol.library.withLock { $0.added } }

    static func model(date: String? = "2026-08-29", prepare: (inout InteractionLibrary) -> Void = { _ in }) async throws -> LibraryModel {
        var fresh = InteractionLibrary()
        prepare(&fresh)
        InteractionProtocol.library.withLock { $0 = fresh }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [InteractionProtocol.self]
        let client = try LibraryClient(baseURL: URL(string: "http://localhost:8766")!, session: URLSession(configuration: configuration))
        let model = LibraryModel(client: client, preferences: MemoryPreferences())
        await model.start()
        model.navigate(to: .library(date: date))
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isLoading, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(!model.photos.isEmpty)
        return model
    }
}

@Suite(.serialized) enum SharedLibraryTests {}

extension SharedLibraryTests {
@MainActor @Suite(.serialized) struct InteractionTests {
    private var library: InteractionLibrary { InteractionProtocol.library.withLock { $0 } }

    private func makeModel(date: String? = "2026-08-29", prepare: (inout InteractionLibrary) -> Void = { _ in }) async throws -> LibraryModel {
        try await InteractionFixture.model(date: date, prepare: prepare)
    }

    private func settle(_ model: LibraryModel, line: Int = #line, until condition: () -> Bool = { true }) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while model.isLoading || model.isPaging || model.annotationQueue.hasPendingEdits || model.pastingSettings || !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out at line \(line)")
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @discardableResult
    private func press(_ model: LibraryModel, _ text: String, code: UInt16 = 0, _ modifiers: NSEvent.ModifierFlags = [],
                       held: Bool = false) throws -> Bool {
        model.handleGalleryKey(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
            windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: held, keyCode: code)))
    }

    // MARK: Undo

    @Test func undoGivesEachPhotoItsOwnRatingBackAndRedoAppliesTheEditAgain() async throws {
        let model = try await makeModel { $0.assets[1]!.rating = 2; $0.assets[2]!.rating = 5 }
        model.setSelection([1, 2, 3], primary: 1)
        try press(model, "4")
        try await settle(model)
        #expect([1, 2, 3].map { library.assets[$0]!.rating } == [4, 4, 4])
        #expect(model.undoTitle == "Undo Rating")
        try press(model, "z", .command)
        #expect(model.photos.prefix(3).map(\.rating) == [2, 5, 0])
        try await settle(model)
        #expect([1, 2, 3].map { library.assets[$0]!.rating } == [2, 5, 0])
        try press(model, "z", [.command, .shift])
        try await settle(model)
        #expect([1, 2, 3].map { library.assets[$0]!.rating } == [4, 4, 4])
    }

    @Test func oneFlagKeyOnMixedPhotosIsOneUndoStep() async throws {
        let model = try await makeModel { $0.assets[1]!.flag = "pick" }
        model.setSelection([1, 2], primary: 1)
        try press(model, "r")
        #expect(model.photos.prefix(2).map(\.flag) == [.unmarked, .reject])
        #expect(model.edits.undoSteps.count == 1)
        try press(model, "z", .command)
        try await settle(model)
        #expect(library.assets[1]!.flag == "pick" && library.assets[2]!.flag == "unmarked")
    }

    @Test func undoAlsoReachesAPhotoThatTheGalleryNoLongerShows() async throws {
        let model = try await makeModel()
        model.selectPhoto(3)
        try press(model, "5")
        try await settle(model)
        model.navigate(to: .library(date: "2026-08-30"))
        try await settle(model)
        #expect(!model.photos.contains { $0.id == 3 })
        model.undoLastEdit()
        try await settle(model)
        #expect(library.assets[3]!.rating == 0)
        #expect(model.notice == "Undid rating of P3.ARW")
    }

    @Test func undoInAFilteredGalleryBringsThePhotoBackAndSelectsIt() async throws {
        let model = try await makeModel()
        model.showOnly(flag: .unmarked)
        try await settle(model)
        model.selectPhoto(4)
        try press(model, "q")
        try await settle(model) { !model.photos.contains { $0.id == 4 } }
        #expect(model.selectedID == 5)
        try press(model, "z", .command)
        try await settle(model) { model.photos.contains { $0.id == 4 } }
        #expect(model.selectedID == 4 && model.notice == "Undid flag of P4.ARW")
    }

    @Test func aNewEditClearsRedoAndAnUnchangedValueIsNoStep() async throws {
        let model = try await makeModel()
        model.selectPhoto(1)
        try press(model, "3")
        try press(model, "3")
        #expect(model.edits.undoSteps.count == 1)
        model.undoLastEdit()
        #expect(model.edits.redoSteps.count == 1)
        try press(model, "q")
        #expect(model.edits.redoSteps.isEmpty)
        try await settle(model)
    }

    @Test func typedCaptionIsSavedWhenThePersonMovesOnAndCanBeUndone() async throws {
        let model = try await makeModel()
        model.saveCaption("Harbour at dawn", for: model.photos[0])
        model.saveCaption("", for: model.photos[1])
        #expect(model.edits.undoSteps.count == 1)
        try await settle(model)
        #expect(library.assets[1]!.caption == "Harbour at dawn")
        model.undoLastEdit()
        try await settle(model)
        #expect(library.assets[1]!.caption == "")
    }

    // MARK: Places

    @Test func backReturnsToTheSamePhotoPastTheFirstPageAndForwardGoesAgain() async throws {
        let model = try await makeModel(date: nil)
        await model.loadMore()?.value
        model.selectPhoto(420)
        model.previewSelection()
        model.navigate(to: .similar(id: 420, name: "P420.JPG"))
        try await settle(model)
        #expect(model.photos.map(\.id) == [8, 9] && model.canGoBack && model.previewPhoto == nil)
        model.goBack()
        try await settle(model)
        #expect(model.source == .library(date: nil) && model.selectedID == 420 && model.previewPhoto?.id == 420)
        #expect(!model.canGoBack && model.canGoForward)
        model.goForward()
        try await settle(model)
        #expect(model.photos.map(\.id) == [8, 9] && model.canGoBack && !model.canGoForward)
    }

    @Test func choosingTheSameGalleryAgainIsNotAStep() async throws {
        let model = try await makeModel()
        let steps = model.backPlaces.count
        model.navigate(to: .library(date: "2026-08-29"))
        try await settle(model)
        #expect(model.backPlaces.count == steps)
        model.navigate(to: .library(date: "2026-08-30"))
        try await settle(model)
        model.showSequences()
        #expect(model.backPlaces.count == steps + 2)
    }

    @Test func refreshKeepsThePhotosAndTheSelectionPastTheFirstPage() async throws {
        let model = try await makeModel(date: nil)
        await model.loadMore()?.value
        try #require(model.photos.count == 500)
        model.selectPhoto(450)
        let dataset = model.datasetID
        model.refresh()
        try await settle(model)
        #expect(model.photos.count >= 500 && model.selectedID == 450 && model.datasetID == dataset)
    }

    @Test func optionArrowsStepThroughTheDates() async throws {
        let model = try await makeModel()
        try press(model, "", code: 124, .option)
        try await settle(model)
        #expect(model.selectedDate == "2026-08-30")
        try press(model, "", code: 124, .option)
        #expect(model.selectedDate == "2026-08-30" && model.notice == "This is the latest date")
        try press(model, "w", .option)
        try await settle(model)
        #expect(model.selectedDate == "2026-08-29")
    }

    @Test func showOnlyKeepsTheSelectedPhotoWhenItStillMatches() async throws {
        let model = try await makeModel { $0.assets[7]!.flag = "pick"; $0.assets[9]!.flag = "pick" }
        model.selectPhoto(9)
        model.showOnly(flag: .pick)
        try await settle(model)
        #expect(model.photos.map(\.id) == [7, 9] && model.selectedID == 9)
        model.goBack()
        try await settle(model)
        #expect(model.photos.count > 100 && model.selectedID == 9)
    }

    // MARK: Culling

    @Test func shiftGradesAndMovesOnWhileAPlainKeyStays() async throws {
        let model = try await makeModel()
        model.selectPhoto(1)
        try press(model, "2")
        #expect(model.selectedID == 1)
        try press(model, "!", code: 18, .shift)
        #expect(model.selectedID == 2 && model.photos[0].rating == 1)
        try press(model, "Q", .shift)
        #expect(model.selectedID == 3 && model.photos[1].flag == .pick)
        try await settle(model)
    }

    @Test func autoAdvanceMovesOnlyAfterANewMarkOnOnePhotoAndIgnoresAHeldKey() async throws {
        let model = try await makeModel()
        model.selectPhoto(1)
        try press(model, "a")
        #expect(model.advancesAfterGrading)
        try press(model, "q")
        #expect(model.selectedID == 2)
        try press(model, "q", held: true)
        #expect(model.selectedID == 2 && model.photos[1].flag != .pick)
        model.selectPhoto(1)
        try press(model, "q")
        #expect(model.selectedID == 1 && model.photos[0].flag == .unmarked)
        model.setSelection([4, 5], primary: 4)
        try press(model, "3")
        #expect(model.selectedIDs == [4, 5])
        try await settle(model)
    }

    @Test func previewOfSeveralPhotosPagesWithinThemAndKeepsTheSelection() async throws {
        let model = try await makeModel()
        model.setSelection([2, 5, 9], primary: 2)
        try press(model, " ", code: 49)
        #expect(model.previewPhoto?.id == 2 && model.subtitle == "1 of 3 selected photos")
        try press(model, "e")
        #expect(model.previewPhoto?.id == 5 && model.selectedIDs == [2, 5, 9])
        // The preview shows one photo, so a key changes that one and not the hidden selection.
        try press(model, "4")
        #expect(model.photos.filter { $0.rating == 4 }.map(\.id) == [5])
        try press(model, "e")
        try press(model, "e")
        #expect(model.previewPhoto?.id == 9 && model.notice == "Last of the selected photos")
        try press(model, "\u{1b}", code: 53)
        #expect(model.previewPhoto == nil && model.selectedIDs == [2, 5, 9])
        try press(model, "\u{1b}", code: 53)
        #expect(model.selectedIDs == [9])
        try await settle(model)
    }

    @Test func previewingASetGetsOnlyItsOwnPhotosReady() async throws {
        let model = try await makeModel()
        model.setSelection([2, 5, 9], primary: 2)
        try press(model, " ", code: 49)
        #expect(model.previewNeighbours.map(\.id) == [5, 9])
        try press(model, "e")
        try press(model, "e")
        #expect(model.previewPhoto?.id == 9 && model.previewNeighbours.map(\.id) == [5])
        try press(model, " ", code: 49)
        #expect(model.previewNeighbours.isEmpty)
        model.selectPhoto(5)
        try press(model, " ", code: 49)
        #expect(model.previewNeighbours.map(\.id) == [6, 7, 4])
    }

    @Test func aPhotoThatLeavesTheFilterGivesItsPlaceToTheNextSelectedOne() async throws {
        let model = try await makeModel()
        model.showOnly(flag: .unmarked)
        try await settle(model)
        model.setSelection([2, 5, 9], primary: 2)
        try press(model, " ", code: 49)
        try press(model, "e")
        try press(model, "q")
        try await settle(model) { !model.photos.contains { $0.id == 5 } }
        #expect(model.previewPhoto?.id == 9 && model.selectedIDs == [2, 9] && model.subtitle == "2 of 2 selected photos")
    }

    @Test func closeUpStaysWhilePagingAndEndsWithThePreview() async throws {
        let model = try await makeModel()
        model.selectPhoto(1)
        try press(model, " ", code: 49)
        try press(model, "z")
        #expect(model.previewZoom == 2)
        try press(model, "e")
        #expect(model.previewZoom == 2 && model.previewPhoto?.id == 2)
        try press(model, " ", code: 49)
        #expect(model.previewZoom == 1)
    }

    @Test func selectAllSaysWhenMorePhotosAreNotLoaded() async throws {
        let model = try await makeModel()
        try press(model, "a", .command)
        #expect(model.selectedIDs.count == 250 && model.notice?.contains("250 loaded photos of 300") == true)
    }

    // MARK: Develop settings

    @Test func pastedSettingsKeepEachCropAndUndoTogether() async throws {
        let model = try await makeModel {
            $0.recipes[1] = Data(#"{"version":2,"exposure":1.5,"crop":{"x":0.1,"y":0.1,"width":0.5,"height":0.5,"angle":0}}"#.utf8)
            $0.recipes[2] = Data(#"{"version":1,"contrast":20}"#.utf8)
            $0.versions = [1: "one", 2: "two"]
        }
        func recipe(_ id: Int) throws -> DevelopRecipe? { try library.recipes[id].map { try JSONDecoder().decode(DevelopRecipe.self, from: $0) } }
        model.selectPhoto(1)
        model.copySettings()
        try await settle(model) { model.copiedSettings != nil }
        #expect(model.copiedSettings?.exposure == 1.5 && model.copiedSettings?.crop == nil)
        // Photo 11 is a JPEG, which has no develop settings.
        model.setSelection([2, 3, 11], primary: 2)
        model.pasteSettings()
        try await settle(model)
        #expect(try recipe(2)?.exposure == 1.5 && recipe(2)?.contrast == 0 && recipe(3)?.exposure == 1.5)
        #expect(library.recipes[11] == nil && model.notice == "Pasted settings to 2 photos. Skipped 1 that are not RAW.")
        #expect(model.photos[1].developed == true)
        model.undoLastEdit()
        try await settle(model)
        #expect(try recipe(2)?.contrast == 20 && recipe(2)?.exposure == 0 && recipe(3)?.isNeutral == true)
        model.redoLastEdit()
        try await settle(model)
        #expect(try recipe(2)?.exposure == 1.5)
    }

    @Test func aFailedPasteNamesThePhotoAndUndoesOnlyTheOthers() async throws {
        let model = try await makeModel { $0.failingRecipes = [2] }
        var settings = DevelopRecipe()
        settings.exposure = 1
        model.copiedSettings = settings
        model.setSelection([1, 2], primary: 1)
        model.pasteSettings()
        try await settle(model)
        #expect(model.notice?.hasPrefix("The settings of P2.ARW were not changed.") == true)
        #expect(model.edits.undoSteps.last?.photos.map(\.id) == [1])
        #expect(!model.develop.hasUnsavedEdits && model.develop.unsavedElsewhere.isEmpty)
    }

    @Test(.enabled(if: DevelopRenderer.device != nil, "This Mac has no graphics processor for tests"))
    func undoWhileDevelopingFollowsTheOrderOfSettingsAndRatings() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LatentInteraction-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let raw = folder.appendingPathComponent("sample.dng")
        try SampleRAW.write(to: raw)
        let model = try await makeModel { $0.original = raw.path }
        model.selectPhoto(1)
        try press(model, "d")
        try await settle(model) { model.develop.phase == .ready }
        model.develop.set(.exposure, to: 1)
        try press(model, "3")
        model.develop.set(.exposure, to: 2)
        var states: [String] = []
        func note() { states.append("\(model.develop.recipe.exposure) \(model.photos[0].rating ?? 0)") }
        for _ in 0..<3 { try press(model, "z", .command); note() }
        for _ in 0..<3 { try press(model, "z", [.command, .shift]); note() }
        #expect(states == ["1.0 3", "1.0 0", "0.0 0", "1.0 0", "1.0 3", "2.0 3"])
        // Pasting to the open photo is one of its own steps.
        model.copiedSettings = .neutral
        model.pasteSettings()
        #expect(model.develop.recipe.isNeutral && model.edits.undoSteps.count == 1)
        try press(model, "z", .command)
        #expect(model.develop.recipe.exposure == 2)
        model.previewPhoto = nil
        await model.develop.finishWork()
        try await settle(model)
    }

    // MARK: Gallery input

    @MainActor private struct Gallery {
        let window: NSWindow
        let collection: PhotoCollectionView
        let coordinator: MasonryGallery.Coordinator
        let scroll: NSScrollView

        func frame(_ index: Int) throws -> CGRect {
            try #require(collection.collectionViewLayout?.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame)
        }
        func mouse(_ type: NSEvent.EventType, _ index: Int, by offset: CGSize = .zero, clicks: Int = 1) throws {
            let frame = try frame(index)
            let point = collection.convert(CGPoint(x: frame.midX, y: frame.midY), to: nil)
            let event = try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: point.x + offset.width, y: point.y + offset.height),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: clicks, pressure: 1))
            switch type {
            case .leftMouseDown: collection.mouseDown(with: event)
            case .leftMouseDragged: collection.mouseDragged(with: event)
            default: collection.mouseUp(with: event)
            }
        }
        func close() { coordinator.cancelPrefetch(); window.close() }
    }

    private func gallery(_ model: LibraryModel) throws -> Gallery {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 700), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: MasonryGallery(model: model).frame(width: 1000, height: 700))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        func search(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, scroll.documentView is PhotoCollectionView { return scroll }
            return view.subviews.lazy.compactMap(search).first
        }
        let scroll = try #require(search(host))
        let collection = try #require(scroll.documentView as? PhotoCollectionView)
        collection.layoutSubtreeIfNeeded()
        return Gallery(window: window, collection: collection,
                       coordinator: try #require(collection.dataSource as? MasonryGallery.Coordinator), scroll: scroll)
    }

    @Test func upAndDownStayInOneColumn() async throws {
        let model = try await makeModel()
        let gallery = try gallery(model)
        defer { gallery.close() }
        model.selectPhoto(1)
        let column = try gallery.frame(0).minX
        try press(model, "", code: 125)
        let below = try #require(model.photos.firstIndex { $0.id == model.selectedID })
        #expect(below > 1)
        #expect(try gallery.frame(below).minX == column)
        try press(model, "", code: 126)
        #expect(model.selectedID == 1)
        try press(model, "", code: 126)
        #expect(model.selectedID == 1)
        try press(model, "", code: 121)
        #expect(try gallery.frame(#require(model.photos.firstIndex { $0.id == model.selectedID })).minY > 400)
        try press(model, "", code: 119)
        #expect(model.selectedID == 250)
    }

    @Test func clickOnASelectedPhotoKeepsTheOthersUntilTheMouseIsReleased() async throws {
        let model = try await makeModel()
        let gallery = try gallery(model)
        defer { gallery.close() }
        model.setSelection([1, 2], primary: 1)
        try gallery.mouse(.leftMouseDown, 1)
        #expect(model.selectedIDs == [1, 2])
        try gallery.mouse(.leftMouseUp, 1)
        #expect(model.selectedIDs == [2])
    }

    @Test func photosDroppedOnASequenceAreAdded() async throws {
        let model = try await makeModel()
        let gallery = try gallery(model)
        defer { gallery.close() }
        model.setSelection([1, 2], primary: 1)
        model.sequenceDrag.destinations[UUID()] = .init(folderID: nil, sequenceID: "manual", frame: CGRect(x: -500, y: -500, width: 2000, height: 2000))
        // A sequence drag never lands on a sequence, and a photo drag never on a folder.
        model.sequenceDrag.destinations[UUID()] = .init(folderID: "folder", frame: CGRect(x: -500, y: -500, width: 2000, height: 2000))
        try gallery.mouse(.leftMouseDown, 0)
        try gallery.mouse(.leftMouseDragged, 0, by: CGSize(width: 2, height: 0))
        #expect(model.sequenceDrag.payload == nil)
        try gallery.mouse(.leftMouseDragged, 0, by: CGSize(width: 40, height: 0))
        #expect(model.sequenceDrag.name == "2 photos" && model.sequenceDrag.targetID != nil)
        try gallery.mouse(.leftMouseUp, 0, by: CGSize(width: 40, height: 0))
        try await settle(model) { !model.isSaving }
        #expect(library.added == [1, 2] && model.sequenceDrag.payload == nil && model.selectedIDs == [1, 2])
    }

    @Test func escapeEndsAPhotoDragForGood() async throws {
        let model = try await makeModel()
        let gallery = try gallery(model)
        defer { gallery.close() }
        try gallery.mouse(.leftMouseDown, 0)
        try gallery.mouse(.leftMouseDragged, 0, by: CGSize(width: 40, height: 0))
        #expect(model.sequenceDrag.payload != nil)
        model.sequenceDrag.cancel()
        try gallery.mouse(.leftMouseDragged, 0, by: CGSize(width: 60, height: 0))
        #expect(model.sequenceDrag.payload == nil)
        try gallery.mouse(.leftMouseUp, 0)
        #expect(library.added.isEmpty)
    }

    @Test func thumbnailSizeKeepsTheSelectedPhotoInPlace() async throws {
        let model = try await makeModel()
        let gallery = try gallery(model)
        defer { gallery.close() }
        model.selectPhoto(120)
        gallery.coordinator.update(model)
        gallery.scroll.contentView.scroll(to: CGPoint(x: 0, y: try gallery.frame(119).midY - 250))
        let before = try gallery.frame(119).midY - gallery.collection.visibleRect.minY
        #expect(before > 0 && before < 700)
        model.resizeThumbnails(to: 400)
        gallery.coordinator.update(model)
        #expect(abs(try gallery.frame(119).midY - gallery.collection.visibleRect.minY - before) < 1)
    }

    @Test func menuOpensOnTheClickedPhotoOrTheWholeSelection() async throws {
        let model = try await makeModel()
        let gallery = try gallery(model)
        defer { gallery.close() }
        model.setSelection([1, 2], primary: 1)
        let several = try #require(gallery.coordinator.menu(at: IndexPath(item: 1, section: 0)))
        #expect(model.selectedIDs == [1, 2] && several.items[0].title == "Preview 2 Photos")
        let one = try #require(gallery.coordinator.menu(at: IndexPath(item: 3, section: 0)))
        #expect(model.selectedIDs == [4] && one.items[0].title == "Open Preview")
        let rating = try #require(one.items.first { $0.title == "Rating" }?.submenu?.items.first { $0.title == "★★★" })
        #expect(NSApplication.shared.sendAction(try #require(rating.action), to: rating.target, from: rating))
        #expect(model.photos[3].rating == 3)
        try await settle(model)
    }

    // MARK: Preview gestures

    @Test func oneSwipeIsOneStepHoweverFarItGoes() {
        var swipe = PhotoSwipe()
        #expect(swipe.step(phase: .began, x: -10, y: 0) == nil)
        #expect(swipe.step(phase: .changed, x: -60, y: 5) == 1)
        #expect(swipe.step(phase: .changed, x: -200, y: 0) == nil)
        // Momentum arrives without a phase.
        #expect(swipe.step(phase: [], x: -200, y: 0) == nil)
        _ = swipe.step(phase: .began, x: 0, y: 0)
        #expect(swipe.step(phase: .changed, x: 80, y: 60) == nil)
        #expect(swipe.step(phase: .changed, x: 80, y: 0) == -1)
    }

    @Test func zoomKeepsItsSpotOnTheNextPhoto() throws {
        let canvas = PhotoPreviewCanvas(frame: CGRect(x: 0, y: 0, width: 800, height: 600))
        let context = try #require(CGContext(data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        var focus = CGPoint(x: 0.5, y: 0.5)
        canvas.onFocusChange = { focus = $0 }
        canvas.configure(image: image, photoID: 1, zoom: 1)
        canvas.setZoom(4, anchor: CGPoint(x: 600, y: 150))
        #expect(focus.x > 0.6 && focus.y < 0.4)
        canvas.configure(image: image, photoID: 2, zoom: 4, focus: focus)
        #expect(abs(canvas.geometry.focus.x - focus.x) < 0.001 && abs(canvas.geometry.focus.y - focus.y) < 0.001)
        // A new canvas gets its size only after its photo.
        let next = PhotoPreviewCanvas(frame: .zero)
        next.configure(image: image, photoID: 2, zoom: 4, focus: focus)
        next.setFrameSize(CGSize(width: 800, height: 600))
        next.layoutSubtreeIfNeeded()
        #expect(abs(next.geometry.focus.x - focus.x) < 0.001 && next.geometry.zoom == 4)
    }
}
}
