import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO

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
    private var regions: (key: RawKey, guide: CIImage)?
    private let fit: Level
    private var full: Level?

    /// A RAW filter at one size, with its last output kept so tone changes reuse the decoded photo.
    private final class Level {
        let filter: CIRAWFilter
        var scale: Float
        var key: RawKey?
        var image: CIImage?
        init(filter: CIRAWFilter, scale: Float) { self.filter = filter; self.scale = scale }
    }

    /// The values the RAW engine works with, as the filter stores them.
    private struct RawKey: Equatable {
        let scale: Float, exposure: Float, temperature: Float, tint: Float, sharpness: Float, noise: Float
    }

    init(url: URL, longEdge: CGFloat, context: CIContext) throws {
        self.context = context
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
    func image(_ recipe: DevelopRecipe, covering scale: CGFloat) throws -> CIImage {
        guard scale > CGFloat(fit.scale) * 1.01 else { return try grade(output(fit, recipe), recipe) }
        let level = try full ?? Level(filter: Self.makeFilter(url), scale: 1)
        full = level
        return try grade(output(level, recipe), recipe)
    }

    private func output(_ level: Level, _ recipe: DevelopRecipe) throws -> CIImage {
        let filter = level.filter
        let key = RawKey(scale: level.scale, exposure: Float(recipe.exposure),
                         temperature: recipe.whiteBalance.map { Float($0.temperature) } ?? asShot.temperature,
                         tint: recipe.whiteBalance.map { Float($0.tint) } ?? asShot.tint,
                         sharpness: recipe.sharpness.map { Float($0 / 100) } ?? asShot.sharpness,
                         noise: recipe.noise.map { Float($0 / 100) } ?? asShot.noise)
        if key == level.key, let image = level.image { return image }
        // Set only what changed. Setting the scale again, even to the same value, makes RAW 9 decode
        // the photo again, which takes seconds. At least one value must change before every read:
        // on macOS 27.0, reading `outputImage` twice at half size or below halves the image each time.
        let old = level.key
        level.key = nil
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
        let image = output.clampedToExtent().cropped(to: extent)
            .transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
            .insertingIntermediate(cache: true)
        level.key = key
        level.image = image
        return image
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
