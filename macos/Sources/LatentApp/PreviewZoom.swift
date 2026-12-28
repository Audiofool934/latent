import CoreGraphics
import LatentCore

/// How close the preview looks at a photo. It stays the same while paging.
enum PreviewZoom: Equatable {
    /// The whole photo.
    case fit
    /// One pixel of the photo for each pixel of the screen, whatever the size of the photo.
    case actual
    /// Relative to the fitted photo.
    case custom(CGFloat)

    /// The zoom that shows a small photo close up when 100% would not be larger than Fit.
    static let smallPhoto: CGFloat = 2

    /// The zoom relative to the fitted photo. `actual` is the zoom that shows 100%.
    func factor(actual: CGFloat) -> CGFloat {
        switch self {
        case .fit: 1
        case .actual: actual > 1.05 ? actual : Self.smallPhoto
        case .custom(let factor): factor
        }
    }

    static func limit(actual: CGFloat) -> CGFloat { max(PhotoPreviewGeometry.maximumZoom, actual * 4) }

    /// The zoom for a factor that a gesture or a key gave.
    init(factor: CGFloat, actual: CGFloat) {
        if factor <= 1.001 { self = .fit }
        else if abs(factor / Self.actual.factor(actual: actual) - 1) < 0.001 { self = .actual }
        else { self = .custom(min(Self.limit(actual: actual), factor)) }
    }

    /// One step in or out. A step never jumps over 100%, where focus is judged.
    func stepped(by step: CGFloat, actual: CGFloat) -> PreviewZoom {
        let now = factor(actual: actual), next = now * step, close = Self.actual.factor(actual: actual)
        if (now < close / 1.001 && next > close) || (now > close * 1.001 && next < close) { return .actual }
        return PreviewZoom(factor: next, actual: actual)
    }
}

extension LibraryModel {
    var previewFactor: CGFloat { previewZoom.factor(actual: previewActualFactor) }

    func setPreviewFactor(_ factor: CGFloat) { previewZoom = PreviewZoom(factor: factor, actual: previewActualFactor) }

    // The same keys and menu items change the photo when one is open, and the thumbnails otherwise.
    func zoomIn() { zoom(by: 1.5, thumbnails: 30) }
    func zoomOut() { zoom(by: 1 / 1.5, thumbnails: -30) }

    private func zoom(by step: CGFloat, thumbnails: Double) {
        if previewPhoto != nil {
            previewZoom = previewZoom.stepped(by: step, actual: previewActualFactor)
        } else if !showingSequences { resizeThumbnails(by: thumbnails) }
    }

    func zoomToFit() { previewZoom = .fit }

    /// Fit, or 100% to judge focus.
    func toggleCloseUp() { previewZoom = previewZoom == .fit ? .actual : .fit }
}
