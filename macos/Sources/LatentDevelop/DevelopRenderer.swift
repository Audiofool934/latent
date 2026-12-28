import CoreImage
import Metal
import QuartzCore
import Synchronization

/// What the canvas asks for: an edit, and where the finished photo sits on screen in device pixels.
public struct DevelopFrame: Equatable, Sendable {
    public var recipe: DevelopRecipe
    /// Measured from the lower-left corner of the canvas.
    public var photoFrame: CGRect
    /// The long edge of the photo when it fits the window. It sets the working size.
    /// It stays that of the whole photo when the edit has a crop.
    public var fitLongEdge: CGFloat
    /// Screen pixels for each photo pixel when the cropped photo fits the window. Zero without a crop.
    public var cropScale: CGFloat
    /// The crop tool shows the whole photo, turned about the center of `photoFrame`.
    public var showsWholePhoto: Bool

    public init(recipe: DevelopRecipe, photoFrame: CGRect, fitLongEdge: CGFloat, cropScale: CGFloat = 0,
                showsWholePhoto: Bool = false) {
        self.cropScale = cropScale
        self.showsWholePhoto = showsWholePhoto
        self.recipe = recipe
        self.photoFrame = photoFrame
        self.fitLongEdge = fitLongEdge
    }
}

/// The working sizes for a photo that fits the window. The canvas and work done ahead of time share
/// these numbers, because any other size makes the RAW engine decode the photo again.
public struct DevelopFit: Equatable, Sendable {
    /// See `DevelopFrame.fitLongEdge`. It leaves the crop out, so changing the crop does not decode the photo again.
    public let longEdge: CGFloat
    /// See `DevelopFrame.cropScale`.
    public let cropScale: CGFloat

    /// The canvas size is in device pixels.
    public init(_ recipe: DevelopRecipe, photo: CGSize, canvas: CGSize) {
        func scale(_ size: CGSize) -> CGFloat { min(canvas.width / size.width, canvas.height / size.height) }
        longEdge = (max(photo.width, photo.height) * scale(photo)).rounded()
        cropScale = recipe.crop == nil ? 0 : scale(recipe.pixelSize(of: photo))
    }
}

/// One photo's way to the graphics processor. Photos do not share a context, because Core Image makes
/// every other drawing in the same context wait while it decodes a RAW file.
struct DevelopGPU: @unchecked Sendable {
    static let device = MTLCreateSystemDefaultDevice()

    let device: any MTLDevice
    let commands: any MTLCommandQueue
    let context: CIContext

    init() throws {
        guard let device = Self.device, let commands = device.makeCommandQueue() else { throw DevelopError.graphicsUnavailable }
        self.device = device
        self.commands = commands
        context = CIContext(mtlCommandQueue: commands, options: [
            .workingColorSpace: RawPhoto.workingSpace, .workingFormat: CIFormat.RGBAh.rawValue,
            .cacheIntermediates: true, .name: "Latent develop",
        ])
    }
}

/// Draws one photo. Work runs on its own queue, and only the newest waiting frame is drawn.
public final class DevelopRenderer: Sendable {
    public static let pixelFormat = MTLPixelFormat.bgr10a2Unorm
    public static let displaySpace = CGColorSpace(name: CGColorSpace.displayP3)!

    public let url: URL
    public let info: DevelopPhotoInfo
    private let photo: Confined<RawPhoto>
    private let gpu: DevelopGPU
    private let queue: DispatchQueue
    private let pending = Mutex<Request?>(nil)
    private let histogramQueue = DispatchQueue(label: "io.audiofool.Latent.histogram", qos: .utility)
    private let histogram = Mutex(HistogramWork())
    private let kept = Atomic(0)
    private let isClosed = Atomic(false)

    /// The newest edit that has no histogram yet. An older one is dropped.
    private struct HistogramWork {
        var handler: (@Sendable (DevelopHistogram) -> Void)?
        var waiting: DevelopRecipe?
        var latest: DevelopRecipe?
        var isRunning = false
    }

    private static let histogramLongEdge: CGFloat = 512

    /// Only `queue` touches the value.
    private struct Confined<Value>: @unchecked Sendable { let value: Value }

    private struct Request: @unchecked Sendable {
        let frame: DevelopFrame
        let layer: CAMetalLayer
        let completion: @Sendable (Result<Bool, any Error>) -> Void
    }

    public static var device: (any MTLDevice)? { DevelopGPU.device }

    /// Opens the file and prepares it for a window of this size. The first draw decodes it.
    public static func open(_ url: URL, fitLongEdge: CGFloat) async throws -> DevelopRenderer {
        let queue = DispatchQueue(label: "io.audiofool.Latent.develop", qos: .userInitiated)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    let gpu = try DevelopGPU()
                    return DevelopRenderer(url: url, photo: try RawPhoto(url: url, longEdge: fitLongEdge, context: gpu.context, device: gpu.device),
                                           gpu: gpu, queue: queue)
                })
            }
        }
    }

    private init(url: URL, photo: RawPhoto, gpu: DevelopGPU, queue: DispatchQueue) {
        self.url = url
        self.photo = Confined(value: photo)
        self.gpu = gpu
        self.queue = queue
        info = photo.info
    }

    /// Develops the photo for this canvas and keeps the result, so the first frame needs no decode.
    /// Also use it when the photo leaves the screen, so that it comes back at once.
    public func keep(_ recipe: DevelopRecipe, canvas: CGSize) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { [self] in
                continuation.resume(with: Result {
                    guard !isClosed.load(ordering: .relaxed) else { throw CancellationError() }
                    try autoreleasepool {
                        let fit = DevelopFit(recipe, photo: info.pixelSize, canvas: canvas)
                        photo.value.setFitLongEdge(fit.longEdge)
                        try photo.value.keep(recipe, cropScale: fit.cropScale)
                        kept.store(photo.value.keptBytes, ordering: .relaxed)
                    }
                })
            }
        }
    }

    /// Gets the RAW engine ready for this photo again after others were decoded. It draws nothing.
    public func warm() async {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                if !isClosed.load(ordering: .relaxed) { autoreleasepool { try? photo.value.warm() } }
                continuation.resume()
            }
        }
    }

    /// Graphics memory that the last `keep` holds.
    public var keptBytes: Int { kept.load(ordering: .relaxed) }

    /// Stops drawing and reporting, but stays ready to be shown again.
    public func pause() {
        onHistogram(nil)
        pending.withLock { $0 = nil }
    }

    /// Replaces a frame that has not started. The completion runs on the drawing queue and
    /// says whether the frame reached the screen; a hidden window has nowhere to draw.
    @MainActor public func draw(_ frame: DevelopFrame, on layer: CAMetalLayer,
                                completion: @escaping @Sendable (Result<Bool, any Error>) -> Void) {
        let request = Request(frame: frame, layer: layer, completion: completion)
        let wasIdle = pending.withLock { waiting in
            defer { waiting = request }
            return waiting == nil
        }
        guard wasIdle else { return }
        queue.async { [self] in
            guard let request = pending.withLock({ waiting in
                defer { waiting = nil }
                return waiting
            }) else { return }
            request.completion(Result { try present(request) })
        }
    }

    private func present(_ request: Request) throws -> Bool {
        try autoreleasepool {
            guard let drawable = request.layer.nextDrawable() else { return false }
            let texture = drawable.texture
            try draw(request.frame, into: texture)
            guard let buffer = gpu.commands.makeCommandBuffer() else { throw DevelopError.graphicsUnavailable }
            buffer.present(drawable)
            buffer.commit()
            return true
        }
    }

    /// Draws one frame into memory, in turn with the frames for the screen.
    package func render(_ frame: DevelopFrame, to texture: any MTLTexture) throws {
        try queue.sync { try draw(frame, into: texture) }
    }

    private func draw(_ frame: DevelopFrame, into texture: any MTLTexture) throws {
        let bounds = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        photo.value.setFitLongEdge(frame.fitLongEdge)
        let content = frame.showsWholePhoto ? info.pixelSize : frame.recipe.pixelSize(of: info.pixelSize)
        let image = try photo.value.image(frame.recipe, covering: frame.photoFrame.width / content.width,
                                          cropScale: frame.cropScale)
        let placed: CIImage
        if frame.showsWholePhoto {
            placed = photo.value.turned(image, by: frame.recipe.crop?.angle ?? 0, in: frame.photoFrame)
        } else if let crop = frame.recipe.crop {
            placed = photo.value.cropped(image, crop, to: frame.photoFrame)
        } else {
            placed = place(image, in: frame.photoFrame)
        }
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = Self.displaySpace
        destination.isFlipped = true
        // Core Image takes the screen's ten-bit format for unpremultiplied, and the window expects the opposite.
        destination.alphaMode = .premultiplied
        destination.isDithered = true
        // Outside the photo the canvas stays clear, so the window's own background shows.
        try gpu.context.startTask(toClear: destination)
        let visible = placed.extent.intersection(bounds)
        guard !visible.isEmpty else { return }
        try gpu.context.startTask(toRender: placed, from: visible, to: destination, at: visible.origin)
            .waitUntilCompleted()
        requestHistogram(for: frame, drawnIn: texture)
    }

    private func place(_ image: CIImage, in frame: CGRect) -> CIImage {
        let width = frame.width / image.extent.width
        let height = frame.height / image.extent.height
        // Rounding a half-pixel mismatch away keeps a 1:1 view exactly one photo pixel per screen pixel.
        let exact = abs(width - 1) * image.extent.width < 1.5 && abs(height - 1) * image.extent.height < 1.5
        return exact
            ? image.transformed(by: CGAffineTransform(translationX: frame.minX.rounded(), y: frame.minY.rounded()))
            : image.transformed(by: CGAffineTransform(a: width, b: 0, c: 0, d: height, tx: frame.minX, ty: frame.minY),
                                highQualityDownsample: true)
    }

    // MARK: Histogram

    /// Reports a new histogram after a drawn edit, on a background queue. Pass nil to stop.
    public func onHistogram(_ handler: (@Sendable (DevelopHistogram) -> Void)?) {
        histogram.withLock {
            $0.handler = handler
            $0.latest = nil
            $0.waiting = nil
        }
    }

    /// Whether the newest drawn edit still waits for its histogram.
    var isHistogramPending: Bool { histogram.withLock { $0.isRunning || $0.waiting != nil } }

    /// Runs on the drawing queue. A frame that shows the whole finished picture already holds every
    /// pixel that counts, and shrinking it costs far less than developing the photo a second time.
    private func requestHistogram(for frame: DevelopFrame, drawnIn texture: any MTLTexture) {
        let isFree = histogram.withLock { work in
            // Moving or zooming the photo does not change its histogram.
            guard work.handler != nil, work.latest != frame.recipe else { return false }
            work.latest = frame.recipe
            work.waiting = frame.recipe
            return !work.isRunning
        }
        guard isFree else { return }
        let shown = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        if !frame.showsWholePhoto, shown.insetBy(dx: -1, dy: -1).contains(frame.photoFrame),
           let drawn = CIImage(mtlTexture: texture, options: [.colorSpace: Self.displaySpace]) {
            // The texture starts at the top, and the photo's edge can cover a part of a pixel.
            let place = CGRect(x: frame.photoFrame.minX, y: shown.height - frame.photoFrame.maxY,
                               width: frame.photoFrame.width, height: frame.photoFrame.height)
            let inside = place.insetBy(dx: 1, dy: 1).integral.intersection(shown)
            startHistogram { RawPhoto.reduced(drawn.cropped(to: inside), longEdge: Self.histogramLongEdge) }
        } else {
            // After this frame, so that only the next one can wait for it.
            queue.async { [self] in startSeparateHistogram() }
        }
    }

    private func startSeparateHistogram() {
        guard let recipe = histogram.withLock({ $0.isRunning ? nil : $0.waiting }) else { return }
        startHistogram { try photo.value.small(recipe, longEdge: Self.histogramLongEdge) }
    }

    /// Starts drawing the small picture. Waiting for it and counting happen on another queue.
    private func startHistogram(_ image: () throws -> CIImage) {
        let start = ContinuousClock.now
        let handler = histogram.withLock { work in
            work.waiting = nil
            work.isRunning = work.handler != nil
            return work.handler
        }
        guard let handler else { return }
        let picture = autoreleasepool { try? DevelopHistogram.Picture(image(), gpu: gpu) }
        histogramQueue.async { [self] in
            if let result = picture?.count() { handler(result) }
            // At most twenty a second leaves the graphics processor to the photo during a drag.
            let rest = Duration.milliseconds(50) - start.duration(to: .now)
            if rest > .zero { Thread.sleep(forTimeInterval: rest / .seconds(1)) }
            histogram.withLock { $0.isRunning = false }
            // The next frame of a drag brings its own picture. After the last one, nothing else comes.
            queue.asyncAfter(deadline: .now() + .milliseconds(60)) { [self] in startSeparateHistogram() }
        }
    }

    /// Draws the edit into memory, for tests and small pictures of an edit.
    public func picture(_ recipe: DevelopRecipe, longEdge: CGFloat) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    let size = recipe.pixelSize(of: info.pixelSize)
                    let scale = min(1, longEdge / max(size.width, size.height))
                    photo.value.setFitLongEdge(max(info.pixelSize.width, info.pixelSize.height) * scale)
                    let image = try photo.value.finished(recipe, covering: scale)
                    guard let picture = gpu.context.createCGImage(image, from: image.extent.integral, format: .RGBA16,
                                                                  colorSpace: Self.displaySpace) else {
                        throw DevelopError.renderFailed("Core Image returned no picture.")
                    }
                    return picture
                })
            }
        }
    }

    /// Frees the decoded photo's graphics memory. Other open photos keep theirs.
    public func close() {
        isClosed.store(true, ordering: .relaxed)
        onHistogram(nil)
        queue.async { [self] in
            pending.withLock { $0 = nil }
            gpu.context.clearCaches()
        }
    }
}
