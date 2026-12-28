import CoreGraphics
import Foundation
import LatentCore
import Observation

/// The photo on screen in the preview, in up to three steps: its contact image at once, then the
/// large preview, then the full resolution.
///
/// Most photos on a cloud drive have only a contact image on this Mac.
/// The service reads the large preview out of the original when the photo is viewed.
@MainActor @Observable final class PreviewLoader {
    enum Sharpening: Equatable { case idle, loading, failed(String) }

    /// How the full resolution of the photo on screen is coming along.
    enum Full: Equatable {
        case idle
        /// It is on a cloud drive, and nothing asked for it yet.
        case waiting(bytes: Int64)
        case downloading(done: Int64, total: Int64, retrying: Bool)
        case decoding
        case ready
        case failed(String)
    }

    struct Timing {
        /// How long the photo before may stay on screen, which hides the gap between two photos.
        var previousPhoto = Duration.milliseconds(120)
        /// Paging quickly past a photo asks the cloud for nothing.
        var settle = Duration.milliseconds(140)
        /// Paging quickly past a photo does not decode it. Shorter, because it costs no download.
        var decode = Duration.milliseconds(50)
        var poll = Duration.milliseconds(200)
        /// Staying on a photo this long is worth the download of the camera's full-size picture.
        var shortDwell = Duration.milliseconds(500)
        /// Staying on a photo this long is worth the download of a whole original.
        var dwell = Duration.seconds(3)
    }

    struct FullRequest: Equatable {
        /// The size of the viewer in pixels.
        var view: CGSize
        /// The user zoomed in and waits for the details.
        var isUrgent = false
        /// A cloud photo that stays on screen may download.
        var isAutomatic = true
    }

    private(set) var image: CGImage?
    /// The full resolution of the photo on screen. It covers `image`.
    private(set) var picture: FullPicture?
    /// The photo that `image` and `picture` show. It differs from the chosen photo for a moment while paging.
    private(set) var photoID: Int?
    private(set) var isLarge = false
    private(set) var sharpening = Sharpening.idle
    private(set) var full = Full.idle
    private(set) var errorMessage: String?

    @ObservationIgnored let store: FullPictureStore
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let pipeline: ImagePipeline
    @ObservationIgnored private var outdatedSince: ContinuousClock.Instant?

    init(timing: Timing = Timing(), pipeline: ImagePipeline = .shared, store: FullPictureStore = FullPictureStore()) {
        self.timing = timing
        self.pipeline = pipeline
        self.store = store
    }

    /// The size of what is on screen.
    var shownSize: CGSize? { picture?.pixelSize ?? image.map { CGSize(width: $0.width, height: $0.height) } }

    /// Shows one photo and returns when nothing better can follow. Cancel it to show another photo.
    func load(_ photo: Photo?, neighbors: [Photo], client: LibraryClient, dataID: String?) async {
        errorMessage = nil
        sharpening = .idle
        guard let photo else { clear(); return }
        if photoID != photo.id, let ready = store.ready(photo) { show(ready, of: photo) }
        if photoID != photo.id, photoID != nil, outdatedSince == nil { outdatedSince = .now }
        let expiry = Task { await removePreviousPhoto(unless: photo.id) }
        defer { expiry.cancel() }

        let large = photo.previewAvailable
            ? Task { try await self.show(photo.previewUrl, of: photo, large: true, client: client) } : nil
        await withTaskCancellationHandler {
            var failure: Error?
            do { try await show(photo.contactUrl, of: photo, large: false, client: client) } catch { failure = error }
            if let large {
                // A preview that left the cache since the gallery loaded is fetched again below.
                do { try await large.value; failure = nil } catch { failure = failure ?? error }
            }
            guard !Task.isCancelled else { return }
            if photoID != photo.id { errorMessage = failure?.localizedDescription }
            await sharpen(photo, neighbors: neighbors, client: client, dataID: dataID)
        } onCancel: { large?.cancel() }
    }

    private func clear() {
        image = nil
        picture = nil
        photoID = nil
        isLarge = false
        outdatedSince = nil
    }

    /// The photo before must not pass for the new one, however fast the user pages.
    private func removePreviousPhoto(unless id: Int) async {
        guard let outdatedSince else { return }
        try? await Task.sleep(until: outdatedSince + timing.previousPhoto)
        if !Task.isCancelled, photoID != id { clear() }
    }

    private func show(_ path: String, of photo: Photo, large: Bool, client: LibraryClient) async throws {
        let result = try await pipeline.image(at: client.mediaURL(path), maximumPixelSize: ImagePipeline.previewSize)
        try Task.checkCancellation()
        if photoID == photo.id, isLarge, !large { return }
        if photoID != photo.id { picture = nil }
        image = result.image
        photoID = photo.id
        isLarge = large
        outdatedSince = nil
        errorMessage = nil
    }

    private func show(_ picture: FullPicture, of photo: Photo) {
        if photoID != photo.id { image = nil; isLarge = false }
        self.picture = picture
        photoID = photo.id
        full = .ready
        outdatedSince = nil
        errorMessage = nil
    }

    /// Asks for the large previews that are missing around this photo, and waits for its own.
    private func sharpen(_ photo: Photo, neighbors: [Photo], client: LibraryClient, dataID: String?) async {
        let done = photoID == photo.id && isLarge
        guard let dataID, !done || neighbors.contains(where: { !$0.previewAvailable }) else { return }
        do {
            try await Task.sleep(for: timing.settle)
            let ids = [photo.id] + neighbors.map(\.id)
            var state = try await client.requestPreviews(ids, dataID: dataID).first
            while !(photoID == photo.id && isLarge) {
                try Task.checkCancellation()
                guard let current = state, current.assetId == photo.id else { throw LibraryError.invalidResponse }
                switch current.status {
                case .ready:
                    guard let url = current.previewUrl else { throw LibraryError.invalidResponse }
                    try await show(url, of: photo, large: true, client: client)
                case .failed:
                    throw LibraryError.server(current.error ?? "The preview could not be loaded.")
                case .loading, .missing:
                    try await Task.sleep(for: timing.poll)
                    sharpening = .loading
                    // Something else replaced the work list, so this photo asks for its place again.
                    state = current.status == .missing
                        ? try await client.requestPreviews(ids, dataID: dataID).first
                        : try await client.previews([photo.id]).first
                }
            }
            sharpening = .idle
        } catch {
            guard !Task.isCancelled, !(photoID == photo.id && isLarge) else { return }
            sharpening = .failed(error.localizedDescription)
            if photoID != photo.id { errorMessage = error.localizedDescription }
        }
    }

    // MARK: Full resolution

    /// Shows the full resolution of one photo, then gets its neighbors ready.
    /// It runs beside `load`, because a local original is often faster than the preview.
    func loadFull(_ photo: Photo?, neighbors: [Photo], client: LibraryClient, dataID: String?, request: FullRequest) async {
        guard let photo, let dataID, request.view.width > 0, request.view.height > 0 else {
            full = .idle
            if photo == nil { store.close() }
            return
        }
        store.want([photo.id] + neighbors.map(\.id))
        if let ready = store.ready(photo) { show(ready, of: photo) } else if photoID != photo.id || picture == nil { full = .idle }
        let start = ContinuousClock.now
        do {
            try await Task.sleep(for: timing.decode)
            let ids = [photo.id] + neighbors.map(\.id)
            var states = try await client.originals(ids)
            guard let own = states.first(where: { $0.assetId == photo.id }) else { throw LibraryError.invalidResponse }
            if let file = own.file {
                try await decode(photo, file: file, view: request.view)
                await decodeAhead(neighbors, states: states, view: request.view)
            } else if !request.isUrgent, !request.isAutomatic {
                full = .waiting(bytes: own.bytesTotal)
            }
            try Task.checkCancellation()
            guard request.isUrgent || request.isAutomatic else { return }
            // The next photos follow, so that a series on a cloud drive pages like one on this Mac.
            // A whole original of a photo that nobody looks at yet is worth it only while judging focus.
            let wanted = states.filter {
                $0.file == nil && (request.isUrgent || $0.assetId == photo.id || $0.embedded != nil)
            }
            guard !wanted.isEmpty else { return }
            if !request.isUrgent {
                if own.file == nil { full = .waiting(bytes: own.bytesTotal) }
                let needsWholeFile = own.file == nil && own.embedded == nil
                try await Task.sleep(until: start + (needsWholeFile ? timing.dwell : timing.shortDwell))
            }
            states = try await client.requestOriginals(wanted.map(\.assetId), dataID: dataID)
            try await follow(photo, neighbors: neighbors, states: states, client: client, request: request)
        } catch {
            guard !Task.isCancelled, picture == nil || photoID != photo.id else { return }
            full = .failed(error.localizedDescription)
        }
    }

    /// Watches downloads until each one ended, and decodes what arrives.
    private func follow(_ photo: Photo, neighbors: [Photo], states: [LocalOriginal], client: LibraryClient,
                        request: FullRequest) async throws {
        var states = states
        while true {
            try Task.checkCancellation()
            if full != .ready, let own = states.first(where: { $0.assetId == photo.id }) {
                switch own.status {
                case .ready:
                    guard let file = own.file else { throw LibraryError.invalidResponse }
                    try await decode(photo, file: file, view: request.view)
                case .failed: throw LibraryError.server(own.error ?? "The full resolution could not be downloaded.")
                case .missing, .queued, .downloading:
                    full = .downloading(done: own.bytesDone, total: own.bytesTotal, retrying: own.retrying ?? false)
                }
            }
            if full == .ready { await decodeAhead(neighbors, states: states, view: request.view) }
            // Another request can replace this one. Then nothing is on its way any more.
            guard states.contains(where: { $0.status == .queued || $0.status == .downloading }) else {
                if full != .ready { full = .waiting(bytes: states.first?.bytesTotal ?? 0) }
                return
            }
            try await Task.sleep(for: timing.poll)
            states = try await client.originals(states.map(\.assetId))
        }
    }

    private func decode(_ photo: Photo, file: PictureFile, view: CGSize) async throws {
        if store.ready(photo)?.fits(view) != true, full != .ready { full = .decoding }
        let picture = try await store.picture(photo, file: file, view: view)
        try Task.checkCancellation()
        show(picture, of: photo)
    }

    private func decodeAhead(_ neighbors: [Photo], states: [LocalOriginal], view: CGSize) async {
        for photo in neighbors {
            guard !Task.isCancelled, store.hasRoom(for: photo) else { return }
            guard let file = states.first(where: { $0.assetId == photo.id })?.file else { continue }
            _ = try? await store.picture(photo, file: file, view: view, isAhead: true)
        }
    }
}
