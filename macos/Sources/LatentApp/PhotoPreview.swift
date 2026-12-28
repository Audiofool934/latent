import AppKit
import LatentCore
import SwiftUI

struct PhotoPreview: View {
    @Bindable var model: LibraryModel
    @State private var loader = PreviewLoader()
    @State private var attempt = 0

    private struct Request: Equatable { var photoID: Int?; var attempt: Int }

    func canMove(by offset: Int) -> Bool { model.canMovePreview(by: offset) }
    func move(by offset: Int) { model.movePreview(by: offset) }

    var body: some View {
        ZStack {
            Color(nsColor: GalleryAppearance.canvas)
            if let image = loader.image, let photoID = loader.photoID, model.previewPhoto != nil {
                PhotoPreviewViewport(image: image, photoID: photoID, zoom: $loader.zoom)
                    .padding(.horizontal, 24).padding(.top, 12).padding(.bottom, 28)
            } else if let errorMessage = loader.errorMessage {
                ContentUnavailableView("Preview unavailable", systemImage: "photo", description: Text(errorMessage))
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottomLeading) {
            VStack(spacing: 8) {
                if let error = model.previewPagingError {
                    HStack {
                        Text(error).font(.callout).foregroundStyle(.orange)
                        Button("Retry next photo") { move(by: 1) }
                    }
                    .padding(12).glassEffect(.regular)
                }
                if let image = loader.image, let photo = model.previewPhoto, loader.photoID == photo.id {
                    HStack {
                        Text("\(image.width) × \(image.height) · \(loader.isLarge ? "Cached preview" : "Contact preview")")
                            .font(.caption).foregroundStyle(.secondary)
                        sharpening
                        Spacer(minLength: 12)
                        zoomControls
                    }
                }
            }
            .padding(.horizontal, 24).padding(.bottom, 10)
        }
        .accessibilityIdentifier("inline-photo-preview")
        .task(id: Request(photoID: model.previewPhoto?.id, attempt: attempt)) {
            await loader.load(model.previewPhoto, neighbors: neighbors, client: model.client,
                              dataID: model.service.identity?.dataId, fetchesOriginals: model.fetchesViewedOriginals)
        }
    }

    /// The photos that paging reaches next, the likeliest first.
    private var neighbors: [Photo] {
        guard let id = model.previewPhoto?.id, let index = model.photos.firstIndex(where: { $0.id == id }) else { return [] }
        return [1, 2, -1].map { index + $0 }.filter(model.photos.indices.contains).map { model.photos[$0] }
    }

    @ViewBuilder private var sharpening: some View {
        switch loader.sharpening {
        case .idle: EmptyView()
        case .loading:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Loading a sharper preview…").font(.caption).foregroundStyle(.secondary)
            }.accessibilityElement(children: .combine).accessibilityIdentifier("sharper-preview-loading")
        case .failed(let message):
            HStack(spacing: 6) {
                Label("No sharper preview", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).help(message)
                Button("Try again") { attempt += 1 }.buttonStyle(.borderless).controlSize(.small)
            }.accessibilityIdentifier("sharper-preview-failed")
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            Button { loader.zoom = max(1, loader.zoom / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                .disabled(loader.zoom <= 1).accessibilityLabel("Zoom out")
                .help("Zoom out")
            Text(loader.zoom == 1 ? "Fit" : String(format: "%.1f×", loader.zoom))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 32)
                .accessibilityLabel("Zoom relative to fit")
            Button { loader.zoom = min(PhotoPreviewGeometry.maximumZoom, loader.zoom * 1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                .disabled(loader.zoom >= PhotoPreviewGeometry.maximumZoom).accessibilityLabel("Zoom in")
                .help("Zoom in. Pinch or Option-scroll over the photo to zoom around the pointer.")
            Button("Fit") { loader.zoom = 1 }
                .disabled(loader.zoom <= 1).accessibilityLabel("Fit photo to window")
                .help("Fit the whole photo in the preview")
        }
        .buttonStyle(.borderless).controlSize(.small)
        .accessibilityIdentifier("photo-preview-zoom-controls")
    }
}
