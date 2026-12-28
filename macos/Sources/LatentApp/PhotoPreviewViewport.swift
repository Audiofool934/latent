import AppKit
import SwiftUI

/// Zoom is relative to the photo fitted in the view.
struct PhotoPreviewGeometry {
    static let maximumZoom: CGFloat = 8
    /// The develop view raises this so that every photo can reach its own full size.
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
    var image: CGImage
    var photoID: Int
    @Binding var zoom: CGFloat
    /// Kept between photos, so a series can be compared at the same spot.
    @Binding var focus: CGPoint
    var step: (Int) -> Void = { _ in }
    var close: () -> Void = {}
    var menu: () -> NSMenu? = { nil }

    func makeNSView(context: Context) -> PhotoPreviewCanvas { PhotoPreviewCanvas() }

    func updateNSView(_ view: PhotoPreviewCanvas, context: Context) {
        view.configure(image: image, photoID: photoID, zoom: zoom, focus: focus)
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
    var closeZoom: CGFloat { 2 }

    /// Draws the photo again after its position changes.
    func redraw() { needsDisplay = true }

    func start(imageSize: CGSize) {
        dragOrigin = nil
        isDragging = false
        geometry = PhotoPreviewGeometry(imageSize: imageSize, viewportSize: bounds.size)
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
        onFocusChange?(geometry.focus)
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
            onFocusChange?(geometry.focus)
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
        onFocusChange?(geometry.focus)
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
    private var photoID: Int?
    private var sourceImage: CGImage?
    private var keptFocus: CGPoint?
    /// The graphics processor scales the photo. Drawing it on the main thread took longer than a frame,
    /// for each new photo and for every step of a pan or zoom.
    private let picture = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layerContentsRedrawPolicy = .never
        picture.contentsGravity = .resize
        picture.minificationFilter = .trilinear
        layer?.addSublayer(picture)
        setAccessibilityLabel("Photo preview")
        setAccessibilityIdentifier("photo-preview-canvas")
    }

    required init?(coder: NSCoder) { nil }

    func configure(image: CGImage, photoID: Int, zoom: CGFloat, focus: CGPoint = CGPoint(x: 0.5, y: 0.5)) {
        let isNewPhoto = self.photoID != photoID
        if self.photoID != photoID {
            self.photoID = photoID
            start(imageSize: CGSize(width: image.width, height: image.height))
        }
        if sourceImage !== image {
            sourceImage = image
            withoutAnimation { picture.contents = image }
        }
        apply(zoom: zoom)
        if isNewPhoto, zoom > 1 {
            keptFocus = focus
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

    override func redraw() {
        withoutAnimation { picture.frame = geometry.imageFrame }
    }

    private func withoutAnimation(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }
}
