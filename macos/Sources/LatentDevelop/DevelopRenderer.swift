import CoreImage
import Metal
import QuartzCore
import Synchronization

/// What the canvas asks for: an edit, and where the whole photo sits on screen in device pixels.
public struct DevelopFrame: Equatable, Sendable {
    public var recipe: DevelopRecipe
    /// Measured from the lower-left corner of the canvas.
    public var photoFrame: CGRect
    /// The long edge of the photo when it fits the window. It sets the working size.
    public var fitLongEdge: CGFloat

    public init(recipe: DevelopRecipe, photoFrame: CGRect, fitLongEdge: CGFloat) {
        self.recipe = recipe
        self.photoFrame = photoFrame
        self.fitLongEdge = fitLongEdge
    }
}

struct DevelopGPU: @unchecked Sendable {
    let device: any MTLDevice
    let commands: any MTLCommandQueue
    let context: CIContext

    static let shared: DevelopGPU? = {
        guard let device = MTLCreateSystemDefaultDevice(), let commands = device.makeCommandQueue() else { return nil }
        return DevelopGPU(device: device, commands: commands, context: CIContext(mtlCommandQueue: commands, options: [
            .workingColorSpace: RawPhoto.workingSpace, .workingFormat: CIFormat.RGBAh.rawValue,
            .cacheIntermediates: true, .name: "Latent develop",
        ]))
    }()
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

    /// Only `queue` touches the value.
    private struct Confined<Value>: @unchecked Sendable { let value: Value }

    private struct Request: @unchecked Sendable {
        let frame: DevelopFrame
        let layer: CAMetalLayer
        let completion: @Sendable (Result<Bool, any Error>) -> Void
    }

    public static var device: (any MTLDevice)? { DevelopGPU.shared?.device }

    /// Opens the file and prepares it for a window of this size. The first draw decodes it.
    public static func open(_ url: URL, fitLongEdge: CGFloat) async throws -> DevelopRenderer {
        let queue = DispatchQueue(label: "io.audiofool.Latent.develop", qos: .userInitiated)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result {
                    guard let gpu = DevelopGPU.shared else { throw DevelopError.graphicsUnavailable }
                    return DevelopRenderer(url: url, photo: try RawPhoto(url: url, longEdge: fitLongEdge, context: gpu.context), gpu: gpu, queue: queue)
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
            try render(request.frame, to: texture)
            guard let buffer = gpu.commands.makeCommandBuffer() else { throw DevelopError.graphicsUnavailable }
            buffer.present(drawable)
            buffer.commit()
            return true
        }
    }

    func render(_ frame: DevelopFrame, to texture: any MTLTexture) throws {
        let bounds = CGRect(x: 0, y: 0, width: texture.width, height: texture.height)
        photo.value.setFitLongEdge(frame.fitLongEdge)
        let scale = frame.photoFrame.width / info.pixelSize.width
        let image = try photo.value.image(frame.recipe, covering: scale)
        let width = frame.photoFrame.width / image.extent.width
        let height = frame.photoFrame.height / image.extent.height
        // Rounding a half-pixel mismatch away keeps a 1:1 view exactly one photo pixel per screen pixel.
        let exact = abs(width - 1) * image.extent.width < 1.5 && abs(height - 1) * image.extent.height < 1.5
        let placed = exact
            ? image.transformed(by: CGAffineTransform(translationX: frame.photoFrame.minX.rounded(),
                                                      y: frame.photoFrame.minY.rounded()))
            : image.transformed(by: CGAffineTransform(a: width, b: 0, c: 0, d: height, tx: frame.photoFrame.minX,
                                                      ty: frame.photoFrame.minY), highQualityDownsample: true)
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = Self.displaySpace
        destination.isFlipped = true
        destination.isDithered = true
        // Outside the photo the canvas stays clear, so the window's own background shows.
        try gpu.context.startTask(toClear: destination)
        let visible = placed.extent.intersection(bounds)
        guard !visible.isEmpty else { return }
        try gpu.context.startTask(toRender: placed, from: visible, to: destination, at: visible.origin)
            .waitUntilCompleted()
    }

    /// Draws the edit into memory, for tests and small pictures of an edit.
    public func picture(_ recipe: DevelopRecipe, longEdge: CGFloat) async throws -> CGImage {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                continuation.resume(with: Result {
                    let scale = min(1, longEdge / max(info.pixelSize.width, info.pixelSize.height))
                    photo.value.setFitLongEdge(longEdge)
                    let image = try photo.value.image(recipe, covering: scale)
                    guard let picture = gpu.context.createCGImage(image, from: image.extent.integral, format: .RGBA16,
                                                                  colorSpace: Self.displaySpace) else {
                        throw DevelopError.renderFailed("Core Image returned no picture.")
                    }
                    return picture
                })
            }
        }
    }

    /// Frees the decoded photo's graphics memory once no newer photo uses the context.
    public func close() {
        queue.async { [self] in
            pending.withLock { $0 = nil }
            gpu.context.clearCaches()
        }
    }
}
