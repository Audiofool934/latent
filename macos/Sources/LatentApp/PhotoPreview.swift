import AppKit
import LatentCore
import SwiftUI

struct PhotoPreview: View {
    @Bindable var model: LibraryModel
    @Environment(\.displayScale) private var displayScale
    @State private var loader: PreviewLoader
    @State private var attempt = 0
    @State private var viewport = CGSize.zero

    init(model: LibraryModel) {
        self.model = model
        _loader = State(initialValue: PreviewLoader(store: model.fullPictures))
    }

    private struct Request: Equatable { var photoID: Int?; var attempt: Int; var full: PreviewLoader.FullRequest? }

    func canMove(by offset: Int) -> Bool { model.canMovePreview(by: offset) }
    func move(by offset: Int) { model.movePreview(by: offset) }

    /// The photo's own size, or what it will be when the full resolution arrives.
    private var fullSize: CGSize? {
        if let picture = loader.picture { return picture.pixelSize }
        guard let photo = model.previewPhoto, loader.photoID == photo.id, let shown = loader.shownSize else { return nil }
        return model.fullPictures.expectedSize(of: photo, shownAs: shown)
    }

    /// The zoom at which one pixel of the photo covers one pixel of the screen.
    private var actualFactor: CGFloat? {
        guard let fullSize, let shown = loader.shownSize else { return nil }
        let fitted = PhotoPreviewGeometry(imageSize: shown, viewportSize: viewport).fittedSize
        return fitted.width > 0 ? fullSize.width / (fitted.width * displayScale) : nil
    }

    private var factor: CGFloat { model.previewZoom.factor(actual: actualFactor ?? PreviewZoom.smallPhoto) }

    var body: some View {
        ZStack {
            Color(nsColor: GalleryAppearance.canvas)
            // It measures the space for the photo also while there is no photo in it.
            Color.clear.onGeometryChange(for: CGSize.self) { $0.size } action: { viewport = $0 }
                .overlay { if let photoID = loader.photoID, model.previewPhoto != nil { photo(photoID) } }
                .padding(.horizontal, LatentStyle.margin).padding(.top, 4).padding(.bottom, 32)
            if loader.photoID == nil {
                if let errorMessage = loader.errorMessage {
                    ContentUnavailableView("Preview unavailable", systemImage: "photo", description: Text(errorMessage))
                } else {
                    ProgressView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottomLeading) {
            VStack(spacing: 8) {
                if let error = model.previewPagingError {
                    HStack {
                        Text(error).font(.callout).foregroundStyle(LatentStyle.warning)
                        Button("Retry next photo") { move(by: 1) }
                    }
                    .padding(12).glassEffect(.regular, in: RoundedRectangle(cornerRadius: LatentStyle.cardRadius))
                }
                if let size = loader.shownSize, let photo = model.previewPhoto, loader.photoID == photo.id {
                    HStack {
                        Text("\(Int(size.width)) × \(Int(size.height)) · \(loader.picture == nil ? "Preview" : "Full resolution")")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            .accessibilityIdentifier("preview-resolution")
                        progress
                        Spacer(minLength: 12)
                        zoomControls
                    }
                }
            }
            .padding(.horizontal, 24).padding(.bottom, 10)
        }
        .accessibilityIdentifier("inline-photo-preview")
        .task(id: Request(photoID: model.previewPhoto?.id, attempt: attempt)) {
            await loader.load(model.previewPhoto, neighbors: model.previewNeighbours, client: model.client,
                              dataID: model.service.identity?.dataId)
        }
        .task(id: Request(photoID: model.previewPhoto?.id, attempt: attempt, full: fullRequest)) {
            await loader.loadFull(model.previewPhoto, neighbors: model.previewNeighbours, client: model.client,
                                  dataID: model.service.identity?.dataId, request: fullRequest)
        }
        .onChange(of: actualFactor, initial: true) { _, factor in
            model.previewActualFactor = factor ?? PreviewZoom.smallPhoto
        }
        .onDisappear { model.fullPictures.close() }
    }

    private var fullRequest: PreviewLoader.FullRequest {
        .init(view: CGSize(width: (viewport.width * displayScale).rounded(), height: (viewport.height * displayScale).rounded()),
              isUrgent: model.previewZoom != .fit, isAutomatic: model.fetchesViewedOriginals)
    }

    private func photo(_ photoID: Int) -> some View {
        PhotoPreviewViewport(image: loader.image, picture: loader.picture, photoID: photoID,
                             zoom: Binding(get: { factor }, set: { model.setPreviewFactor($0) }),
                             closeZoom: PreviewZoom.actual.factor(actual: actualFactor ?? PreviewZoom.smallPhoto),
                             focus: Binding(get: { model.previewFocus }, set: { model.previewFocus = $0 }),
                             step: { model.stepPhoto(by: $0) }, close: { model.previewPhoto = nil },
                             menu: { PhotoMenu.make(for: model) })
    }

    /// One line at a time: what is on its way, or what went wrong.
    @ViewBuilder private var progress: some View {
        switch (loader.full, loader.sharpening) {
        case (.downloading(let done, let total, let retrying), _):
            busy(retrying ? "Connection lost, trying again…"
                 : done == 0 ? "Waiting for full resolution · \(PhotoFormatting.bytes(total))"
                 : "Downloading full resolution · \(PhotoFormatting.bytes(done)) of \(PhotoFormatting.bytes(total))",
                 identifier: "full-resolution-loading")
        case (.failed(let message), _) where model.previewZoom != .fit:
            problem("No full resolution", message, identifier: "full-resolution-failed")
        case (.ready, _): EmptyView()
        case (_, .loading): busy("Loading a sharper preview…", identifier: "sharper-preview-loading")
        case (_, .failed(let message)): problem("No sharper preview", message, identifier: "sharper-preview-failed")
        case (.decoding, _) where model.previewZoom != .fit:
            busy("Opening full resolution…", identifier: "full-resolution-loading")
        case (.waiting(let bytes), _) where !model.fetchesViewedOriginals:
            Text("Z downloads full resolution, \(PhotoFormatting.bytes(bytes))").font(.caption).foregroundStyle(.secondary)
        default: EmptyView()
        }
    }

    private func busy(_ text: String, identifier: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text(text).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
        }.accessibilityElement(children: .combine).accessibilityIdentifier(identifier)
    }

    private func problem(_ text: String, _ message: String, identifier: String) -> some View {
        HStack(spacing: 6) {
            Label(text, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(LatentStyle.warning).help(message)
            Button("Try again") { attempt += 1 }.buttonStyle(.borderless).controlSize(.small)
        }.accessibilityIdentifier(identifier)
    }

    private var zoomLabel: String {
        if model.previewZoom == .fit { return "Fit" }
        guard let actualFactor else { return String(format: "%.1f×", factor) }
        return "\(Int((factor / actualFactor * 100).rounded()))%"
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            Button { model.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .disabled(model.previewZoom == .fit).accessibilityLabel("Zoom out")
                .help("Zoom out (⌘-)")
            Button { model.toggleCloseUp() } label: {
                Text(zoomLabel).font(.caption.monospacedDigit()).frame(width: 40)
            }
            .help("Switch between the whole photo and 100% (Z, or double-click the photo)")
            .accessibilityLabel("Zoom").accessibilityValue(zoomLabel)
            Button { model.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .disabled(factor >= PreviewZoom.limit(actual: actualFactor ?? 1)).accessibilityLabel("Zoom in")
                .help("Zoom in. Pinch or Option-scroll over the photo to zoom around the pointer.")
        }
        .buttonStyle(.borderless).controlSize(.small).foregroundStyle(.secondary).tint(.secondary)
        .accessibilityIdentifier("photo-preview-zoom-controls")
    }
}
