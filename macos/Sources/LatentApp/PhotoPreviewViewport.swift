import AppKit
import LatentCore
import SwiftUI

/// Zoom is relative to the photo fitted in the view.
struct PhotoPreviewGeometry {
    static let maximumZoom: CGFloat = 8
    /// A photo with many pixels needs more than `maximumZoom` to reach its own full size.
    var zoomLimit = Self.maximumZoom
    private(set) var imageSize: CGSize
    private(set) var viewportSize: CGSize
    private(set) var zoom: CGFloat = 1
    private(set) var offset: CGSize = .zero

    init(imageSize: CGSize = .zero, viewportSize: CGSize = .zero) {
        self.imageSize = imageSize
        self.viewportSize = viewportSize
    }

    var fittedSize: CGSize {
        guard imageSize.width > 0, imageSize.height > 0,
              viewportSize.width > 0, viewportSize.height > 0 else { return .zero }
        let fit = min(viewportSize.width / imageSize.width, viewportSize.height / imageSize.height)
        return CGSize(width: imageSize.width * fit, height: imageSize.height * fit)
    }

    var imageFrame: CGRect {
        let size = CGSize(width: fittedSize.width * zoom, height: fittedSize.height * zoom)
        return CGRect(x: (viewportSize.width - size.width) / 2 + offset.width,
                      y: (viewportSize.height - size.height) / 2 + offset.height,
                      width: size.width, height: size.height)
    }

    mutating func resize(to size: CGSize) {
        guard size != viewportSize else { return }
        let previousFit = fittedSize
        viewportSize = size
        let nextFit = fittedSize
        if previousFit.width > 0, previousFit.height > 0 {
            offset.width *= nextFit.width / previousFit.width
            offset.height *= nextFit.height / previousFit.height
        }
        pan(to: offset)
    }

    /// A sharper picture of the same photo can have a slightly different shape. The spot in view stays.
    mutating func replace(imageSize size: CGSize) {
        guard size != imageSize else { return }
        let kept = focus
        imageSize = size
        focus = kept
    }

    mutating func setZoom(_ requested: CGFloat, anchor: CGPoint? = nil) {
        guard requested.isFinite else { return }
        let next = min(zoomLimit, max(1, requested))
        let center = CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2)
        let point = anchor ?? center
        let ratio = next / zoom
        let nextOffset = CGSize(width: (point.x - center.x) * (1 - ratio) + offset.width * ratio,
                                height: (point.y - center.y) * (1 - ratio) + offset.height * ratio)
        zoom = next
        pan(to: nextOffset)
    }

    /// The spot in the photo at the center of the view, in unit coordinates.
    var focus: CGPoint {
        get {
            let frame = imageFrame
            guard frame.width > 0, frame.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
            return CGPoint(x: (viewportSize.width / 2 - frame.minX) / frame.width,
                           y: (viewportSize.height / 2 - frame.minY) / frame.height)
        }
        set {
            pan(to: CGSize(width: (0.5 - newValue.x) * fittedSize.width * zoom,
                           height: (0.5 - newValue.y) * fittedSize.height * zoom))
        }
    }

    mutating func pan(to requested: CGSize) {
        let limitX = max(0, (fittedSize.width * zoom - viewportSize.width) / 2)
        let limitY = max(0, (fittedSize.height * zoom - viewportSize.height) / 2)
        offset = CGSize(width: min(limitX, max(-limitX, requested.width)),
                        height: min(limitY, max(-limitY, requested.height)))
    }
}

struct PhotoPreviewViewport: NSViewRepresentable {
    var image: CGImage?
    var picture: FullPicture?
    var photoID: Int
    /// Relative to the fitted photo.
    @Binding var zoom: CGFloat
    /// The zoom that a double-click opens, which is 100%.
    var closeZoom: CGFloat = 2
    /// Kept between photos, so a series can be compared at the same spot.
    @Binding var focus: CGPoint
    var step: (Int) -> Void = { _ in }
    var close: () -> Void = {}
    var menu: () -> NSMenu? = { nil }

    func makeNSView(context: Context) -> PhotoPreviewCanvas { PhotoPreviewCanvas() }

    func updateNSView(_ view: PhotoPreviewCanvas, context: Context) {
        view.closeZoom = closeZoom
        view.configure(image: image, picture: picture, photoID: photoID, zoom: zoom, focus: focus)
        view.onZoomChange = { zoom = $0 }
        view.onFocusChange = { focus = $0 }
        view.onStep = step
        view.onClose = close
        view.makeMenu = menu
    }
}

/// Turns one two-finger swipe into one step, however far the fingers move.
struct PhotoSwipe {
    private var travel = CGSize.zero
    private var finished = true

    mutating func step(for event: NSEvent) -> Int? {
        guard event.type == .scrollWheel else { return nil }
        return step(phase: event.phase, x: event.scrollingDeltaX, y: event.scrollingDeltaY)
    }

    /// Momentum and mouse wheels have no phase, so they never page.
    mutating func step(phase: NSEvent.Phase, x: CGFloat, y: CGFloat) -> Int? {
        if phase == .began { travel = .zero; finished = false }
        guard !finished, phase == .began || phase == .changed else {
            finished = true
            return nil
        }
        travel.width += x
        travel.height += y
        guard abs(travel.width) >= 60, abs(travel.width) > 2 * abs(travel.height) else { return nil }
        finished = true
        return travel.width < 0 ? 1 : -1
    }
}

/// Pinch, scroll, drag, and double-click for a photo. Window-scoped gallery keys still use GalleryKeyboard.
@MainActor class PhotoZoomCanvas: NSView {
    var geometry = PhotoPreviewGeometry()
    private var dragOrigin: (point: CGPoint, offset: CGSize)?
    private var isDragging = false
    private var swipe = PhotoSwipe()
    private var pinch: CGFloat = 1
    var onZoomChange: ((CGFloat) -> Void)?
    var onFocusChange: ((CGPoint) -> Void)?
    /// Moves to the previous or next photo.
    var onStep: ((Int) -> Void)?
    /// Leaves the photo after a pinch that makes it smaller than the view.
    var onClose: (() -> Void)?
    var makeMenu: (() -> NSMenu?)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        toolTip = "Pinch or Option-scroll to zoom. Drag or scroll to pan. Double-click to zoom or fit. Swipe sideways with two fingers for another photo."
        setAccessibilityHelp(toolTip)
    }

    required init?(coder: NSCoder) { nil }

    /// The zoom that a double-click opens.
    var closeZoom: CGFloat = 2 {
        didSet { geometry.zoomLimit = PreviewZoom.limit(actual: closeZoom) }
    }

    /// Draws the photo again after its position changes.
    func redraw() { needsDisplay = true }

    func start(imageSize: CGSize) {
        dragOrigin = nil
        isDragging = false
        geometry = PhotoPreviewGeometry(imageSize: imageSize, viewportSize: bounds.size)
        geometry.zoomLimit = PreviewZoom.limit(actual: closeZoom)
    }

    /// Applies a zoom chosen outside the canvas.
    func apply(zoom: CGFloat) {
        geometry.resize(to: bounds.size)
        if geometry.zoom != zoom {
            dragOrigin = nil
            geometry.setZoom(zoom)
        }
        updatePresentation()
    }

    override func layout() {
        super.layout()
        geometry.resize(to: bounds.size)
        redraw()
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: geometry.zoom > 1 ? .openHand : .zoomIn)
    }

    func updatePresentation() {
        redraw()
        window?.invalidateCursorRects(for: self)
        setAccessibilityValue(geometry.zoom == 1 ? "Fit to window" : String(format: "%.1f times fit", geometry.zoom))
    }

    func setZoom(_ zoom: CGFloat, anchor: CGPoint? = nil) {
        dragOrigin = nil
        isDragging = false
        geometry.resize(to: bounds.size)
        geometry.setZoom(zoom, anchor: anchor)
        updatePresentation()
        onZoomChange?(geometry.zoom)
        reportFocus()
    }

    /// Fit has no spot of its own. The last one stays, so that zooming in again goes back to it.
    private func reportFocus() {
        if geometry.zoom > 1 { onFocusChange?(geometry.focus) }
    }

    private func toggleZoom(at point: CGPoint) {
        setZoom(geometry.zoom > 1 ? 1 : closeZoom, anchor: point)
    }

    override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() ?? super.menu(for: event) }

    override func magnify(with event: NSEvent) {
        // Pinching in at Fit has nothing left to shrink, so it goes back like in Photos.
        if geometry.zoom == 1, event.magnification <= 0, let onClose {
            if event.type == .magnify, event.phase == .began { pinch = 1 }
            pinch *= 1 + event.magnification
            if pinch < 0.8 { pinch = 1; onClose() }
            return
        }
        pinch = 1
        setZoom(geometry.zoom * (1 + event.magnification), anchor: convert(event.locationInWindow, from: nil))
    }

    override func smartMagnify(with event: NSEvent) {
        toggleZoom(at: convert(event.locationInWindow, from: nil))
    }

    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.option) {
            setZoom(geometry.zoom * exp(event.scrollingDeltaY * 0.01),
                    anchor: convert(event.locationInWindow, from: nil))
        } else if geometry.zoom > 1 {
            let multiplier: CGFloat = event.hasPreciseScrollingDeltas ? 1 : 10
            geometry.pan(to: CGSize(width: geometry.offset.width + event.scrollingDeltaX * multiplier,
                                    height: geometry.offset.height + event.scrollingDeltaY * multiplier))
            redraw()
            reportFocus()
        } else if let step = swipe.step(for: event) { onStep?(step) }
        // Never forward a preview scroll into the retained gallery underneath it.
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2 {
            toggleZoom(at: point)
        } else if geometry.zoom > 1 {
            dragOrigin = (point, geometry.offset)
            isDragging = false
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let origin = dragOrigin else { return }
        let point = convert(event.locationInWindow, from: nil)
        let delta = CGSize(width: point.x - origin.point.x, height: point.y - origin.point.y)
        guard isDragging || hypot(delta.width, delta.height) >= 4 else { return }
        isDragging = true
        NSCursor.closedHand.set()
        geometry.pan(to: CGSize(width: origin.offset.width + delta.width,
                                height: origin.offset.height + delta.height))
        redraw()
        reportFocus()
    }

    override func mouseUp(with event: NSEvent) {
        dragOrigin = nil
        isDragging = false
        updatePresentation()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            dragOrigin = nil
            isDragging = false
        }
    }
}

@MainActor final class PhotoPreviewCanvas: PhotoZoomCanvas {
    private(set) var photoID: Int?
    private var image: CGImage?
    private var picture: FullPicture?
    private var keptFocus: CGPoint?
    /// The graphics processor scales the photo. Drawing it on the main thread took longer than a frame,
    /// for each new photo and for every step of a pan or zoom.
    private let photoLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layerContentsRedrawPolicy = .never
        photoLayer.contentsGravity = .resize
        photoLayer.minificationFilter = .trilinear
        layer?.addSublayer(photoLayer)
        setAccessibilityLabel("Photo preview")
        setAccessibilityIdentifier("photo-preview-canvas")
    }

    required init?(coder: NSCoder) { nil }

    var showsFullResolution: Bool { picture != nil }

    /// The pixels that the layer shows now.
    var shownPixels: CGSize? {
        guard let contents = photoLayer.contents as CFTypeRef? else { return nil }
        if CFGetTypeID(contents) == CGImage.typeID {
            let image = contents as! CGImage
            return CGSize(width: image.width, height: image.height)
        }
        return (contents as? IOSurface).map { CGSize(width: $0.width, height: $0.height) }
    }

    /// Shows the full resolution when it is there, and the preview until then.
    func configure(image: CGImage?, picture: FullPicture? = nil, photoID: Int, zoom: CGFloat,
                   focus: CGPoint = CGPoint(x: 0.5, y: 0.5)) {
        guard let size = picture?.pixelSize ?? image.map({ CGSize(width: $0.width, height: $0.height) }) else { return }
        self.image = image
        self.picture = picture
        let isNewPhoto = self.photoID != photoID
        // Zooming in without a pointer goes to the spot that was last in view.
        let zoomsIn = zoom > 1 && geometry.zoom == 1
        if isNewPhoto {
            self.photoID = photoID
            start(imageSize: size)
        } else { geometry.replace(imageSize: size) }
        apply(zoom: zoom)
        if isNewPhoto || zoomsIn, zoom > 1 {
            if geometry.viewportSize.width == 0 { keptFocus = focus }
            geometry.focus = focus
            redraw()
        }
    }

    override func layout() {
        super.layout()
        // A new canvas gets its size after its photo.
        if let keptFocus, geometry.viewportSize.width > 0 {
            geometry.focus = keptFocus
            self.keptFocus = nil
            redraw()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        redraw()
    }

    override func redraw() {
        let scale = window?.backingScaleFactor ?? 1
        var frame = geometry.imageFrame
        // Between two pixels of the screen, a photo at 100% would be soft everywhere.
        frame = CGRect(x: (frame.minX * scale).rounded() / scale, y: (frame.minY * scale).rounded() / scale,
                       width: (frame.width * scale).rounded() / scale, height: (frame.height * scale).rounded() / scale)
        let contents: AnyObject? = picture?.surface(covering: frame.width * scale) ?? image
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if photoLayer.contents as AnyObject? !== contents { photoLayer.contents = contents }
        photoLayer.frame = frame
        CATransaction.commit()
    }
}
