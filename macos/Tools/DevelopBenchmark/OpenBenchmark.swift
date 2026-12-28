import Darwin
import Foundation
import LatentDevelop
import Metal

/// Measures the wait before a photo can be edited: opening the file, the first picture, and the first 1:1 view.
///
/// Every round opens all files in turn, so each open follows another photo, as it does when paging.
enum OpenBenchmark {
    static let canvas = CGSize(width: 2400, height: 1600)
    static let rounds = 2

    @MainActor static func run(_ files: [URL]) async throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: DevelopRenderer.pixelFormat, width: Int(canvas.width), height: Int(canvas.height), mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        guard let texture = DevelopRenderer.device?.makeTexture(descriptor: descriptor) else {
            fatalError("This Mac has no graphics processor.")
        }
        for round in 1...rounds {
            for file in files {
                var recipe = DevelopRecipe()
                recipe.exposure = Double(round) / 10
                let start = ContinuousClock.now
                let renderer = try await DevelopRenderer.open(file, fitLongEdge: canvas.width)
                let opened = ContinuousClock.now
                try renderer.render(frame(renderer, recipe, fullSize: false), to: texture)
                let drawn = ContinuousClock.now
                try renderer.render(frame(renderer, recipe, fullSize: true), to: texture)
                let close = ContinuousClock.now
                let memory = footprint()
                renderer.close()
                print("round \(round)", file.lastPathComponent, String(format: "open=%.0f first=%.0f 1:1=%.0f ms memory=%.0f MB",
                      start.duration(to: opened) / .milliseconds(1), opened.duration(to: drawn) / .milliseconds(1),
                      drawn.duration(to: close) / .milliseconds(1), memory), separator: "\t")
            }
        }
        try await page(files, texture: texture, warms: false)
        try await page(files, texture: texture, warms: true)
    }

    /// Pages forward and back as the app does: the next photo is developed while the current one is shown.
    /// Also measures how much that slows down a drag on the photo in view.
    @MainActor static func page(_ files: [URL], texture: any MTLTexture, warms: Bool) async throws {
        let shelf = DevelopShelf()
        let order = files + files.dropLast().reversed()
        for (index, file) in order.enumerated() {
            let start = ContinuousClock.now
            let renderer = try await shelf.open(file, recipe: .neutral, canvas: canvas)
            try renderer.render(frame(renderer, .neutral, fullSize: false), to: texture)
            let shown = start.duration(to: .now) / .milliseconds(1)
            var drags: [Double] = []
            if index + 1 < order.count {
                let ahead = Task { await shelf.prepare(order[index + 1], recipe: .neutral, canvas: canvas) }
                for step in 1...60 {
                    var recipe = DevelopRecipe()
                    recipe.contrast = Double(step)
                    let start = ContinuousClock.now
                    try renderer.render(frame(renderer, recipe, fullSize: false), to: texture)
                    drags.append(start.duration(to: .now) / .milliseconds(1))
                    try await Task.sleep(for: .milliseconds(8))
                }
                await ahead.value
                drags.sort()
            }
            var exposed: [Double] = []
            for step in 1...2 {
                if step == 1, warms {
                    let start = ContinuousClock.now
                    await renderer.warm()
                    print("warm", start.duration(to: .now))
                }
                var recipe = DevelopRecipe()
                recipe.exposure = Double(step) / 10
                let start = ContinuousClock.now
                try renderer.render(frame(renderer, recipe, fullSize: false), to: texture)
                exposed.append(start.duration(to: .now) / .milliseconds(1))
            }
            print(warms ? "page, warm" : "page", file.lastPathComponent, String(format: "shown=%.0f drag median=%.1f p95=%.1f max=%.1f exposure first=%.0f next=%.0f ms memory=%.0f MB", shown,
                  drags.isEmpty ? 0 : drags[drags.count / 2], drags.isEmpty ? 0 : drags[drags.count * 95 / 100], drags.last ?? 0,
                  exposed[0], exposed[1], footprint()), separator: "\t")
            shelf.leave(renderer, recipe: .neutral, canvas: canvas)
        }
        shelf.removeAll()
        try await Task.sleep(for: .milliseconds(300))
        print("closed", String(format: "memory=%.0f MB", footprint()), separator: "\t")
    }

    private static func frame(_ renderer: DevelopRenderer, _ recipe: DevelopRecipe, fullSize: Bool) -> DevelopFrame {
        let photo = renderer.info.pixelSize
        let scale = fullSize ? 1 : min(canvas.width / photo.width, canvas.height / photo.height)
        let shown = CGSize(width: (photo.width * scale).rounded(), height: (photo.height * scale).rounded())
        let fit = DevelopFit(recipe, photo: photo, canvas: canvas)
        return DevelopFrame(recipe: recipe, photoFrame: CGRect(
            x: ((canvas.width - shown.width) / 2).rounded(), y: ((canvas.height - shown.height) / 2).rounded(),
            width: shown.width, height: shown.height), fitLongEdge: fit.longEdge)
    }

    /// What Activity Monitor calls Memory, in megabytes.
    private static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }
}
