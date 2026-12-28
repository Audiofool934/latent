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
                PhotoPreviewViewport(image: image, photoID: photoID, zoom: $model.previewZoom,
                                     focus: Binding(get: { model.previewFocus }, set: { model.previewFocus = $0 }),
                                     step: { model.stepPhoto(by: $0) }, close: { model.previewPhoto = nil },
                                     menu: { PhotoMenu.make(for: model) })
                    .padding(.horizontal, LatentStyle.margin).padding(.top, 4).padding(.bottom, 32)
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
                        Text(error).font(.callout).foregroundStyle(LatentStyle.warning)
                        Button("Retry next photo") { move(by: 1) }
                    }
                    .padding(12).glassEffect(.regular, in: RoundedRectangle(cornerRadius: LatentStyle.cardRadius))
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
            await loader.load(model.previewPhoto, neighbors: model.previewNeighbours, client: model.client,
                              dataID: model.service.identity?.dataId, fetchesOriginals: model.fetchesViewedOriginals)
        }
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
                    .font(.caption).foregroundStyle(LatentStyle.warning).help(message)
                Button("Try again") { attempt += 1 }.buttonStyle(.borderless).controlSize(.small)
            }.accessibilityIdentifier("sharper-preview-failed")
        }
    }

    private var zoom: CGFloat { model.previewZoom }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            Button { model.zoomOut() } label: { Image(systemName: "minus.magnifyingglass") }
                .disabled(zoom <= 1).accessibilityLabel("Zoom out")
                .help("Zoom out (⌘-)")
            Button { model.zoomToFit() } label: {
                Text(zoom == 1 ? "Fit" : String(format: "%.1f×", zoom)).font(.caption.monospacedDigit()).frame(width: 32)
            }
            .disabled(zoom <= 1).help("Fit the whole photo in the preview (Z)")
            .accessibilityLabel("Fit photo to window").accessibilityValue(zoom == 1 ? "Fit" : String(format: "%.1f times", zoom))
            Button { model.zoomIn() } label: { Image(systemName: "plus.magnifyingglass") }
                .disabled(zoom >= PhotoPreviewGeometry.maximumZoom).accessibilityLabel("Zoom in")
                .help("Zoom in. Pinch or Option-scroll over the photo to zoom around the pointer.")
        }
        .buttonStyle(.borderless).controlSize(.small).foregroundStyle(.secondary).tint(.secondary)
        .accessibilityIdentifier("photo-preview-zoom-controls")
    }
}
