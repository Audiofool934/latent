import LatentCore
import SwiftUI

struct PipelineImageView<Placeholder: View>: View {
    private struct LoadKey: Hashable {
        let url: URL
        let maximumPixelSize: Int
    }

    let url: URL
    let maximumPixelSize: Int
    let contentMode: ContentMode
    let pipeline: ImagePipeline
    @ViewBuilder let placeholder: () -> Placeholder

    @State private var image: CGImage?
    @State private var loadedKey: LoadKey?

    init(
        url: URL,
        maximumPixelSize: Int = 256,
        contentMode: ContentMode = .fit,
        pipeline: ImagePipeline = .shared,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.maximumPixelSize = maximumPixelSize
        self.contentMode = contentMode
        self.pipeline = pipeline
        self.placeholder = placeholder
    }

    private var loadKey: LoadKey {
        LoadKey(url: url, maximumPixelSize: maximumPixelSize)
    }

    var body: some View {
        let key = loadKey
        Group {
            if let image, loadedKey == key {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: key) {
            if loadedKey != key {
                image = nil
                loadedKey = nil
            }
            do {
                let decoded = try await pipeline.image(at: url, maximumPixelSize: maximumPixelSize)
                try Task.checkCancellation()
                image = decoded.image
                loadedKey = key
            } catch {
                if !Task.isCancelled {
                    image = nil
                    loadedKey = nil
                }
            }
        }
    }
}
