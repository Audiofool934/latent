import CoreGraphics
import Foundation
import Metal
import SampleRAW
import Testing
@testable import LatentDevelop

@Suite(.serialized, .enabled(if: DevelopRenderer.device != nil, "This Mac has no graphics processor for tests"))
@MainActor struct DevelopShelfTests {
    private static let canvas = CGSize(width: 900, height: 900)

    private func withPhotos(_ count: Int, _ body: ([URL]) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LatentShelfTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = (1...count).map { folder.appendingPathComponent("\($0).dng") }
        try SampleRAW.write(to: files[0])
        for file in files.dropFirst() { try FileManager.default.copyItem(at: files[0], to: file) }
        try await body(files)
    }

    private func pixels(_ renderer: DevelopRenderer, _ recipe: DevelopRecipe) throws -> [UInt8] {
        let size = recipe.pixelSize(of: renderer.info.pixelSize)
        let scale = min(Self.canvas.width / size.width, Self.canvas.height / size.height)
        let (width, height) = (Int((size.width * scale).rounded()), Int((size.height * scale).rounded()))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .shared
        let texture = try #require(DevelopRenderer.device?.makeTexture(descriptor: descriptor))
        let fit = DevelopFit(recipe, photo: renderer.info.pixelSize, canvas: Self.canvas)
        try renderer.render(DevelopFrame(recipe: recipe, photoFrame: CGRect(x: 0, y: 0, width: width, height: height),
                                         fitLongEdge: fit.longEdge, cropScale: fit.cropScale), to: texture)
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        texture.getBytes(&bytes, bytesPerRow: width * 4, from: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0)
        return bytes
    }

    private func difference(_ first: [UInt8], _ second: [UInt8]) -> Int {
        first.count == second.count ? zip(first, second).map { abs(Int($0) - Int($1)) }.max() ?? 0 : 255
    }

    /// Kept pixels must look exactly like a fresh decode, also turned, cropped, and with regional tones.
    @Test(arguments: [false, true]) func keptPixelsLookLikeAFreshDecode(_ cropped: Bool) async throws {
        try await withPhotos(1) { files in
            var recipe = DevelopRecipe()
            recipe.exposure = 0.7
            recipe.shadows = 50
            recipe.highlights = -70
            recipe.vibrance = 30
            if cropped { recipe.crop = DevelopCrop(x: 0.55, y: 0.4, width: 0.5, height: 0.5, angle: 5) }
            let fresh = try await DevelopRenderer.open(files[0], fitLongEdge: 900)
            defer { fresh.close() }
            let expected = try pixels(fresh, recipe)
            #expect(fresh.keptBytes == 0)

            let kept = try await DevelopRenderer.open(files[0], fitLongEdge: 640)
            defer { kept.close() }
            try await kept.keep(recipe, canvas: Self.canvas)
            #expect(kept.keptBytes > 0)
            #expect(difference(expected, try pixels(kept, recipe)) <= 2)
            // Warming the engine does not change what the photo shows, and later edits still work.
            await kept.warm()
            #expect(difference(expected, try pixels(kept, recipe)) <= 2)
            recipe.exposure = -0.5
            recipe.contrast = 20
            #expect(difference(try pixels(fresh, recipe), try pixels(kept, recipe)) <= 2)
        }
    }

    @Test func aPreparedPhotoIsTheOneThatOpens() async throws {
        try await withPhotos(3) { files in
            let shelf = DevelopShelf()
            let first = try await shelf.open(files[0], recipe: .neutral, canvas: Self.canvas)
            #expect(!shelf.isReady(files[1]))
            await shelf.prepare(files[1], recipe: .neutral, canvas: Self.canvas)
            #expect(shelf.isReady(files[1]))
            shelf.leave(first, recipe: .neutral, canvas: Self.canvas)
            let second = try await shelf.open(files[1], recipe: .neutral, canvas: Self.canvas)
            #expect(second.keptBytes > 0)
            // Going back finds the first photo again.
            #expect(try await shelf.open(files[0], recipe: .neutral, canvas: Self.canvas) === first)
            // A changed file is opened again.
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: files[1].path)
            #expect(try await shelf.open(files[1], recipe: .neutral, canvas: Self.canvas) !== second)
            shelf.removeAll()
            #expect(!shelf.isReady(files[0]) && !shelf.isReady(files[1]))
        }
    }

    /// Paging quickly must not leave a line of decodes behind that the last photo has to wait for.
    @Test func skippedPhotosAreNotDecoded() async throws {
        try await withPhotos(5) { files in
            let shelf = DevelopShelf()
            let skipped = files.dropLast().map { file in
                Task { try await shelf.open(file, recipe: .neutral, canvas: Self.canvas) }
            }
            for _ in 0..<20 { await Task.yield() }
            _ = try await shelf.open(files[4], recipe: .neutral, canvas: Self.canvas)
            #expect(shelf.isReady(files[4]))
            // Only a decode that had already begun is kept.
            #expect(files.dropLast().filter(shelf.isReady).count <= 1)
            var dropped = 0
            for task in skipped { do { _ = try await task.value } catch is CancellationError { dropped += 1 } }
            #expect(dropped >= 3)
            shelf.removeAll()
        }
    }

    @Test func oldPhotosLeaveTheShelf() async throws {
        try await withPhotos(5) { files in
            let shelf = DevelopShelf(countLimit: 3)
            for file in files { await shelf.prepare(file, recipe: .neutral, canvas: Self.canvas) }
            #expect(files.map(shelf.isReady) == [false, false, true, true, true])
            let shown = try await shelf.open(files[3], recipe: .neutral, canvas: Self.canvas)
            shelf.removeAll(except: shown)
            #expect(files.map(shelf.isReady) == [false, false, false, true, false])
            shelf.removeAll()
        }
    }
}
