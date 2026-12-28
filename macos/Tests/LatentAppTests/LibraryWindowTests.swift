import AppKit
import LatentCore
import SwiftUI
import Testing
@testable import LatentApp

extension SharedLibraryTests {
/// The whole library window, off screen, for behavior that lives in the views.
@MainActor @Suite(.serialized) struct LibraryWindowTests {
    private func open(_ model: LibraryModel) -> NSWindow {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let window = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 1440, height: 900), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LibraryView(model: model).frame(width: 1440, height: 900))
        window.orderFrontRegardless()
        window.contentView?.layoutSubtreeIfNeeded()
        return window
    }

    private func captionField(in window: NSWindow) -> NSTextField? {
        func search(_ view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable, field.placeholderString == "Add a caption…"
                || field.placeholderAttributedString?.string == "Add a caption…" { return field }
            return view.subviews.lazy.compactMap(search).first
        }
        return window.contentView.flatMap(search)
    }

    private func wait(line: Int = #line, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out at line \(line)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// The sidebar and the gallery report positions separately, so only the whole window shows that they agree.
    @Test func photosDraggedFromTheGalleryLandOnTheSequenceRowUnderThePointer() async throws {
        let model = try await InteractionFixture.model()
        let window = open(model)
        defer { model.shutdownService(); window.close() }
        func search<View: NSView>(_ type: View.Type, in view: NSView) -> View? {
            (view as? View) ?? view.subviews.lazy.compactMap { search(type, in: $0) }.first
        }
        let content = try #require(window.contentView)
        try await wait { model.sequenceDrag.destinations.values.contains { $0.sequenceID == "manual" && $0.frame.width > 0 } }
        try await wait { search(PhotoCollectionView.self, in: content)?.visibleItems().isEmpty == false }
        // The real row, which AppKit places. Only the Tools group follows it: a header and three rows.
        let sidebar = try #require(search(NSTableView.self, in: content))
        let row = sidebar.rect(ofRow: sidebar.numberOfRows - 5)
        let collection = try #require(search(PhotoCollectionView.self, in: content))
        let first = try #require(collection.collectionViewLayout?.layoutAttributesForItem(at: IndexPath(item: 0, section: 0))?.frame)
        model.setSelection([1, 2], primary: 1)
        let start = collection.convert(CGPoint(x: first.midX, y: first.midY), to: nil)
        let end = sidebar.convert(CGPoint(x: row.midX, y: row.midY), to: nil)
        func mouse(_ type: NSEvent.EventType, _ point: CGPoint) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        }
        collection.mouseDown(with: try mouse(.leftMouseDown, start))
        collection.mouseDragged(with: try mouse(.leftMouseDragged, end))
        #expect(model.sequenceDrag.targetID.flatMap { model.sequenceDrag.destinations[$0]?.sequenceID } == "manual")
        collection.mouseUp(with: try mouse(.leftMouseUp, end))
        try await wait { InteractionFixture.added == [1, 2] && !model.isSaving }
    }

    @Test func aTypedCaptionSurvivesChoosingAnotherPhotoAndEscapeBringsTheSavedOneBack() async throws {
        let model = try await InteractionFixture.model()
        let window = open(model)
        defer { model.shutdownService(); window.close() }
        model.selectPhoto(1)
        try await wait { captionField(in: window) != nil }
        func type(_ text: String) throws {
            let field = try #require(captionField(in: window))
            #expect(window.makeFirstResponder(field))
            try #require(window.firstResponder as? NSTextView).insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        try type("Harbour")
        try await Task.sleep(for: .milliseconds(50))
        model.selectPhoto(2)
        try await wait { model.photos[0].caption == "Harbour" }
        #expect(model.photos[1].caption == "")
        try await wait { captionField(in: window)?.stringValue == "" }
        model.selectPhoto(1)
        try await wait { captionField(in: window)?.stringValue == "Harbour" }
        try type(" at dawn")
        try await Task.sleep(for: .milliseconds(50))
        window.sendEvent(try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53)))
        try await wait { captionField(in: window)?.stringValue == "Harbour" }
        model.selectPhoto(3)
        try await Task.sleep(for: .milliseconds(50))
        #expect(model.photos[0].caption == "Harbour")
        // Undo changes the text on screen too.
        model.selectPhoto(1)
        model.undoLastEdit()
        try await wait { captionField(in: window)?.stringValue == "" }
        while model.annotationQueue.hasPendingEdits { try await Task.sleep(for: .milliseconds(5)) }
    }
}
}
