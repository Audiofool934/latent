import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Metal

public enum DevelopError: LocalizedError, Sendable, Equatable {
    case graphicsUnavailable
    case unreadablePhoto
    case renderFailed(String)

    public var errorDescription: String? {
        switch self {
        case .graphicsUnavailable: "This Mac's graphics processor could not start the develop view."
        case .unreadablePhoto: "macOS cannot read this RAW file."
        case .renderFailed(let reason): "The photo could not be drawn. \(reason)"
        }
    }
}

public struct DevelopPhotoInfo: Equatable, Sendable {
    /// The full size with the camera's rotation applied.
    public let pixelSize: CGSize
    public let camera: CameraSettings
    /// "RAW 9" on macOS 27, or the newest engine macOS offers for this file.
    public let engine: String
}

/// One opened RAW file and its Core Image graph. Use it from one queue only.
final class RawPhoto {
    /// RAW 9 returns wrong colours, with a green cast, in any other working space (macOS 27.0).
    /// Wide-gamut colours survive because extended sRGB keeps values below 0 and above 1.
    static let workingSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let latestEngine = CIRAWDecoderVersion(rawValue: "9")
    private static let guideLongEdge: CGFloat = 512
    private static let guideRadius: Float = 14

    let info: DevelopPhotoInfo
    let properties: [String: Any]
    private let url: URL
    private let nativeLongEdge: CGFloat
    private let asShot: (temperature: Float, tint: Float, sharpness: Float, noise: Float)
    private let kernels: GradingKernels.Set
    private let context: CIContext
    private let device: any MTLDevice
    private var regions: (key: RawKey, guide: CIImage)?
    private let fit: Level
    private var full: Level?
    /// Serves a cropped photo that fits the window, which needs more detail than `fit` holds. `fit`
    /// keeps its size, so the crop does not slow down the guide or the histogram.
    private var close: Level?

    /// A RAW filter at one size, with its last output kept so tone changes reuse the decoded photo.
    private final class Level {
        let filter: CIRAWFilter
        var scale: Float
        /// What the filter is set to.
        var settings: RawKey?
        /// What `image` shows.
        var key: RawKey?
        var image: CIImage?
        /// The pixels of `image` when this photo owns them. Core Image cannot drop these.
        var kept: (any MTLTexture)?
        init(filter: CIRAWFilter, scale: Float) { self.filter = filter; self.scale = scale }
    }

    /// The values the RAW engine works with, as the filter stores them.
    private struct RawKey: Equatable {
        let scale: Float, exposure: Float, temperature: Float, tint: Float, sharpness: Float, noise: Float
    }

    init(url: URL, longEdge: CGFloat, context: CIContext, device: any MTLDevice) throws {
        self.context = context
        self.device = device
        kernels = try GradingKernels.shared.get()
        self.url = url
        let filter = try Self.makeFilter(url)
        nativeLongEdge = max(filter.nativeSize.width, filter.nativeSize.height)
        guard nativeLongEdge > 0, let output = filter.outputImage else { throw DevelopError.unreadablePhoto }
        properties = filter.properties as? [String: Any] ?? [:]
        asShot = (filter.neutralTemperature, filter.neutralTint, filter.sharpnessAmount, filter.luminanceNoiseReductionAmount)
        info = DevelopPhotoInfo(pixelSize: output.extent.integral.size,
            camera: CameraSettings(temperature: Double(asShot.temperature), tint: Double(asShot.tint),
                                   sharpness: Double(asShot.sharpness * 100), noise: Double(asShot.noise * 100)),
            engine: "RAW \(filter.decoderVersion.rawValue)")
        fit = Level(filter: filter, scale: 1)
        setFitLongEdge(longEdge)
    }

    private static func makeFilter(_ url: URL) throws -> CIRAWFilter {
        guard let filter = CIRAWFilter(imageURL: url) else { throw DevelopError.unreadablePhoto }
        // macOS keeps an older engine as the default for existing files.
        if filter.supportedDecoderVersions.contains(latestEngine) { filter.decoderVersion = latestEngine }
        // Keep highlights above display white. The grading step rolls them off, so the
        // Highlights slider can bring back detail that a finished image would have lost.
        filter.extendedDynamicRangeAmount = 2
        return filter
    }

    func setFitLongEdge(_ longEdge: CGFloat) {
        fit.scale = Float(min(1, max(640, longEdge) / nativeLongEdge))
    }

    /// The developed photo with its lower-left corner at zero. A scale is relative to full size.
    /// `cropScale` is the scale at which the cropped photo fits the window, or zero without a crop.
    func image(_ recipe: DevelopRecipe, covering scale: CGFloat, cropScale: CGFloat = 0) throws -> CIImage {
        if recipe.crop == nil { close = nil }
        guard scale > CGFloat(fit.scale) * 1.01 else { return try grade(output(fit, recipe), recipe) }
        if scale <= cropScale * 1.01, let level = try closeLevel(cropScale: cropScale) {
            return try grade(output(level, recipe), recipe)
        }
        let level = try full ?? Level(filter: Self.makeFilter(url), scale: 1)
        full = level
        return try grade(output(level, recipe), recipe)
    }

    /// The developed and cropped photo with its lower-left corner at zero.
    func finished(_ recipe: DevelopRecipe, covering scale: CGFloat) throws -> CIImage {
        let image = try image(recipe, covering: scale)
        guard let crop = recipe.crop else { return image }
        let size = crop.pixelSize(in: info.pixelSize), scale = min(1, scale)
        return cropped(image, crop, to: CGRect(x: 0, y: 0, width: (size.width * scale).rounded(),
                                               height: (size.height * scale).rounded()))
    }

    /// A small finished picture for the histogram. It is reduced before the grading step, so it costs little.
    func small(_ recipe: DevelopRecipe, longEdge: CGFloat) throws -> CIImage {
        let source = try output(fit, recipe)
        let size = recipe.pixelSize(of: info.pixelSize)
        let scale = min(CGFloat(fit.scale), longEdge / max(size.width, size.height))
        let image = Self.reduced(source, longEdge: max(source.extent.width, source.extent.height) * scale / CGFloat(fit.scale))
        let graded = try grade(image, recipe)
        guard let crop = recipe.crop else { return graded }
        return cropped(graded, crop, to: CGRect(x: 0, y: 0, width: max(1, (size.width * scale).rounded(.down)),
                                                height: max(1, (size.height * scale).rounded(.down))))
    }

    /// A smaller copy with its lower-left corner at zero.
    static func reduced(_ image: CIImage, longEdge: CGFloat) -> CIImage {
        let from = image.extent, scale = min(1, longEdge / max(from.width, from.height))
        let size = CGSize(width: max(1, (from.width * scale).rounded()), height: max(1, (from.height * scale).rounded()))
        return image.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -from.minX, y: -from.minY)
                .concatenating(CGAffineTransform(scaleX: size.width / from.width, y: size.height / from.height)),
                         highQualityDownsample: true)
            .cropped(to: CGRect(origin: .zero, size: size))
    }

    /// Cuts the crop out of the whole photo, at any working size, and places it in a frame.
    func cropped(_ image: CIImage, _ crop: DevelopCrop, to frame: CGRect) -> CIImage {
        let photo = info.pixelSize, size = crop.pixelSize(in: photo)
        let isFullSize = image.extent.size == photo && abs(frame.width - size.width) < 1.5 && abs(frame.height - size.height) < 1.5
        let frame = isFullSize ? CGRect(origin: CGPoint(x: frame.minX.rounded(), y: frame.minY.rounded()), size: size)
            : CGRect(x: frame.minX.rounded(), y: frame.minY.rounded(),
                     width: max(1, frame.width.rounded()), height: max(1, frame.height.rounded()))
        let placed = CGAffineTransform(scaleX: photo.width / image.extent.width, y: photo.height / image.extent.height)
            .concatenating(crop.transform(in: photo))
            .concatenating(CGAffineTransform(scaleX: frame.width / size.width, y: frame.height / size.height))
            .concatenating(CGAffineTransform(translationX: frame.minX, y: frame.minY))
        // Repeating the edge pixels keeps a crop that touches the photo's edge from fading out there.
        return image.clampedToExtent().transformed(by: placed, highQualityDownsample: true).cropped(to: frame)
    }

    /// The whole photo, turned about the center of its frame, for the crop tool.
    func turned(_ image: CIImage, by angle: Double, in frame: CGRect) -> CIImage {
        let placed = CGAffineTransform(translationX: -image.extent.width / 2, y: -image.extent.height / 2)
            .concatenating(CGAffineTransform(scaleX: frame.width / image.extent.width, y: frame.height / image.extent.height))
            .concatenating(CGAffineTransform(rotationAngle: -angle * .pi / 180))
            .concatenating(CGAffineTransform(translationX: frame.midX, y: frame.midY))
        // The grading step is opaque everywhere, also beside a turned photo, so a mask cuts the photo out.
        // Its soft edge uses only the alpha levels of the screen. In between, the pixels would glow.
        let mask = CIImage.white.cropped(to: image.extent).transformed(by: placed)
        let cut = CIFilter.sourceInCompositing()
        cut.inputImage = image.clampedToExtent().transformed(by: placed, highQualityDownsample: true)
        cut.backgroundImage = kernels.edgeMask.apply(extent: mask.extent, arguments: [mask]) ?? mask
        return cut.outputImage ?? image
    }

    private func output(_ level: Level, _ recipe: DevelopRecipe) throws -> CIImage {
        let key = RawKey(scale: level.scale, exposure: Float(recipe.exposure),
                         temperature: recipe.whiteBalance.map { Float($0.temperature) } ?? asShot.temperature,
                         tint: recipe.whiteBalance.map { Float($0.tint) } ?? asShot.tint,
                         sharpness: recipe.sharpness.map { Float($0 / 100) } ?? asShot.sharpness,
                         noise: recipe.noise.map { Float($0 / 100) } ?? asShot.noise)
        if key == level.key, let image = level.image { return image }
        let image = try output(level, key)
        level.key = key
        level.image = image
        level.kept = nil
        return image
    }

    private func output(_ level: Level, _ key: RawKey) throws -> CIImage {
        let filter = level.filter
        // Set only what changed. Setting the scale again, even to the same value, makes RAW 9 decode
        // the photo again, which takes seconds. At least one value must change before every read:
        // on macOS 27.0, reading `outputImage` twice at half size or below halves the image each time.
        let old = level.settings
        level.settings = nil
        if old?.scale != key.scale { filter.scaleFactor = key.scale }
        if old?.exposure != key.exposure { filter.exposure = key.exposure }
        if old?.temperature != key.temperature { filter.neutralTemperature = key.temperature }
        if old?.tint != key.tint { filter.neutralTint = key.tint }
        if old?.sharpness != key.sharpness { filter.sharpnessAmount = key.sharpness }
        if old?.noise != key.noise { filter.luminanceNoiseReductionAmount = key.noise }
        guard let output = filter.outputImage else { throw DevelopError.unreadablePhoto }
        let extent = output.extent.integral
        guard abs(extent.width - info.pixelSize.width * CGFloat(level.scale)) < 3 else {
            throw DevelopError.renderFailed("macOS returned the wrong photo size.")
        }
        level.settings = key
        return output.clampedToExtent().cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .insertingIntermediate(cache: true)
    }

    // MARK: Keeping the developed photo

    /// Bytes of graphics memory that `keep` holds.
    var keptBytes: Int { [fit, close].reduce(0) { $0 + ($1?.kept?.allocatedSize ?? 0) } }

    /// Finishes the RAW step for the fitted view and stores the pixels in this photo's own memory.
    ///
    /// Core Image holds only about two decoded RAW photos for the whole process and drops the others,
    /// also when their output is marked as cached (macOS 27.0). With these pixels, a photo that was
    /// developed ahead of time, or left a moment ago, appears without a new decode.
    func keep(_ recipe: DevelopRecipe, cropScale: CGFloat = 0) throws {
        full = nil
        if recipe.crop == nil { close = nil }
        let regional = recipe.highlights != 0 || recipe.shadows != 0
        if let level = try closeLevel(cropScale: recipe.crop == nil ? 0 : cropScale) {
            try keep(level, recipe)
            // The guide comes from the whole photo.
            if regional { try keep(fit, recipe) }
        } else {
            try keep(fit, recipe)
        }
        if regional { _ = try guide(recipe, for: fit.image?.extent ?? .zero) }
    }

    private func keep(_ level: Level, _ recipe: DevelopRecipe) throws {
        let image = try output(level, recipe)
        guard level.kept == nil else { return }
        let size = image.extent.size
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: Int(size.width), height: Int(size.height), mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw DevelopError.graphicsUnavailable }
        let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
        destination.colorSpace = Self.workingSpace
        try context.startTask(toRender: image, from: image.extent, to: destination, at: .zero).waitUntilCompleted()
        guard let kept = CIImage(mtlTexture: texture, options: [.colorSpace: Self.workingSpace]) else {
            throw DevelopError.graphicsUnavailable
        }
        level.image = kept
        level.kept = texture
    }

    /// Makes the RAW engine decode the photo again if it was dropped, so that the next exposure or
    /// white balance change is quick. What the photo shows stays the same.
    func warm() throws {
        let level = close ?? fit
        guard level.kept != nil, var key = level.settings else { return }
        // The engine only works for a value that differs from its last one.
        key = RawKey(scale: key.scale, exposure: key.exposure + 0.001, temperature: key.temperature, tint: key.tint,
                     sharpness: key.sharpness, noise: key.noise)
        // A small picture of the whole photo: Core Image only decodes what a drawing needs.
        let image = Self.reduced(try output(level, key), longEdge: 64)
        var pixels = [UInt16](repeating: 0, count: 64 * 64 * 4)
        context.render(image, toBitmap: &pixels, rowBytes: 64 * 8, bounds: image.extent, format: .RGBAh, colorSpace: nil)
    }

    /// The level for a cropped photo that fits the window, when `fit` holds too little detail for it.
    private func closeLevel(cropScale: CGFloat) throws -> Level? {
        guard cropScale > CGFloat(fit.scale) * 1.01, cropScale < 0.9 else { return nil }
        let level = try close ?? Level(filter: Self.makeFilter(url), scale: 1)
        level.scale = Float(cropScale)
        close = level
        return level
    }

    private func grade(_ image: CIImage, _ recipe: DevelopRecipe) throws -> CIImage {
        let regional = recipe.highlights != 0 || recipe.shadows != 0
        let guide = regional ? try guide(recipe, for: image.extent) : CIImage.black
        let tone = CIVector(x: recipe.highlights / 100, y: recipe.shadows / 100,
                            z: pow(2, recipe.contrast / 100 * 0.45), w: recipe.whites / 100)
        let colorful = recipe.vibrance != 0 || recipe.saturation != 0
        let color = CIVector(x: recipe.blacks / 100, y: recipe.vibrance / 100,
                             z: recipe.saturation / 100, w: colorful ? 1 : 0)
        guard let graded = kernels.grade.apply(extent: image.extent, arguments: [image, guide, tone, color]) else {
            throw DevelopError.graphicsUnavailable
        }
        return graded
    }

    /// The same small guide serves every size, so the fitted view, 1:1, and the export agree.
    private func guide(_ recipe: DevelopRecipe, for extent: CGRect) throws -> CIImage {
        let source = try output(fit, recipe)
        if regions == nil || regions?.key != fit.key {
            regions = try fit.key.map { ($0, try makeGuide(source)) }
        }
        guard let small = regions?.guide else { throw DevelopError.unreadablePhoto }
        let scale = Self.guideLongEdge / max(source.extent.width, source.extent.height)
        return small.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: extent.width / (source.extent.width * scale),
                                               y: extent.height / (source.extent.height * scale)))
            .cropped(to: extent)
    }

    private func makeGuide(_ source: CIImage) throws -> CIImage {
        let scale = Self.guideLongEdge / max(source.extent.width, source.extent.height)
        guard let light = kernels.logLuma.apply(extent: source.extent, arguments: [source]) else {
            throw DevelopError.graphicsUnavailable
        }
        let small = light.clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale), highQualityDownsample: true)
        let size = CGRect(x: 0, y: 0, width: (source.extent.width * scale).rounded(.up),
                          height: (source.extent.height * scale).rounded(.up))
        func average(_ image: CIImage) -> CIImage {
            let blur = CIFilter.boxBlur()
            blur.inputImage = image.clampedToExtent()
            blur.radius = Self.guideRadius
            return (blur.outputImage ?? image).cropped(to: size)
        }
        guard let moments = kernels.square.apply(extent: size, arguments: [small.cropped(to: size)]),
              let coefficients = kernels.guideCoefficients.apply(extent: size, arguments: [average(moments)]) else {
            throw DevelopError.graphicsUnavailable
        }
        // Finish these pixels here, whole. When Core Image computes only the part under a 1:1 view,
        // it returns wrong values (macOS 27.0), and highlights and shadows turn the photo black.
        let rowBytes = Int(size.width) * 8
        var pixels = Data(count: rowBytes * Int(size.height))
        pixels.withUnsafeMutableBytes {
            context.render(average(coefficients), toBitmap: $0.baseAddress!, rowBytes: rowBytes,
                           bounds: size, format: .RGBAh, colorSpace: nil)
        }
        return CIImage(bitmapData: pixels, bytesPerRow: rowBytes, size: size.size, format: .RGBAh, colorSpace: nil)
    }
}
