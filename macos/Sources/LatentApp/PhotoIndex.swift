import LatentCore

/// Finds photos by id without walking the whole list.
///
/// The window asks for the selected photo many times during one update. With thousands of photos
/// on screen, a search through the list for each of those questions costs more than a frame.
struct PhotoIndex {
    private var positions: [Int: Int] = [:]
    private var isStale = true

    /// Call when the list changes. The next search that needs it reads the list again.
    mutating func invalidate() { isStale = true }

    mutating func position(of id: Int, in photos: [Photo]) -> Int? {
        // A rating changes the list but not the order, so an answer that still fits needs no new list.
        if let position = positions[id], photos.indices.contains(position), photos[position].id == id { return position }
        guard isStale else { return nil }
        positions = Dictionary(photos.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        isStale = false
        return positions[id]
    }
}

/// Gets the photos beside the open preview ready, so that paging shows them at once.
@MainActor final class PreviewPreloader {
    private var task: Task<Void, Never>?
    private let pipeline: ImagePipeline

    init(pipeline: ImagePipeline = .shared) { self.pipeline = pipeline }

    /// Photos to load, the most likely one first.
    static func neighbours(of index: Int, in photos: [Photo], backwards: Bool) -> [Photo] {
        (backwards ? [-1, -2, 1] : [1, 2, -1]).map { index + $0 }.filter(photos.indices.contains).map { photos[$0] }
    }

    /// Loads the photo in view first, then its neighbours one by one.
    func show(_ photo: Photo, neighbours: [Photo], client: LibraryClient) {
        let previous = task
        // A photo without a cached preview could make the service fetch its original. PreviewLoader asks for those.
        let urls = ([photo] + neighbours).filter(\.previewAvailable).compactMap { try? client.mediaURL($0.previewUrl) }
        task = Task { [pipeline] in
            for (index, url) in urls.enumerated() {
                guard index == 0 || !Task.isCancelled else { return }
                _ = try? await pipeline.image(at: url, maximumPixelSize: ImagePipeline.previewSize)
                // The last list may be loading the photo that is now in view. Stopping it earlier would start that again.
                if index == 0 { previous?.cancel() }
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}
