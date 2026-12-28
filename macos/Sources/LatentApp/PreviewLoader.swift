import CoreGraphics
import Foundation
import LatentCore
import Observation

/// The photo on screen in the preview: its contact image at once, then the large preview.
///
/// Most photos on a cloud drive have only a contact image on this Mac.
/// The service reads the large preview out of the original when the photo is viewed.
@MainActor @Observable final class PreviewLoader {
    enum Sharpening: Equatable { case idle, loading, failed(String) }

    struct Timing {
        /// How long the photo before may stay on screen, which hides the gap between two photos.
        var previousPhoto = Duration.milliseconds(120)
        /// Paging quickly past a photo asks the cloud for nothing.
        var settle = Duration.milliseconds(140)
        var poll = Duration.milliseconds(200)
        /// Staying on a photo this long suggests that its RAW file is needed next.
        var dwell = Duration.seconds(3)
    }

    private(set) var image: CGImage?
    /// The photo that `image` shows. It differs from the chosen photo for a moment while paging.
    private(set) var photoID: Int?
    private(set) var isLarge = false
    private(set) var sharpening = Sharpening.idle
    private(set) var errorMessage: String?
    /// Changes together with the image, so the photo before never jumps back to fit.
    var zoom: CGFloat = 1

    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let pipeline: ImagePipeline
    @ObservationIgnored private var outdatedSince: ContinuousClock.Instant?

    init(timing: Timing = Timing(), pipeline: ImagePipeline = .shared) {
        self.timing = timing
        self.pipeline = pipeline
    }

    /// Shows one photo and returns when nothing better can follow. Cancel it to show another photo.
    func load(_ photo: Photo?, neighbors: [Photo], client: LibraryClient, dataID: String?,
              fetchesOriginals: Bool) async {
        errorMessage = nil
        sharpening = .idle
        guard let photo else { clear(); return }
        if photoID != photo.id, image != nil, outdatedSince == nil { outdatedSince = .now }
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
            if fetchesOriginals { await fetchOriginal(of: photo, client: client, dataID: dataID) }
        } onCancel: { large?.cancel() }
    }

    private func clear() {
        image = nil
        photoID = nil
        isLarge = false
        outdatedSince = nil
        zoom = 1
    }

    /// The photo before must not pass for the new one, however fast the user pages.
    private func removePreviousPhoto(unless id: Int) async {
        guard let outdatedSince else { return }
        try? await Task.sleep(until: outdatedSince + timing.previousPhoto)
        if !Task.isCancelled, photoID != id { clear() }
    }

    private func show(_ path: String, of photo: Photo, large: Bool, client: LibraryClient) async throws {
        let result = try await pipeline.image(at: client.mediaURL(path), maximumPixelSize: 2048)
        try Task.checkCancellation()
        if photoID != photo.id {
            zoom = 1
        } else if isLarge, !large {
            return
        }
        image = result.image
        photoID = photo.id
        isLarge = large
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

    /// Starts the download of a RAW file that the user keeps looking at, so Develop opens sooner.
    private func fetchOriginal(of photo: Photo, client: LibraryClient, dataID: String?) async {
        guard let dataID, photo.isRAW, photoID == photo.id, isLarge else { return }
        do {
            try await Task.sleep(for: timing.dwell)
            guard try await client.previews([photo.id]).first?.inCloud == true else { return }
            try Task.checkCancellation()
            _ = try await client.requestOriginals([photo.id], dataID: dataID)
        } catch {} // Develop asks again and reports what goes wrong.
    }
}
