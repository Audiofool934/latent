import Foundation
import LatentDevelop
import Metal
import Synchronization

/// Measures how long the develop view takes to draw one slider change.
///
/// Every sample draws a new value into memory at the size of a window and waits until the pixels
/// are finished. A layer on screen would add the wait for the display and hide the cost. The live
/// histogram runs beside it, as it does in the app.
///
///     LatentDevelopBenchmark <copy-of-a-raw-file> [samples] [label]
///     LatentDevelopBenchmark --open <copy-of-a-raw-file>...
@main struct DevelopBenchmark {
    struct Case {
        let name: String
        var fullSize = false
        var crop: DevelopCrop?
        let change: (inout DevelopRecipe, Double) -> Void
    }

    static let canvas = CGSize(width: 2400, height: 1600)

    /// `step` runs from 0 to 1 and never repeats, so no sample can reuse the frame before it.
    @MainActor static let cases = [
        Case(name: "exposure") { $0.exposure = $1 * 2 - 1 },
        Case(name: "exposure+regions") { $0.exposure = $1 * 2 - 1; $0.highlights = -50; $0.shadows = 40 },
        Case(name: "shadows") { $0.shadows = 1 + $1 * 99 },
        Case(name: "vibrance") { $0.vibrance = 1 + $1 * 99 },
        Case(name: "temperature") { $0.whiteBalance = .init(temperature: 4000 + $1 * 3000, tint: 5) },
        Case(name: "noise") { $0.noise = 1 + $1 * 99 },
        Case(name: "exposure-1:1", fullSize: true) { $0.exposure = $1 * 2 - 1 },
        Case(name: "exposure-cropped", crop: DevelopCrop(x: 0.5, y: 0.5, width: 0.6, height: 0.6, angle: 5)) { $0.exposure = $1 * 2 - 1 },
        // The crop tool shows the whole photo, and the angle is what changes.
        Case(name: "straighten") { $0.crop = DevelopCrop(x: 0.5, y: 0.5, width: 0.6, height: 0.6, angle: 1 + $1 * 9) },
    ]

    @MainActor static func main() async throws {
        let arguments = CommandLine.arguments
        if arguments.count > 2, arguments[1] == "--open" {
            try await OpenBenchmark.run(arguments.dropFirst(2).map { URL(fileURLWithPath: $0) })
            return
        }
        guard arguments.count > 1 else {
            print("Usage: LatentDevelopBenchmark <copy-of-a-raw-file> [samples] [label]")
            print("       LatentDevelopBenchmark --open <copy-of-a-raw-file>...")
            exit(2)
        }
        let samples = arguments.count > 2 ? Int(arguments[2]) ?? 200 : 200
        let label = arguments.count > 3 ? arguments[3] : "current"
        let renderer = try await DevelopRenderer.open(URL(fileURLWithPath: arguments[1]), fitLongEdge: canvas.width)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: DevelopRenderer.pixelFormat, width: Int(canvas.width), height: Int(canvas.height), mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        guard let texture = DevelopRenderer.device?.makeTexture(descriptor: descriptor) else {
            fatalError("This Mac has no graphics processor.")
        }

        let counted = Mutex(0)
        renderer.onHistogram { _ in counted.withLock { $0 += 1 } }
        let photo = renderer.info.pixelSize
        for item in cases {
            let size = item.crop?.pixelSize(in: photo) ?? photo
            let fit = min(canvas.width / size.width, canvas.height / size.height)
            let scale = item.fullSize ? 1 : fit
            counted.withLock { $0 = 0 }
            let shown = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            let place = CGRect(x: ((canvas.width - shown.width) / 2).rounded(), y: ((canvas.height - shown.height) / 2).rounded(),
                               width: shown.width, height: shown.height)
            let warmUp = 20
            var times: [Double] = []
            for sample in 0..<(samples + warmUp) {
                var recipe = DevelopRecipe()
                recipe.crop = item.crop
                item.change(&recipe, Double(sample) / Double(samples + warmUp - 1))
                let frame = DevelopFrame(recipe: recipe, photoFrame: place, fitLongEdge: canvas.width,
                                         cropScale: item.crop == nil ? 0 : fit, showsWholePhoto: item.name == "straighten")
                let start = ContinuousClock.now
                try renderer.render(frame, to: texture)
                let time = start.duration(to: .now) / .milliseconds(1)
                if sample >= warmUp { times.append(time) }
            }
            times.sort()
            print(label, item.name, String(format: "median=%.2f p95=%.2f", times[times.count / 2],
                                           times[Int(Double(times.count - 1) * 0.95)]), "n=\(times.count)", "histograms=\(counted.withLock { $0 })", separator: "\t")
        }
        renderer.close()
    }
}
