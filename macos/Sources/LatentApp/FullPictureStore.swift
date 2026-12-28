import CoreGraphics
import Dispatch
import Foundation
import LatentCore

/// Keeps the full resolution of the photo on screen and of the photos that paging reaches next.
///
/// One photo of 60 megapixels takes about 300 MB, so only a few stay, and the ones that paging
/// needs last leave first.
@MainActor final class FullPictureStore {
    typealias Decode = @Sendable (PictureFile, CGSize) throws -> FullPicture

    private struct Entry { let picture: FullPicture; let fingerprint: String?; var used: UInt64 }
    private struct Job { let id: UUID; let fingerprint: String?; let task: Task<FullPicture, any Error> }

    private var entries: [Int: Entry] = [:]
    private var jobs: [Int: Job] = [:]
    /// Photos in the order in which they are needed. The first one is on screen.
    private var wanted: [Int] = []
    private var clock: UInt64 = 0
    private var sizes: [String: CGSize] = [:]
    private var release: Task<Void, Never>?
    private let budget: Int
    private let decode: Decode
    private let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    // The photo on screen has its own queue, so it never waits for one that is decoded ahead of time.
    private let front = DispatchQueue(label: "Latent full picture", qos: .userInitiated)
    private let ahead = DispatchQueue(label: "Latent full picture ahead", qos: .utility)

    init(budget: Int? = nil, decode: @escaping Decode = { try PictureDecoder.decode($0, fitting: $1) }) {
        let memory = Int(clamping: ProcessInfo.processInfo.physicalMemory / 12)
        self.budget = budget ?? min(1_600_000_000, max(500_000_000, memory))
        self.decode = decode
        pressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.keepOnlyPhotoOnScreen() }
        }
        pressure.activate()
    }

    isolated deinit { pressure.cancel() }

    var storedIDs: Set<Int> { Set(entries.keys) }

    /// Tells the store what the viewer needs, the photo on screen first.
    func want(_ ids: [Int]) {
        release?.cancel()
        wanted = ids
    }

    /// The viewer closed. Opening it again soon is common, so the pictures stay for a moment.
    func close(after delay: Duration = .seconds(20)) {
        wanted = []
        release?.cancel()
        release = Task {
            try? await Task.sleep(for: delay)
            if !Task.isCancelled { entries = [:] }
        }
    }

    func ready(_ photo: Photo) -> FullPicture? {
        guard let entry = entries[photo.id], entry.fingerprint == photo.fingerprint else { return nil }
        clock &+= 1
        entries[photo.id]?.used = clock
        return entry.picture
    }

    /// Whether another photo fits beside the ones that are needed sooner.
    func hasRoom(for photo: Photo) -> Bool {
        let sooner = wanted.prefix { $0 != photo.id }.compactMap { entries[$0]?.picture.cost }
        return sooner.reduce(0, +) + (sooner.max() ?? 0) <= budget
    }

    /// Decodes a photo, or waits for the decode that already runs.
    /// A decode cannot stop halfway. It finishes when the viewer moves on, and paging back finds it.
    func picture(_ photo: Photo, file: PictureFile, view: CGSize, isAhead: Bool = false) async throws -> FullPicture {
        if let picture = ready(photo) {
            if picture.fits(view) { return picture }
            let refitted = try await run(on: front) { try PictureDecoder.refit(picture, fitting: view) }
            keep(refitted, for: photo)
            return refitted
        }
        if let job = jobs[photo.id], job.fingerprint == photo.fingerprint { return try await job.task.value }
        let id = UUID(), decode = decode, queue = isAhead ? ahead : front
        let task = Task {
            defer { if jobs[photo.id]?.id == id { jobs[photo.id] = nil } }
            let picture = try await run(on: queue) { try decode(file, view) }
            keep(picture, for: photo)
            return picture
        }
        jobs[photo.id] = Job(id: id, fingerprint: photo.fingerprint, task: task)
        return try await task.value
    }

    private func run(on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> FullPicture) async throws -> FullPicture {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    private func keep(_ picture: FullPicture, for photo: Photo) {
        clock &+= 1
        entries[photo.id] = Entry(picture: picture, fingerprint: photo.fingerprint, used: clock)
        remember(picture.pixelSize, of: photo)
        var total = entries.values.reduce(0) { $0 + $1.picture.cost }
        let places = Dictionary(wanted.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        // Photos that nobody waits for leave first, the oldest one before the others.
        let leaving = entries.sorted {
            let (a, b) = (places[$0.key] ?? .max, places[$1.key] ?? .max)
            return a == b ? $0.value.used < $1.value.used : a > b
        }
        for (id, entry) in leaving where total > budget && id != wanted.first {
            entries[id] = nil
            total -= entry.picture.cost
        }
    }

    private func keepOnlyPhotoOnScreen() {
        entries = entries.filter { $0.key == wanted.first }
    }

    // MARK: Expected size

    private static func camera(_ photo: Photo) -> String? {
        photo.cameraModel.map { "\($0) \((photo.name as NSString).pathExtension.lowercased())" }
    }

    private func remember(_ size: CGSize, of photo: Photo) {
        if let camera = Self.camera(photo) { sizes[camera] = size }
    }

    /// The full size before it is on this Mac, so that 100% is right while the picture still loads.
    /// The catalog knows it for some files. Otherwise photos of one camera have the same size.
    func expectedSize(of photo: Photo, shownAs shown: CGSize) -> CGSize? {
        if let size = entries[photo.id]?.picture.pixelSize { return size }
        let known = photo.exif.flatMap { exif in
            exif.imageWidth.flatMap { width in exif.imageHeight.map { CGSize(width: width, height: $0) } }
        }
        guard shown.width > 0, shown.height > 0, let size = known ?? Self.camera(photo).flatMap({ sizes[$0] }),
              max(size.width, size.height) > max(shown.width, shown.height) else { return nil }
        let long = max(size.width, size.height), short = min(size.width, size.height)
        // A cropped photo, or one in another shape, does not have the size of the others.
        guard abs(long / short - max(shown.width, shown.height) / min(shown.width, shown.height)) < 0.03 else { return nil }
        return shown.width >= shown.height ? CGSize(width: long, height: short) : CGSize(width: short, height: long)
    }
}
