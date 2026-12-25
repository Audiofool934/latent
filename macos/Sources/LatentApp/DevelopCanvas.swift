import AppKit
import LatentDevelop
import QuartzCore
import SwiftUI

struct DevelopCanvasView: NSViewRepresentable {
    var develop: DevelopModel
    var renderer: DevelopRenderer
    var recipe: DevelopRecipe
    var zoom: CGFloat

    func makeNSView(context: Context) -> DevelopCanvas { DevelopCanvas() }

    func updateNSView(_ view: DevelopCanvas, context: Context) {
        view.onZoomChange = { develop.zoom = $0 }
        view.onScaleChange = { develop.displayScale = $0 }
        view.onDraw = { develop.drew($0, renderer: $1) }
        view.configure(renderer: renderer, recipe: recipe, zoom: zoom)
    }
}

/// Draws the developed photo straight to the screen with Metal.
@MainActor final class DevelopCanvas: PhotoZoomCanvas {
    private var renderer: DevelopRenderer?
    private var recipe = DevelopRecipe.neutral
    private var lastFrame: DevelopFrame?
    private var fitLongEdge: CGFloat = 0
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
        guard let renderer, geometry.fittedSize.width > 0 else { return 1 }
        return max(1, renderer.info.pixelSize.width / (geometry.fittedSize.width * backingScale))
    }

    override var closeZoom: CGFloat { fullSizeZoom > 1.01 ? fullSizeZoom : 2 }

    func configure(renderer: DevelopRenderer, recipe: DevelopRecipe, zoom: CGFloat) {
        if self.renderer !== renderer {
            self.renderer = renderer
            lastFrame = nil
            start(imageSize: renderer.info.pixelSize)
        }
        self.recipe = recipe
        updateLimit()
        apply(zoom: zoom)
    }

    private func updateLimit() {
        geometry.zoomLimit = max(PhotoPreviewGeometry.maximumZoom, fullSizeZoom * 4)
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
        if fitLongEdge == 0 || !inLiveResize {
            fitLongEdge = (max(geometry.fittedSize.width, geometry.fittedSize.height) * scale).rounded()
        }
        let place = geometry.imageFrame
        let frame = DevelopFrame(recipe: recipe, photoFrame: CGRect(
            x: place.minX * scale, y: size.height - place.maxY * scale,
            width: place.width * scale, height: place.height * scale), fitLongEdge: fitLongEdge)
        let photoScale = frame.photoFrame.width / renderer.info.pixelSize.width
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
                if case .success(false) = result { self.lastFrame = nil }
                self.onDraw?(result, renderer)
            }
        }
    }
}
