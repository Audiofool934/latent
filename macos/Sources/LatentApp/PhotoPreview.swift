import AppKit
import LatentCore
import SwiftUI

struct PhotoPreview: View {
    @Bindable var model: LibraryModel
    @State private var image: CGImage?
    @State private var imagePhotoID: Int?
    @State private var errorMessage: String?
    @State private var zoom: CGFloat = 1

    func canMove(by offset: Int) -> Bool { model.canMovePreview(by: offset) }
    func move(by offset: Int) { model.movePreview(by: offset) }

    var body: some View {
        ZStack {
            Color(nsColor: GalleryAppearance.canvas)
            if let image, let photo = model.previewPhoto, imagePhotoID == photo.id {
                PhotoPreviewViewport(image: image, photoID: photo.id, zoom: $zoom)
                    .padding(.horizontal, LatentStyle.margin).padding(.top, 4).padding(.bottom, 32)
            } else if let errorMessage {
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
                if let image, let photo = model.previewPhoto, imagePhotoID == photo.id {
                    HStack {
                        Text("\(image.width) × \(image.height) · \(photo.previewAvailable ? "Cached preview" : "Contact preview")")
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer(minLength: 12)
                        zoomControls
                    }
                }
            }
            .padding(.horizontal, 24).padding(.bottom, 10)
        }
        .accessibilityIdentifier("inline-photo-preview")
        .task(id: model.previewPhoto?.id) {
            image = nil
            imagePhotoID = nil
            errorMessage = nil
            zoom = 1
            guard let photo = model.previewPhoto else { return }
            do {
                let url = try model.client.mediaURL(photo.previewUrl)
                let result = try await ImagePipeline.shared.image(at: url, maximumPixelSize: 2048)
                try Task.checkCancellation()
                image = result.image
                imagePhotoID = photo.id
            } catch {
                if !Task.isCancelled { errorMessage = error.localizedDescription }
            }
        }
    }

    private var zoomControls: some View {
        HStack(spacing: 8) {
            Button { zoom = max(1, zoom / 1.5) } label: { Image(systemName: "minus.magnifyingglass") }
                .disabled(zoom <= 1).accessibilityLabel("Zoom out")
                .help("Zoom out")
            Button { zoom = 1 } label: {
                Text(zoom == 1 ? "Fit" : String(format: "%.1f×", zoom)).font(.caption.monospacedDigit()).frame(width: 32)
            }
            .disabled(zoom <= 1).help("Fit the whole photo in the preview")
            .accessibilityLabel("Fit photo to window").accessibilityValue(zoom == 1 ? "Fit" : String(format: "%.1f times", zoom))
            Button { zoom = min(PhotoPreviewGeometry.maximumZoom, zoom * 1.5) } label: { Image(systemName: "plus.magnifyingglass") }
                .disabled(zoom >= PhotoPreviewGeometry.maximumZoom).accessibilityLabel("Zoom in")
                .help("Zoom in. Pinch or Option-scroll over the photo to zoom around the pointer.")
        }
        .buttonStyle(.borderless).controlSize(.small).foregroundStyle(.secondary).tint(.secondary)
        .accessibilityIdentifier("photo-preview-zoom-controls")
    }
}
