import AppKit
import LatentCore
import SwiftUI
import Testing
@testable import LatentApp

/// Measures how long the main thread is busy for common actions, with the whole window in memory.
///
/// It reads a running library service and changes nothing in it. Without an address it does not run:
///
///     LATENT_BENCHMARK_URL=http://127.0.0.1:8897 scripts/test-macos.sh --filter InteractionBenchmarks
///
/// `LATENT_BENCHMARK_RAW_URL` is a library whose first photos are RAW files. The preview asks its
/// service for their full resolution, so do not use the library you work with.
@MainActor @Suite(.serialized)
struct InteractionBenchmarks {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LATENT_BENCHMARK_RAW_URL"] != nil))
    func fullResolution() async throws {
        let address = try #require(ProcessInfo.processInfo.environment["LATENT_BENCHMARK_RAW_URL"].flatMap(URL.init(string:)))
        let model = LibraryModel(client: try LibraryClient(baseURL: address), preferences: MemoryPreferences())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 1000), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LibraryView(model: model))
        defer { window.contentView = nil; window.close() }
        await model.start()
        try await wait { !model.isLoading && !model.photos.isEmpty }
        // A cloud photo would measure the connection.
        let first = try #require(model.photos.firstIndex { $0.provider != "cloud" })
        model.selectPhoto(model.photos[first].id)

        func show(_ change: () -> Void) async throws -> Double {
            let start = ContinuousClock.now
            change()
            try await wait {
                settle(window)
                guard let photo = model.previewPhoto, let canvas = find(PhotoPreviewCanvas.self, in: window.contentView) else { return false }
                return canvas.photoID == photo.id && canvas.showsFullResolution
            }
            return start.duration(to: .now) / .milliseconds(1)
        }
        report("full resolution: open the first photo", [try await show { model.previewSelection() }])
        report("full resolution: 100%", [time { model.toggleCloseUp(); settle(window) }])
        let count = min(5, model.photos.count - first)
        for pause in [1000, 0] {
            var waits: [Double] = []
            for offset in Array(repeating: 1, count: count - 1) + Array(repeating: -1, count: count - 1) {
                try await Task.sleep(for: .milliseconds(pause))
                waits.append(try await show { model.movePreview(by: offset) })
            }
            report("full resolution: next photo, \(pause) ms on each", waits)
            print("BENCH", "each", waits.map { String(format: "%.0f", $0) }.joined(separator: " "), separator: "\t")
        }
        model.shutdownService()
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["LATENT_BENCHMARK_URL"] != nil))
    func gallery() async throws {
        let address = try #require(ProcessInfo.processInfo.environment["LATENT_BENCHMARK_URL"].flatMap(URL.init(string:)))
        let model = LibraryModel(client: try LibraryClient(baseURL: address), preferences: MemoryPreferences())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1440, height: 1000), styleMask: [.titled, .resizable],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: LibraryView(model: model))
        defer { window.contentView = nil; window.close() }

        let start = ContinuousClock.now
        await model.start()
        try await wait { !model.isLoading && !model.photos.isEmpty }
        settle(window)
        report("connect and show the first page", [start.duration(to: .now) / .milliseconds(1)])
        model.navigate(to: .library(date: nil))
        try await wait { !model.isLoading && !model.photos.isEmpty }
        settle(window)

        try await measureSteps(model, window, label: "\(model.photos.count) photos")
        var pages: [Double] = []
        let collection = try #require(find(PhotoCollectionView.self, in: window.contentView))
        while model.photos.count < 5000 {
            let start = ContinuousClock.now
            guard let page = model.loadMore() else { break }
            await page.value
            try await wait { collection.numberOfItems(inSection: 0) == model.photos.count }
            settle(window)
            pages.append(start.duration(to: .now) / .milliseconds(1))
        }
        report("load and show one more page", pages)
        try await measureSteps(model, window, label: "\(model.photos.count) photos")
        try await measureScroll(window)

        // Paging through large previews, with half a second on each photo.
        model.selectPhoto(model.photos[600].id)
        model.previewSelection()
        try await wait { shownPreview(window) }
        var waits: [Double] = []
        for _ in 0..<25 {
            try await Task.sleep(for: .milliseconds(500))
            let start = ContinuousClock.now
            model.movePreview(by: 1)
            settle(window)
            try await wait { shownPreview(window) }
            waits.append(start.duration(to: .now) / .milliseconds(1))
        }
        report("next large preview", waits)
        model.shutdownService()
    }

    private func measureSteps(_ model: LibraryModel, _ window: NSWindow, label: String) async throws {
        model.selectPhoto(model.photos[model.photos.count / 2].id)
        settle(window)
        var steps: [Double] = []
        for _ in 0..<40 {
            steps.append(time { model.stepPhoto(by: 1); settle(window) })
            await Task.yield()
        }
        report("select the next photo, \(label)", steps)
    }

    private func measureScroll(_ window: NSWindow) async throws {
        let collection = try #require(find(PhotoCollectionView.self, in: window.contentView))
        let clip = try #require(collection.enclosingScrollView?.contentView)
        clip.scroll(to: .zero)
        settle(window)
        var frames: [Double] = []
        for step in 1...400 {
            frames.append(time {
                clip.scroll(to: NSPoint(x: 0, y: CGFloat(step) * 90))
                collection.enclosingScrollView?.reflectScrolledClipView(clip)
                settle(window)
            })
            try await Task.sleep(for: .milliseconds(4))
        }
        report("scroll one frame, 90 points", frames)
    }

    private func shownPreview(_ window: NSWindow) -> Bool {
        find(PhotoPreviewCanvas.self, in: window.contentView) != nil
    }

    private func find<View: NSView>(_ type: View.Type, in view: NSView?) -> View? {
        guard let view else { return nil }
        return view as? View ?? view.subviews.lazy.compactMap { find(type, in: $0) }.first
    }

    /// Runs the updates, layout, and drawing that one frame needs.
    private func settle(_ window: NSWindow) {
        turn()
        window.contentView?.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
    }

    private func turn() { RunLoop.main.run(mode: .default, before: .now) }

    private func time(_ work: () -> Void) -> Double {
        let start = ContinuousClock.now
        work()
        return start.duration(to: .now) / .milliseconds(1)
    }

    private func wait(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while !condition() {
            try #require(ContinuousClock.now < deadline, "The action did not finish.")
            turn()
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    private func report(_ name: String, _ samples: [Double]) {
        let sorted = samples.sorted()
        guard let last = sorted.last else { return }
        print("BENCH", name, String(format: "median=%.1f p95=%.1f max=%.1f ms n=%d", sorted[sorted.count / 2],
              sorted[Int(Double(sorted.count - 1) * 0.95)], last, sorted.count), separator: "\t")
    }
}
