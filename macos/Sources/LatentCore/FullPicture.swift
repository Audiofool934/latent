import CoreImage
import Foundation
import ImageIO
import IOSurface
import Metal

/// Where the full resolution of a photo is on this Mac.
public struct PictureFile: Equatable, Sendable {
    /// A complete JPEG that the camera put inside its RAW file.
    public struct Embedded: Decodable, Equatable, Sendable {
        public let offset: Int
        public let length: Int
        /// The EXIF orientation of the RAW file. The JPEG often has none of its own.
        public let orientation: Int

        public init(offset: Int, length: Int, orientation: Int) {
            self.offset = offset
            self.length = length
            self.orientation = orientation
        }
    }

    public let url: URL
    public let embedded: Embedded?

    public init(url: URL, embedded: Embedded? = nil) {
        self.url = url
        self.embedded = embedded
    }
}

public enum PictureError: LocalizedError, Sendable, Equatable {
    case graphicsUnavailable
    case unreadablePhoto

    public var errorDescription: String? {
        switch self {
        case .graphicsUnavailable: "This Mac's graphics processor could not show the full resolution."
        case .unreadablePhoto: "macOS cannot read this photo at full resolution."
        }
    }
}

/// A photo at full resolution, in memory that the screen uses without another copy.
///
/// The graphics processor does not smooth a picture that it makes much smaller, so there are smaller
/// copies too: one of half the size, and one that has exactly the pixels of the fitted photo.
public struct FullPicture: @unchecked Sendable {
    // Nothing writes to a surface after it is made.
    public let full: IOSurface
    public let half: IOSurface?
    public let fitted: IOSurface?

    public var pixelSize: CGSize { full.size }
    public var cost: Int { [full, half, fitted].reduce(0) { $0 + ($1?.allocationSize ?? 0) } }

    /// The smallest copy that has a pixel for each pixel on the screen.
    public func surface(covering width: CGFloat) -> IOSurface {
        [fitted, half].compactMap { $0 }.first { CGFloat($0.width) >= width * 0.99 } ?? full
    }

    /// The pixels of a photo that is fitted in a view.
    public static func fittedSize(of size: CGSize, in view: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0, view.width > 0, view.height > 0 else { return size }
        let scale = min(1, view.width / size.width, view.height / size.height)
        return CGSize(width: max(1, (size.width * scale).rounded()), height: max(1, (size.height * scale).rounded()))
    }

    /// Whether the fitted copy still suits the view. It never has to be larger than the photo.
    public func fits(_ view: CGSize) -> Bool {
        let wanted = Self.fittedSize(of: pixelSize, in: view)
        let present = fitted?.size ?? pixelSize
        return abs(present.width - wanted.width) <= 2 || (fitted == nil && wanted.width > pixelSize.width * 0.9)
    }
}

private extension IOSurface {
    var size: CGSize { CGSize(width: width, height: height) }
}

/// Decodes photos at full resolution. Every call works on its own, so one photo never waits for another.
public enum PictureDecoder {
    /// Core Image needs a wide linear space: the RAW engines return wrong colors in a small one.
    private static let workingSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let outputSpace = CGColorSpace(name: CGColorSpace.displayP3)!
    private static let tenBits: UInt32 = 0x6C31_3072 // 'l10r', which has no visible steps in a sky.
    /// The largest texture of the graphics processor.
    static let maximumEdge = 16384
    private static let device = MTLCreateSystemDefaultDevice()

    public static var isAvailable: Bool { device != nil }

    /// Blocks for the whole decode: about 0.1 s for a JPEG and 0.2 to 0.6 s for a RAW file.
    public static func decode(_ file: PictureFile, fitting view: CGSize) throws -> FullPicture {
        try autoreleasepool {
            let context = try makeContext()
            let image = try open(file)
            let full = try render(image, size: image.extent.size, context: context)
            return try withCopies(full, half: nil, fitting: view, context: context)
        }
    }

    /// Makes another fitted copy, for example after the window changed its size.
    public static func refit(_ picture: FullPicture, fitting view: CGSize) throws -> FullPicture {
        try autoreleasepool { try withCopies(picture.full, half: picture.half, fitting: view, context: makeContext()) }
    }

    private static func makeContext() throws -> CIContext {
        guard let queue = device?.makeCommandQueue() else { throw PictureError.graphicsUnavailable }
        return CIContext(mtlCommandQueue: queue, options: [
            .workingColorSpace: workingSpace, .workingFormat: CIFormat.RGBAh.rawValue, .cacheIntermediates: false,
        ])
    }

    private static func open(_ file: PictureFile) throws -> CIImage {
        if let embedded = file.embedded, let image = try? openEmbedded(embedded, in: file.url) { return image }
        if let filter = CIRAWFilter(imageURL: file.url), filter.nativeSize.width > 0 {
            // The default engine, not the newest one: RAW 9 needs six times as long for the same details.
            guard let output = filter.outputImage else { throw PictureError.unreadablePhoto }
            return atOrigin(output)
        }
        // Read, not mapped: a drive that is unplugged must cause an error and not a crash.
        guard let source = CGImageSourceCreateWithData(try Data(contentsOf: file.url) as CFData, nil) else {
            throw PictureError.unreadablePhoto
        }
        return try open(source, orientation: nil)
    }

    private static func openEmbedded(_ embedded: PictureFile.Embedded, in url: URL) throws -> CIImage {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(embedded.offset))
        guard let data = try handle.read(upToCount: embedded.length), data.count == embedded.length,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw PictureError.unreadablePhoto }
        return try open(source, orientation: embedded.orientation)
    }

    private static func open(_ source: CGImageSource, orientation: Int?) throws -> CIImage {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let own = (properties[kCGImagePropertyOrientation] as? Int) ?? 1
        let edge = max(properties[kCGImagePropertyPixelWidth] as? Int ?? 0, properties[kCGImagePropertyPixelHeight] as? Int ?? 0)
        let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
        let small = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: maximumEdge,
                     kCGImageSourceShouldCacheImmediately: true] as [CFString: Any] as CFDictionary
        guard let image = edge > maximumEdge ? CGImageSourceCreateThumbnailAtIndex(source, 0, small)
            : CGImageSourceCreateImageAtIndex(source, 0, options) else { throw PictureError.unreadablePhoto }
        // The RAW file's orientation counts only when the picture has none.
        let turn = own == 1 ? orientation ?? 1 : own
        return atOrigin(CIImage(cgImage: image).oriented(forExifOrientation: Int32(turn)))
    }

    private static func atOrigin(_ image: CIImage) -> CIImage {
        let extent = image.extent.integral
        return image.cropped(to: extent).transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
    }

    private static func withCopies(_ full: IOSurface, half: IOSurface?, fitting view: CGSize, context: CIContext) throws -> FullPicture {
        let size = full.size
        let wanted = FullPicture.fittedSize(of: size, in: view)
        let halfSize = CGSize(width: (size.width / 2).rounded(), height: (size.height / 2).rounded())
        let half = try half ?? render(CIImage(ioSurface: full), size: halfSize, context: context)
        // A fitted photo that is almost full size needs no copy of its own.
        guard wanted.width <= size.width * 0.9 else { return FullPicture(full: full, half: half, fitted: nil) }
        let source = wanted.width <= halfSize.width ? half : full
        return FullPicture(full: full, half: half, fitted: try render(CIImage(ioSurface: source), size: wanted, context: context))
    }

    private static func render(_ image: CIImage, size: CGSize, context: CIContext) throws -> IOSurface {
        guard size.width >= 1, size.height >= 1, max(size.width, size.height) <= CGFloat(maximumEdge),
              let surface = IOSurface(properties: [.width: Int(size.width), .height: Int(size.height),
                                                   .bytesPerElement: 4, .pixelFormat: tenBits]) else {
            throw PictureError.graphicsUnavailable
        }
        var image = image
        if image.extent.size != size {
            image = image.clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: size.width / image.extent.width, y: size.height / image.extent.height),
                             highQualityDownsample: true)
        }
        let destination = CIRenderDestination(ioSurface: surface)
        destination.colorSpace = outputSpace
        destination.isDithered = true
        try context.startTask(toRender: image, from: CGRect(origin: .zero, size: size), to: destination, at: .zero)
            .waitUntilCompleted()
        // Without its color space, the screen would show the surface as if it were sRGB.
        if let space = outputSpace.copyPropertyList() { IOSurfaceSetValue(surface, kIOSurfaceColorSpace, space) }
        return surface
    }
}
