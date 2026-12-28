import AppKit
import LatentCore
import LatentDevelop
import Metal
import SwiftUI
import Testing
@testable import LatentApp

/// Measures how long the main thread is busy for common actions, with the whole window in memory.
///
/// It reads a running library service and changes nothing in it. Without an address it does not run:
///
///     LATENT_BENCHMARK_URL=http://127.0.0.1:8897 scripts/test-macos.sh --filter InteractionBenchmarks
///
/// `LATENT_BENCHMARK_RAW_URL` is a library whose first photos are RAW files. The develop view asks its
/// service for the originals, so do not use the library you work with.
@MainActor @Suite(.serialized)
struct InteractionBenchmarks {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["LATENT_BENCHMARK_RAW_URL"] != nil))
    func develop() async throws {
        let address = try #require(ProcessInfo.processInfo.environment["LATENT_BENCHMARK_RAW_URL"].flatMap(URL.init(string:)))
        let model = LibraryModel(client: try LibraryClient(baseURL: address), preferences: MemoryPreferences())
        await model.start()
        try await wait { !model.isLoading && !model.photos.isEmpty }
        model.selectPhoto(model.photos[0].id)
        model.previewSelection()
        let view = DevelopWindow(model, size: CGSize(width: 1440, height: 900))
        defer { view.close() }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: DevelopRenderer.pixelFormat, width: 64, height: 64, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        let texture = try #require(DevelopRenderer.device?.makeTexture(descriptor: descriptor))

        func show(_ change: () -> Void) async throws -> Double {
            let start = ContinuousClock.now
            change()
            try await wait {
                model.develop.hasDrawn && model.develop.photo?.id == model.previewPhoto?.id
                    && (view.canvas?.lastFrame?.photoFrame.width ?? 0) > 100
            }
            // Drawing takes turns, so this returns after the frame for the screen is complete.
            let frame = try #require(view.canvas?.lastFrame), renderer = try #require(model.develop.renderer)
            try renderer.render(frame, to: texture)
            return start.duration(to: .now) / .milliseconds(1)
        }
        report("develop: open the first RAW photo", [try await show { model.developing = true }])
        var waits: [Double] = []
        let count = min(4, model.photos.count)
        for offset in Array(repeating: 1, count: count - 1) + Array(repeating: -1, count: count - 1) {
            try await Task.sleep(for: .milliseconds(1500))
            waits.append(try await show { model.movePreview(by: offset) })
        }
        report("develop: next RAW photo, 1.5 s on each", waits)
        print("BENCH", "each", waits.map { String(format: "%.0f", $0) }.joined(separator: " "), separator: "\t")
        // Straight through to the last photo.
        for _ in 0..<count - 2 { model.movePreview(by: 1); try await Task.sleep(for: .milliseconds(80)) }
        report("develop: the last of several quick steps", [try await show { model.movePreview(by: 1) }])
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
