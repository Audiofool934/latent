import AppKit
import LatentDevelop
import QuartzCore
import SwiftUI

struct DevelopCanvasView: NSViewRepresentable {
    var develop: DevelopModel
    /// Nil leaves the last photo on screen until the next one is ready.
    var renderer: DevelopRenderer?
    var recipe: DevelopRecipe
    var zoom: CGFloat
    var isCropping: Bool
    var step: (Int) -> Void = { _ in }
    var close: () -> Void = {}
    var menu: () -> NSMenu? = { nil }

    func makeNSView(context: Context) -> DevelopCanvas { DevelopCanvas() }

    func updateNSView(_ view: DevelopCanvas, context: Context) {
        view.onZoomChange = { develop.zoom = $0 }
        view.onScaleChange = { develop.displayScale = $0 }
        view.onDraw = { develop.drew($0, renderer: $1) }
        // The crop tool has its own drags, and leaving it must be a choice.
        view.onStep = isCropping ? nil : step
        view.onClose = isCropping ? nil : close
        view.makeMenu = isCropping ? nil : menu
        guard let renderer else { return }
        view.configure(renderer: renderer, recipe: recipe, zoom: zoom, isCropping: isCropping)
    }
}

/// Draws the developed photo straight to the screen with Metal.
@MainActor final class DevelopCanvas: PhotoZoomCanvas {
    private var renderer: DevelopRenderer?
    private var recipe = DevelopRecipe.neutral
    private var isCropping = false
    private(set) var lastFrame: DevelopFrame?
    private var fitLongEdge: CGFloat = 0
    private var cropScale: CGFloat = 0
    private var reportedScale: CGFloat = 0
    var onScaleChange: ((CGFloat) -> Void)?
    var onDraw: ((Result<Bool, any Error>, DevelopRenderer) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layerContentsRedrawPolicy = .never
        setAccessibilityLabel("Developed photo")
        setAccessibilityIdentifier("develop-canvas")
    }

    required init?(coder: NSCoder) { nil }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = DevelopRenderer.device
        layer.pixelFormat = DevelopRenderer.pixelFormat
        layer.colorspace = DevelopRenderer.displaySpace
        layer.framebufferOnly = false
        layer.isOpaque = false
        return layer
    }

    private var backingScale: CGFloat { window?.backingScaleFactor ?? 2 }

    /// The zoom at which one photo pixel covers one screen pixel.
    var fullSizeZoom: CGFloat {
        guard geometry.fittedSize.width > 0 else { return 1 }
        return max(1, geometry.imageSize.width / (geometry.fittedSize.width * backingScale))
    }

    override var closeZoom: CGFloat { fullSizeZoom > 1.01 ? fullSizeZoom : 2 }

    func configure(renderer: DevelopRenderer, recipe: DevelopRecipe, zoom: CGFloat, isCropping: Bool = false) {
        var zoom = zoom
        let size = isCropping ? renderer.info.pixelSize : recipe.pixelSize(of: renderer.info.pixelSize)
        if self.renderer !== renderer {
            self.renderer = renderer
            lastFrame = nil
            start(imageSize: size)
        } else if geometry.imageSize != size {
            // Undo can change the crop in a 1:1 view, and the photo then needs another zoom to stay 1:1.
            let wasFullSize = geometry.zoom > 1 && abs(geometry.zoom - fullSizeZoom) < 0.001 && zoom == geometry.zoom
            start(imageSize: size)
            if wasFullSize {
                zoom = fullSizeZoom
                Task { [onZoomChange, zoom] in onZoomChange?(zoom) }
            }
        }
        self.recipe = recipe
        self.isCropping = isCropping
        updateLimit()
        apply(zoom: zoom)
    }

    private func updateLimit() {
        // The crop tool always shows the whole photo.
        geometry.zoomLimit = isCropping ? 1 : max(PhotoPreviewGeometry.maximumZoom, fullSizeZoom * 4)
    }

    override func layout() {
        let wasFullSize = geometry.zoom > 1 && abs(geometry.zoom - fullSizeZoom) < 0.001
        super.layout()
        updateLimit()
        // A 1:1 view stays 1:1 when the window changes size.
        if wasFullSize, geometry.zoom != fullSizeZoom { setZoom(fullSizeZoom) }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateLimit()
        redraw()
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        redraw()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        redraw()
    }

    override func redraw() {
        guard let renderer, window != nil, let layer = layer as? CAMetalLayer,
              bounds.width >= 1, bounds.height >= 1 else { return }
        let scale = backingScale
        let size = CGSize(width: (bounds.width * scale).rounded(), height: (bounds.height * scale).rounded())
        if layer.contentsScale != scale { layer.contentsScale = scale }
        if layer.drawableSize != size { layer.drawableSize = size; lastFrame = nil }
        // Decoding at a new size is slow, so a live resize scales the size it already has.
        let photo = renderer.info.pixelSize
        if fitLongEdge == 0 || !inLiveResize {
            let fit = DevelopFit(recipe, photo: photo, canvas: CGSize(width: bounds.width * scale, height: bounds.height * scale))
            (fitLongEdge, cropScale) = (fit.longEdge, fit.cropScale)
        }
        let place = isCropping
            ? CropStage(photoSize: photo, angle: recipe.crop?.angle ?? 0, viewport: bounds.size).photoFrame
            : geometry.imageFrame
        // Before the first layout there is no place for the photo. An empty frame must not count as
        // drawn, because the camera's picture leaves the screen after the first frame.
        guard !place.isEmpty else { return }
        let frame = DevelopFrame(recipe: recipe, photoFrame: CGRect(
            x: place.minX * scale, y: size.height - place.maxY * scale,
            width: place.width * scale, height: place.height * scale), fitLongEdge: fitLongEdge, cropScale: isCropping ? 0 : cropScale,
            showsWholePhoto: isCropping)
        let photoScale = frame.photoFrame.width / geometry.imageSize.width
        if abs(photoScale - reportedScale) > 0.0001 {
            reportedScale = photoScale
            // SwiftUI state cannot change while SwiftUI is updating this view.
            Task { [onScaleChange] in onScaleChange?(photoScale) }
        }
        guard frame != lastFrame else { return }
        lastFrame = frame
        renderer.draw(frame, on: layer) { [weak self] result in
            Task { @MainActor in
                guard let self else { return }
                if case .success(false) = result, self.lastFrame == frame { self.lastFrame = nil }
                self.onDraw?(result, renderer)
            }
        }
    }
}
