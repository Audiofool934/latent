import CoreImage
import Metal

/// How many pixels of the finished picture have each brightness, for red, green, and blue.
public struct DevelopHistogram: Equatable, Sendable {
    public static let levels = 256
    public private(set) var red = [Int](repeating: 0, count: levels)
    public private(set) var green = [Int](repeating: 0, count: levels)
    public private(set) var blue = [Int](repeating: 0, count: levels)

    /// A small finished picture that the graphics processor is still drawing.
    struct Picture: @unchecked Sendable {
        private let texture: any MTLTexture
        private let task: CIRenderTask

        /// Starts drawing the pixels as the display shows them, and returns at once.
        init(_ image: CIImage, gpu: DevelopGPU) throws {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .rgba8Unorm, width: Int(image.extent.width), height: Int(image.extent.height), mipmapped: false)
            descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
            descriptor.storageMode = .shared
            guard let texture = gpu.device.makeTexture(descriptor: descriptor) else { throw DevelopError.graphicsUnavailable }
            self.texture = texture
            let destination = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
            destination.colorSpace = DevelopRenderer.displaySpace
            task = try gpu.context.startTask(toRender: image, from: image.extent, to: destination, at: .zero)
        }

        /// Waits for the picture and counts its pixels.
        func count() -> DevelopHistogram? {
            guard (try? task.waitUntilCompleted()) != nil else { return nil }
            let bytes = texture.width * texture.height * 4
            var pixels = [UInt8](repeating: 0, count: bytes)
            pixels.withUnsafeMutableBytes {
                texture.getBytes($0.baseAddress!, bytesPerRow: texture.width * 4,
                                 from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
            }
            var result = DevelopHistogram()
            pixels.withUnsafeBufferPointer { pixels in
                for index in stride(from: 0, to: bytes, by: 4) {
                    result.red[Int(pixels[index])] += 1
                    result.green[Int(pixels[index + 1])] += 1
                    result.blue[Int(pixels[index + 2])] += 1
                }
            }
            return result
        }
    }
}
