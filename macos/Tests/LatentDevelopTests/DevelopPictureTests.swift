import CoreGraphics
import Foundation
import ImageIO
import Metal
import SampleRAW
import Synchronization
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

    /// Reads the brightness of the whole photo at a place that a finished picture shows.
    private func source(_ crop: DevelopCrop, _ photo: CGSize, _ x: Double, _ y: Double) -> CGPoint {
        let r = crop.rectangle(in: photo), turn = -crop.angle * .pi / 180
        let (px, py) = (r.minX + r.width * x, r.minY + r.height * y)
        return CGPoint(x: 0.5 + (px * cos(turn) - py * sin(turn)) / photo.width, y: 0.5 + (px * sin(turn) + py * cos(turn)) / photo.height)
    }

    /// Orientation 1 is a landscape photo; 6 and 8 are the two ways to turn the camera.
    @Test(arguments: [UInt16(1), 6, 8], [0.0, 12, -7.5]) func aCropShowsTheSamePlaceInThePreviewAndTheExport(
        _ orientation: UInt16, _ angle: Double) async throws {
        defer { cleanUp() }
        try SampleRAW.write(to: raw, orientation: orientation)
        let renderer = try await DevelopRenderer.open(raw, fitLongEdge: 900)
        defer { renderer.close() }
        let photo = renderer.info.pixelSize
        #expect(photo == (orientation == 1 ? CGSize(width: 2400, height: 1600) : CGSize(width: 1600, height: 2400)))
        var recipe = DevelopRecipe()
        recipe.exposure = 0.5
        recipe.shadows = 60
        recipe.highlights = -80
        let whole = try await renderer.picture(recipe, longEdge: 900)
        // Off center, so a mirrored or swapped axis cannot pass.
        let crop = DevelopCrop(x: 0.6, y: 0.42, width: 0.55, height: 0.5, angle: angle).fitted(in: photo)
        recipe.crop = crop
        let size = recipe.pixelSize(of: photo)
        #expect(size == CGSize(width: (crop.width * photo.width + 0.01).rounded(.down), height: (crop.height * photo.height + 0.01).rounded(.down)))

        let scale = 900 / max(size.width, size.height)
        let (width, height) = (Int((size.width * scale).rounded()), Int((size.height * scale).rounded()))
        let fitted = try screen(renderer, DevelopFrame(recipe: recipe, photoFrame: CGRect(x: 0, y: 0, width: width, height: height),
                                                       fitLongEdge: 900, cropScale: scale), width: width, height: height)
        // The middle of the crop at 1:1.
        let place = CGRect(x: ((400 - size.width) / 2).rounded(), y: ((400 - size.height) / 2).rounded(), width: size.width, height: size.height)
        let full = try screen(renderer, DevelopFrame(recipe: recipe, photoFrame: place, fitLongEdge: 900, cropScale: scale), width: 400, height: 400)
        let file = try await DevelopExport.write(raw, recipe: recipe, options: DevelopExportOptions(), name: "crop", to: folder)
        let source = try #require(CGImageSourceCreateWithURL(file as CFURL, nil))
        let export = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(export.width == Int(size.width) && export.height == Int(size.height))

        for (x, y) in [(0.15, 0.2), (0.85, 0.2), (0.5, 0.5), (0.2, 0.8), (0.8, 0.85)] {
            let at = self.source(crop, photo, x, y)
            let shown = try light(fitted, x, y)
            #expect(abs(shown - (try light(whole, at.x, at.y))) < 9, "at \(x), \(y)")
            #expect(abs(shown - (try light(export, x, y))) < 6, "at \(x), \(y)")
        }
        #expect(abs(try light(full, 0.5, 0.5) - light(fitted, 0.5, 0.5)) < 6)
        // No corner of the export is empty.
        for (x, y) in [(0, 0), (export.width - 4, 0), (0, export.height - 4), (export.width - 4, export.height - 4)] {
            let corner = try #require(export.cropping(to: CGRect(x: x, y: y, width: 4, height: 4)))
            let (cx, cy) = (Double(x == 0 ? 0.02 : 0.98), Double(y == 0 ? 0.02 : 0.98))
            #expect(abs(try light(corner, 0.5, 0.5) - light(export, cx, cy)) < 25)
        }
    }

    @Test func aCropThatIsNotTurnedKeepsThePhotosOwnPixels() async throws {
        defer { cleanUp() }
        let renderer = try await DevelopRenderer.open(raw, fitLongEdge: 900)
        defer { renderer.close() }
        let whole = try await renderer.picture(.neutral, longEdge: 2400)
        var recipe = DevelopRecipe()
        recipe.crop = DevelopCrop(x: 0.5, y: 0.3, width: 0.25, height: 0.25)
        let picture = try await renderer.picture(recipe, longEdge: 2400)
        #expect(picture.width == 600 && picture.height == 400)
        let same = try #require(whole.cropping(to: CGRect(x: 900, y: 280, width: 600, height: 400)))
        #expect(try bytes(picture) == bytes(same))
    }

    private func bytes(_ image: CGImage) throws -> [UInt8] {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: DevelopRenderer.displaySpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return Array(UnsafeRawBufferPointer(start: try #require(context.data), count: image.width * image.height * 4))
    }

    @Test func theCropToolTurnsTheWholePhotoClockwise() async throws {
        defer { cleanUp() }
        let renderer = try await DevelopRenderer.open(raw, fitLongEdge: 900)
        defer { renderer.close() }
        var recipe = DevelopRecipe()
        recipe.crop = DevelopCrop(x: 0.5, y: 0.5, width: 0.3, height: 0.3, angle: 45)
        let stage = CropStage(photoSize: renderer.info.pixelSize, angle: 45, viewport: CGSize(width: 800, height: 800), inset: 0)
        let picture = try screen(renderer, DevelopFrame(recipe: recipe, photoFrame: stage.photoFrame, fitLongEdge: 900,
                                                        showsWholePhoto: true), width: 800, height: 800)
        // The band along the top edge moves to the upper right, and the window's corners stay clear.
        let toEdge = renderer.info.pixelSize.height * 0.4 * stage.scale / 2.0.squareRoot() / 800
        #expect(try light(picture, 0.5 + toEdge, 0.5 - toEdge) > light(picture, 0.5 - toEdge, 0.5 + toEdge) + 60)
        let pixels = try #require(picture.dataProvider?.data as Data?)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[(y * 800 + x) * 4 + 3] }
        for (x, y) in [(8, 8), (791, 8), (8, 791), (791, 791), (150, 150)] { #expect(alpha(x, y) == 0) }
        #expect(alpha(400, 400) == 255)
    }

    /// The screen's format has two bits of alpha. A pixel brighter than its alpha would glow along the turned edge.
    @Test func theTurnedEdgeDoesNotGlowOnScreen() async throws {
        defer { cleanUp() }
        let renderer = try await DevelopRenderer.open(raw, fitLongEdge: 900)
        defer { renderer.close() }
        let device = try #require(DevelopRenderer.device)
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: DevelopRenderer.pixelFormat, width: 800, height: 600,
                                                                  mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        let texture = try #require(device.makeTexture(descriptor: descriptor))
        var recipe = DevelopRecipe()
        recipe.exposure = 2
        recipe.crop = DevelopCrop(x: 0.5, y: 0.5, width: 0.5, height: 0.5, angle: -4)
        let stage = CropStage(photoSize: renderer.info.pixelSize, angle: -4, viewport: CGSize(width: 800, height: 600))
        try renderer.render(DevelopFrame(recipe: recipe, photoFrame: stage.photoFrame, fitLongEdge: 900, showsWholePhoto: true), to: texture)
        var pixels = [UInt32](repeating: 0, count: 800 * 600)
        pixels.withUnsafeMutableBytes {
            texture.getBytes($0.baseAddress!, bytesPerRow: 800 * 4, from: MTLRegionMake2D(0, 0, 800, 600), mipmapLevel: 0)
        }
        var glowing = 0, soft = 0
        for pixel in pixels {
            let alpha = Int(pixel >> 30) * 341
            let light = max(Int(pixel & 1023), Int(pixel >> 10 & 1023), Int(pixel >> 20 & 1023))
            if light > alpha + 4 { glowing += 1 }
            if alpha > 0, alpha < 1023 { soft += 1 }
        }
        #expect(glowing == 0)
        #expect(soft > 100)
    }

    @Test func theHistogramFollowsTheNewestEditAndTheCrop() async throws {
        defer { cleanUp() }
        let renderer = try await DevelopRenderer.open(raw, fitLongEdge: 900)
        defer { renderer.close() }
        let results = Mutex<[DevelopHistogram]>([])
        renderer.onHistogram { histogram in results.withLock { $0.append(histogram) } }
        func draw(_ recipe: DevelopRecipe) throws {
            _ = try screen(renderer, DevelopFrame(recipe: recipe, photoFrame: CGRect(x: 0, y: 0, width: 900, height: 600),
                                                  fitLongEdge: 900), width: 900, height: 600)
        }
        /// Waits until the newest edit has its histogram.
        func settled() async throws -> DevelopHistogram {
            let start = ContinuousClock.now
            while renderer.isHistogramPending, start.duration(to: .now) < .seconds(20) {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(!renderer.isHistogramPending)
            return try #require(results.withLock { $0.last })
        }
        func mean(_ levels: [Int]) -> Double {
            Double(levels.enumerated().reduce(0) { $0 + $1.offset * $1.element }) / Double(levels.reduce(0, +))
        }
        try draw(.neutral)
        let neutral = try await settled()
        #expect(neutral.green.reduce(0, +) == neutral.red.reduce(0, +) && neutral.green.reduce(0, +) > 100_000)

        // A drag passes through many values. Most have no histogram of their own, and the last one always does.
        results.withLock { $0 = [] }
        var recipe = DevelopRecipe()
        for step in 1...60 { recipe.exposure = Double(step) / 30; try draw(recipe) }
        let bright = try await settled()
        #expect(results.withLock { $0.count } < 40)
        #expect(mean(bright.green) > mean(neutral.green) + 10)
        let alone = try await DevelopRenderer.open(raw, fitLongEdge: 900)
        defer { alone.close() }
        let expected = Mutex<DevelopHistogram?>(nil)
        alone.onHistogram { histogram in expected.withLock { $0 = histogram } }
        _ = try screen(alone, DevelopFrame(recipe: recipe, photoFrame: CGRect(x: 0, y: 0, width: 900, height: 600), fitLongEdge: 900), width: 900, height: 600)
        while expected.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(abs(mean(bright.green) - mean(expected.withLock { $0 }!.green)) < 0.5)

        // Only the bright band is left in this crop.
        recipe = .neutral
        recipe.crop = DevelopCrop(x: 0.5, y: 0.1, width: 0.5, height: 0.15)
        try draw(recipe)
        let band = try await settled()
        #expect(band.green.prefix(128).reduce(0, +) == 0)

        // Moving the photo is not an edit.
        let count = results.withLock { $0.count }
        try draw(recipe)
        try await Task.sleep(for: .milliseconds(200))
        #expect(results.withLock { $0.count } == count)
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
