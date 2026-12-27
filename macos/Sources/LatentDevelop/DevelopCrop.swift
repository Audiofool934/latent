import CoreGraphics
import Foundation

/// The part of a photo that an edit keeps, and how far the photo is turned to straighten it.
///
/// Everything is a share of the upright photo, so the same crop fits every working size. The crop
/// is a rectangle in the straightened picture. Its center is a place in the photo itself.
/// The service checks the same names and limits in `latent/develop.py`.
public struct DevelopCrop: Equatable, Sendable {
    /// The center, measured from the top left of the upright photo.
    public var x = 0.5
    public var y = 0.5
    /// The sides, as shares of the photo's width and height.
    public var width = 1.0
    public var height = 1.0
    /// Degrees. A positive angle turns the photo clockwise.
    public var angle = 0.0

    public static let full = DevelopCrop()
    public static let angleRange = -45.0...45.0
    static let sideRange = 0.01...1.0

    public init() {}

    public init(x: Double, y: Double, width: Double, height: Double, angle: Double = 0) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.angle = angle
    }

    public var isFull: Bool { angle == 0 && width > 1 - 1e-9 && height > 1 - 1e-9 }
}

extension DevelopCrop: Codable {
    private enum CodingKeys: String, CodingKey { case x, y, width, height, angle }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        func number(_ key: CodingKeys, in range: ClosedRange<Double>) throws -> Double {
            let value = try values.decode(Double.self, forKey: key)
            guard range.contains(value) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "This crop is not valid.")
            }
            return value
        }
        self.init(x: try number(.x, in: 0...1), y: try number(.y, in: 0...1),
                  width: try number(.width, in: Self.sideRange), height: try number(.height, in: Self.sideRange),
                  angle: try number(.angle, in: Self.angleRange))
    }
}

/// An edge or a corner of the crop: -1 is left or top, 1 is right or bottom, and 0 is neither.
public struct CropHandle: Hashable, Sendable {
    public let horizontal: Int
    public let vertical: Int
    public init(_ horizontal: Int, _ vertical: Int) {
        self.horizontal = horizontal
        self.vertical = vertical
    }
    public var isCorner: Bool { horizontal != 0 && vertical != 0 }
    public static let all = [(-1, -1), (1, -1), (-1, 1), (1, 1), (0, -1), (0, 1), (-1, 0), (1, 0)].map { CropHandle($0.0, $0.1) }
}

// MARK: Geometry

/// Lengths are photo pixels. "Straightened" coordinates start at the photo's center and run right
/// and down along the crop's own sides.
extension DevelopCrop {
    private var cosine: Double { cos(angle * .pi / 180) }
    private var sine: Double { sin(angle * .pi / 180) }

    /// Width divided by height, in pixels.
    public func ratio(in photo: CGSize) -> Double { width * photo.width / (height * photo.height) }

    /// The upright box around the turned crop. The crop is inside the photo exactly when this box is.
    private func bounds(in photo: CGSize) -> CGSize {
        let (w, h) = (width * photo.width, height * photo.height)
        return CGSize(width: w * abs(cosine) + h * abs(sine), height: w * abs(sine) + h * abs(cosine))
    }

    /// The nearest crop of the same shape without empty corners: first smaller, then moved inside.
    public func fitted(in photo: CGSize) -> DevelopCrop {
        var result = self
        let box = bounds(in: photo)
        let scale = min(photo.width / box.width, photo.height / box.height)
        if scale < 1 - 1e-12 {
            result.width *= scale
            result.height *= scale
        }
        let half = result.bounds(in: photo)
        let (marginX, marginY) = (min(0.5, half.width / photo.width / 2), min(0.5, half.height / photo.height / 2))
        result.x = min(1 - marginX, max(marginX, x))
        result.y = min(1 - marginY, max(marginY, y))
        return result.rounded
    }

    /// The same center and area in another shape. It can reach outside the photo until it is fitted.
    public func reshaped(to ratio: Double, in photo: CGSize) -> DevelopCrop {
        let area = width * photo.width * height * photo.height
        var result = self
        result.width = (area * ratio).squareRoot() / photo.width
        result.height = (area / ratio).squareRoot() / photo.height
        return result
    }

    /// The crop in straightened coordinates.
    public func rectangle(in photo: CGSize) -> CGRect {
        let (dx, dy) = ((x - 0.5) * photo.width, (y - 0.5) * photo.height)
        let (w, h) = (width * photo.width, height * photo.height)
        return CGRect(x: dx * cosine - dy * sine - w / 2, y: dx * sine + dy * cosine - h / 2, width: w, height: h)
    }

    /// Arithmetic can put a side a hair above the whole photo, and the service would refuse to save it.
    private var rounded: DevelopCrop {
        DevelopCrop(x: min(1, max(0, x)), y: min(1, max(0, y)), width: min(1, width), height: min(1, height), angle: angle)
    }

    private func with(_ rectangle: CGRect, in photo: CGSize) -> DevelopCrop {
        DevelopCrop(x: 0.5 + (rectangle.midX * cosine + rectangle.midY * sine) / photo.width,
                    y: 0.5 + (rectangle.midY * cosine - rectangle.midX * sine) / photo.height,
                    width: rectangle.width / photo.width, height: rectangle.height / photo.height, angle: angle).rounded
    }

    /// Moves the crop, in straightened coordinates. It slides along the edges of the photo.
    public func moved(by distance: CGSize, in photo: CGSize) -> DevelopCrop {
        with(rectangle(in: photo).offsetBy(dx: distance.width, dy: distance.height), in: photo).fitted(in: photo)
    }

    /// Drags one handle while the opposite side stays in place. A ratio keeps the crop's shape.
    public func resized(_ handle: CropHandle, by distance: CGSize, ratio: Double?, in photo: CGSize) -> DevelopCrop {
        let start = rectangle(in: photo)
        let smallest = min(max(photo.width, photo.height) * 0.05, start.width, start.height)
        let wide = start.width + distance.width * Double(handle.horizontal)
        let tall = start.height + distance.height * Double(handle.vertical)
        /// Keeps the side opposite the handle in place, or the middle when the handle does not move that side.
        func anchored(_ from: CGRect, _ size: CGSize) -> CGRect {
            func origin(_ low: Double, _ high: Double, _ length: Double, _ side: Int) -> Double {
                side > 0 ? low : side < 0 ? high - length : (low + high - length) / 2
            }
            return CGRect(x: origin(from.minX, from.maxX, size.width, handle.horizontal),
                          y: origin(from.minY, from.maxY, size.height, handle.vertical), width: size.width, height: size.height)
        }
        if let ratio {
            let wanted = handle.isCorner ? max(wide, tall * ratio) : handle.horizontal != 0 ? wide : tall * ratio
            let width = max(wanted, smallest, smallest * ratio)
            return with(limit(start, anchored(start, CGSize(width: width, height: width / ratio)), in: photo), in: photo)
        }
        // One side after the other, so a corner dragged past one edge of the photo still follows along it.
        var result = start
        if handle.horizontal != 0 {
            result = limit(result, anchored(result, CGSize(width: max(wide, smallest), height: result.height)), in: photo)
        }
        if handle.vertical != 0 {
            result = limit(result, anchored(result, CGSize(width: result.width, height: max(tall, smallest))), in: photo)
        }
        return with(result, in: photo)
    }

    /// Goes from one rectangle toward another and stops where a corner would leave the photo.
    private func limit(_ from: CGRect, _ to: CGRect, in photo: CGSize) -> CGRect {
        var share = 1.0
        func corners(_ r: CGRect) -> [CGPoint] {
            [CGPoint(x: r.minX, y: r.minY), CGPoint(x: r.maxX, y: r.minY), CGPoint(x: r.minX, y: r.maxY), CGPoint(x: r.maxX, y: r.maxY)]
                .map { CGPoint(x: $0.x * cosine + $0.y * sine, y: $0.y * cosine - $0.x * sine) }
        }
        for (a, b) in zip(corners(from), corners(to)) {
            for (start, end, edge) in [(a.x, b.x, photo.width / 2), (a.y, b.y, photo.height / 2)] {
                guard abs(end) > edge, abs(end) > abs(start) || start * end < 0 else { continue }
                share = min(share, max(0, ((end > 0 ? edge : -edge) - start) / (end - start)))
            }
        }
        func between(_ a: Double, _ b: Double) -> Double { a + (b - a) * share }
        return CGRect(x: between(from.minX, to.minX), y: between(from.minY, to.minY),
                      width: between(from.width, to.width), height: between(from.height, to.height))
    }

    /// The finished size. Rounding down keeps every pixel inside the photo.
    public func pixelSize(in photo: CGSize) -> CGSize {
        let crop = fitted(in: photo)
        return CGSize(width: max(1, (crop.width * photo.width + 0.01).rounded(.down)),
                      height: max(1, (crop.height * photo.height + 0.01).rounded(.down)))
    }

    /// Takes full-size photo pixels to finished pixels. Both start at the lower left, as in Core Image.
    func transform(in photo: CGSize) -> CGAffineTransform {
        let crop = fitted(in: photo), size = pixelSize(in: photo)
        let (centerX, centerY) = (crop.x * photo.width, crop.y * photo.height)
        guard angle != 0 else {
            // Whole pixels, so a crop that is not turned keeps the photo's own pixels.
            let left = min(photo.width - size.width, max(0, (centerX - size.width / 2).rounded()))
            let top = min(photo.height - size.height, max(0, (centerY - size.height / 2).rounded()))
            return CGAffineTransform(translationX: -left, y: -(photo.height - top - size.height))
        }
        return CGAffineTransform(translationX: -centerX, y: centerY - photo.height)
            .concatenating(CGAffineTransform(rotationAngle: -angle * .pi / 180))
            .concatenating(CGAffineTransform(translationX: size.width / 2, y: size.height / 2))
    }
}

/// Where the crop tool shows the whole, turned photo in a view. The view's origin is its top left.
public struct CropStage: Equatable, Sendable {
    public let photoSize: CGSize
    public let angle: Double
    /// View points for each photo pixel.
    public let scale: Double
    public let center: CGPoint

    public init(photoSize: CGSize, angle: Double, viewport: CGSize, inset: Double = 14) {
        self.photoSize = photoSize
        self.angle = angle
        center = CGPoint(x: viewport.width / 2, y: viewport.height / 2)
        let (c, s) = (abs(cos(angle * .pi / 180)), abs(sin(angle * .pi / 180)))
        scale = max(0.0001, min((viewport.width - inset * 2) / (photoSize.width * c + photoSize.height * s),
                                (viewport.height - inset * 2) / (photoSize.width * s + photoSize.height * c)))
    }

    /// The photo before it is turned about its center.
    public var photoFrame: CGRect {
        CGRect(x: center.x - photoSize.width * scale / 2, y: center.y - photoSize.height * scale / 2,
               width: photoSize.width * scale, height: photoSize.height * scale)
    }

    public func frame(of crop: DevelopCrop) -> CGRect {
        let r = crop.rectangle(in: photoSize)
        return CGRect(x: center.x + r.minX * scale, y: center.y + r.minY * scale, width: r.width * scale, height: r.height * scale)
    }
}
