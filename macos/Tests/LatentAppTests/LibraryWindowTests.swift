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
