import CoreGraphics
import Foundation

/// The RAW photos that are ready to show: the open one, the next one, and those just left.
///
/// Decoding a RAW file takes most of a second whatever its size on screen, so paging is only fast
/// when the next photo is developed before it is asked for.
@MainActor public final class DevelopShelf {
    private final class Entry {
        let url: URL
        /// A new copy of the original has another date.
        let modified: Date?
        var task: Task<DevelopRenderer, any Error>!
        /// The view moved on before the decode began. A decode that runs already cannot stop, so it is kept.
        var isDropped = false
        var renderer: DevelopRenderer?
        var isReady: Bool { renderer != nil }
        init(url: URL) {
            self.url = url
            modified = DevelopShelf.modificationDate(url)
        }
    }

    /// Oldest first.
    private var entries: [Entry] = []
    /// The end of the line of decodes. Two at once only slow each other down.
    private var lastDecode: Task<Void, Never>?
    private let memoryLimit: Int
    private let countLimit: Int

    public init(memoryLimit: Int = 320 << 20, countLimit: Int = 6) {
        self.memoryLimit = memoryLimit
        self.countLimit = countLimit
    }

    /// Whether this photo shows without a wait.
    public func isReady(_ url: URL) -> Bool { entries.contains { $0.url == url && $0.isReady } }

    /// The photo to show now. It joins work that already runs for this photo and drops work that waits for others.
    public func open(_ url: URL, recipe: DevelopRecipe, canvas: CGSize) async throws -> DevelopRenderer {
        for entry in entries where entry.url != url && !entry.isReady {
            entry.isDropped = true
        }
        let renderer = try await entry(for: url, recipe: recipe, canvas: canvas).task.value
        try Task.checkCancellation()
        return renderer
    }

    /// Develops a photo that will probably be shown next.
    public func prepare(_ url: URL, recipe: DevelopRecipe, canvas: CGSize) async {
        _ = try? await entry(for: url, recipe: recipe, canvas: canvas).task.value
    }

    /// Keeps the photo that leaves the screen as it looks now, so going back is immediate.
    public func leave(_ renderer: DevelopRenderer, recipe: DevelopRecipe, canvas: CGSize) {
        renderer.pause()
        Task {
            try? await renderer.keep(recipe, canvas: canvas)
            trim()
        }
    }

    /// Frees every photo but the one in view and one that is being decoded for it.
    public func removeAll(except shown: DevelopRenderer? = nil) {
        let old = entries.filter { shown == nil || ($0.isReady && $0.renderer !== shown) }
        entries.removeAll { entry in old.contains { $0 === entry } }
        for entry in old {
            entry.isDropped = true
            entry.renderer?.close()
        }
    }

    private func entry(for url: URL, recipe: DevelopRecipe, canvas: CGSize) -> Entry {
        if let index = entries.firstIndex(where: { $0.url == url }) {
            let entry = entries.remove(at: index)
            if entry.modified == Self.modificationDate(url) {
                entry.isDropped = false
                entries.append(entry)
                return entry
            }
            entry.renderer?.close()
        }
        let entry = Entry(url: url)
        let previous = lastDecode
        let task = Task { [weak self] in
            await previous?.value
            do {
                if entry.isDropped { throw CancellationError() }
                let renderer = try await DevelopRenderer.open(url, fitLongEdge: max(canvas.width, canvas.height))
                try await renderer.keep(recipe, canvas: canvas)
                entry.renderer = renderer
                if self?.entries.contains(where: { $0 === entry }) != true { renderer.close() }
                self?.trim()
                return renderer
            } catch {
                self?.entries.removeAll { $0 === entry }
                throw error
            }
        }
        entry.task = task
        entries.append(entry)
        lastDecode = Task { _ = try? await task.value }
        return entry
    }

    private nonisolated static func modificationDate(_ url: URL) -> Date? {
        // A URL value remembers what it read before.
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
    }

    private func trim() {
        var bytes = entries.reduce(0) { $0 + ($1.renderer?.keptBytes ?? 0) }
        while entries.count > 2, entries.count > countLimit || bytes > memoryLimit,
              let index = entries.firstIndex(where: \.isReady), index < entries.count - 2 {
            let old = entries.remove(at: index).renderer
            bytes -= old?.keptBytes ?? 0
            old?.close()
        }
    }
}
