import AppKit
import LatentCore
import LatentDevelop
import SwiftUI
import Testing
@testable import LatentApp

/// The develop view in a window of its own, off screen, driven by mouse events.
@MainActor final class DevelopWindow {
    let model: LibraryModel
    let window: NSWindow
    let host: NSView

    init(_ model: LibraryModel, size: CGSize = CGSize(width: 1240, height: 800)) {
        self.model = model
        NSApplication.shared.setActivationPolicy(.prohibited)
        window = NSWindow(contentRect: NSRect(origin: CGPoint(x: -20000, y: -20000), size: size),
                          styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        host = NSHostingView(rootView: DevelopView(model: model, develop: model.develop).frame(width: size.width, height: size.height))
        window.contentView = host
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
    }

    func close() { window.close() }

    var canvas: DevelopCanvas? {
        func search(_ view: NSView) -> DevelopCanvas? {
            (view as? DevelopCanvas) ?? view.subviews.lazy.compactMap(search).first
        }
        return search(host)
    }

    /// False once the crop tool lies over the photo.
    var canvasTakesClicks: Bool {
        guard let canvas else { return false }
        let middle = canvas.convert(CGPoint(x: canvas.bounds.midX, y: canvas.bounds.midY), to: nil)
        return host.hitTest(middle) === canvas
    }

    /// Drags between two places in the canvas, measured from its top left.
    func drag(from start: CGPoint, to end: CGPoint, steps: Int = 6) async throws {
        let canvas = try #require(canvas)
        func send(_ type: NSEvent.EventType, _ point: CGPoint) throws {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)))
        }
        try send(.leftMouseDown, start)
        for step in 1...steps {
            let share = Double(step) / Double(steps)
            try send(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * share, y: start.y + (end.y - start.y) * share))
            try await Task.sleep(for: .milliseconds(20))
        }
        try send(.leftMouseUp, end)
        try await Task.sleep(for: .milliseconds(80))
    }

    func waitUntil(line: Int = #line, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            try #require(ContinuousClock.now < deadline, "Timed out at line \(line): \(model.develop.phase)")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
