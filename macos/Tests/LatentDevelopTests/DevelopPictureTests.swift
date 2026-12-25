import CoreGraphics
import Foundation
import ImageIO
import Metal
import SampleRAW
import Testing
@testable import LatentDevelop

/// Draws a generated RAW file with the real engine.
@Suite(.serialized, .enabled(if: DevelopRenderer.device != nil, "This Mac has no graphics processor for tests"))
struct DevelopPictureTests {
    private let folder: URL
    private let raw: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("LatentDevelopTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        raw = folder.appendingPathComponent("sample.dng")
        try SampleRAW.write(to: raw)
    }

    private func cleanUp() { try? FileManager.default.removeItem(at: folder) }

    /// Average brightness, 0...255, of a square at a place given as fractions from the top left.
    private func light(_ image: CGImage, _ x: Double, _ y: Double) throws -> Double {
        let side = max(4, image.width / 100)
        let area = CGRect(x: Int(x * Double(image.width)) - side / 2, y: Int(y * Double(image.height)) - side / 2,
                          width: side, height: side)
        let crop = try #require(image.cropping(to: area))
        let context = try #require(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
            bytesPerRow: side * 4, space: DevelopRenderer.displaySpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(crop, in: CGRect(x: 0, y: 0, width: side, height: side))
        let pixels = try #require(context.data).bindMemory(to: UInt8.self, capacity: side * side * 4)
        return (0..<side * side).reduce(0) { $0 + Double(pixels[$1 * 4 + 1]) } / Double(side * side)
    }

    /// What the canvas shows for a frame.
    private func screen(_ renderer: DevelopRenderer, _ frame: DevelopFrame, width: Int, height: Int) throws -> CGImage {
        let device = try #require(DevelopRenderer.device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width,
                                                                  height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        try renderer.render(frame, to: texture)
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: width * 4,
                             from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        }
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: DevelopRenderer.displaySpace,
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
            decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    /// Highlights and shadows once turned the 1:1 view black while the fitted view was right.
    @Test func fittedViewFullSizeAndExportAgree() async throws {
        defer { cleanUp() }
        let renderer = try await DevelopRenderer.open(raw, fitLongEdge: 1800)
        defer { renderer.close() }
        #expect(renderer.info.pixelSize == CGSize(width: 2400, height: 1600))
        var recipe = DevelopRecipe()
        recipe.highlights = -90
        recipe.shadows = 60
        recipe.exposure = 0.5
        let fitted = try screen(renderer, DevelopFrame(recipe: recipe,
            photoFrame: CGRect(x: 0, y: 0, width: 1800, height: 1200), fitLongEdge: 1800), width: 1800, height: 1200)
        // One screen pixel for each photo pixel, looking at the middle of the photo.
        let full = try screen(renderer, DevelopFrame(recipe: recipe,
            photoFrame: CGRect(x: -900, y: -600, width: 2400, height: 1600), fitLongEdge: 1800), width: 600, height: 400)
        let file = try await DevelopExport.write(raw, recipe: recipe, options: DevelopExportOptions(), name: "a", to: folder)
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let export = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(export.width == 2400 && export.height == 1600)
        for x in [0.42, 0.5, 0.58] {
            let expected = try light(fitted, x, 0.5)
            #expect(expected > 20)
            #expect(abs(try light(full, (x * 2400 - 900) / 600, 0.5) - expected) < 6)
            #expect(abs(try light(export, x, 0.5) - expected) < 6)
        }
    }

    @Test func slidersMoveTheirOwnPartOfThePicture() async throws {
        defer { cleanUp() }
        let renderer = try await DevelopRenderer.open(raw, fitLongEdge: 640)
        defer { renderer.close() }
        func picture(_ change: (inout DevelopRecipe) -> Void = { _ in }) async throws -> CGImage {
            var recipe = DevelopRecipe()
            change(&recipe)
            return try await renderer.picture(recipe, longEdge: 640)
        }
        let neutral = try await picture()
        // The bright band is at the top, so this also proves that the picture is the right way up.
        let bright = try light(neutral, 0.5, 0.1), dark = try light(neutral, 0.5, 0.7)
        #expect(bright > dark + 60)

        let highlights = try await picture { $0.highlights = -100 }
        #expect(try light(highlights, 0.5, 0.1) < bright - 15)
        #expect(abs(try light(highlights, 0.5, 0.7) - dark) < 4)

        let shadows = try await picture { $0.shadows = 100 }
        #expect(try light(shadows, 0.5, 0.7) > dark + 15)
        #expect(abs(try light(shadows, 0.5, 0.1) - bright) < 4)

        #expect(try light(try await picture { $0.exposure = 1 }, 0.5, 0.7) > dark + 15)
        let again = try await picture()
        #expect(abs(try light(again, 0.5, 0.7) - dark) < 1)
    }

    @Test func portraitPhotosOpenAndExportUpright() async throws {
        defer { cleanUp() }
        // 6 means that the camera was turned; the top of the scene is on the sensor's left side.
        try SampleRAW.write(to: raw, orientation: 6)
        let renderer = try await DevelopRenderer.open(raw, fitLongEdge: 640)
        defer { renderer.close() }
        #expect(renderer.info.pixelSize == CGSize(width: 1600, height: 2400))
        let picture = try await renderer.picture(.neutral, longEdge: 640)
        #expect(picture.height > picture.width)
        // The bright band moves from the top to the right.
        #expect(try light(picture, 0.9, 0.5) > light(picture, 0.3, 0.5) + 60)

        var options = DevelopExportOptions()
        options.format = .jpeg
        let file = try await DevelopExport.write(raw, recipe: .neutral, options: options, name: "tall", to: folder)
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 1600)
        #expect(properties[kCGImagePropertyPixelHeight] as? Int == 2400)
        #expect(properties[kCGImagePropertyOrientation] as? Int ?? 1 == 1)
        let export = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(try light(export, 0.9, 0.5) > light(export, 0.3, 0.5) + 60)
    }

    @Test func anExportNeverReplacesAFile() async throws {
        defer { cleanUp() }
        let original = try Data(contentsOf: raw)
        let taken = folder.appendingPathComponent("photo_Latent.jpg")
        try Data("mine".utf8).write(to: taken)
        var options = DevelopExportOptions()
        options.format = .jpeg
        let file = try await DevelopExport.write(raw, recipe: .neutral, options: options, name: "photo", to: folder)
        #expect(file.lastPathComponent == "photo_Latent_2.jpg")
        #expect(try Data(contentsOf: taken) == Data("mine".utf8))
        #expect(try Data(contentsOf: raw) == original)
        // Nothing half-written stays behind.
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
            == ["photo_Latent.jpg", "photo_Latent_2.jpg", "sample.dng"])
    }

    @Test func aFileThatIsNotRAWFailsClearly() async throws {
        defer { cleanUp() }
        let text = folder.appendingPathComponent("broken.ARW")
        try Data("not a photo".utf8).write(to: text)
        await #expect(throws: DevelopError.unreadablePhoto) { try await DevelopRenderer.open(text, fitLongEdge: 640) }
    }
}
