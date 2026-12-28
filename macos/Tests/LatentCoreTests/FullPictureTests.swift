import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import LatentCore
import SampleRAW
import Testing
import UniformTypeIdentifiers

@Suite(.enabled(if: PictureDecoder.isAvailable, "This Mac has no graphics processor for tests"))
struct FullPictureTests {
    private let view = CGSize(width: 600, height: 600)

    private func withFolder(_ body: (URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LatentPicture-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(folder)
    }

    /// Red on the left, blue on the right.
    private func jpeg(width: Int, height: Int, orientation: Int? = nil) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        context.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: width / 2, y: 0, width: width - width / 2, height: height))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        let properties = orientation.map { [kCGImagePropertyOrientation: $0] as CFDictionary }
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), properties)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    /// The sRGB color at a place that counts from the top left, from 0 to 1.
    private func color(_ surface: IOSurface, x: Double, y: Double) -> [Int] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let point = CGRect(x: Int(x * Double(surface.width)), y: Int((1 - y) * Double(surface.height)), width: 1, height: 1)
        CIContext().render(CIImage(ioSurface: surface), toBitmap: &pixel, rowBytes: 4, bounds: point, format: .RGBA8,
                           colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        return pixel.prefix(3).map(Int.init)
    }

    private func isRed(_ color: [Int]) -> Bool { color[0] > 240 && color[1] < 20 && color[2] < 20 }
    private func isBlue(_ color: [Int]) -> Bool { color[2] > 240 && color[0] < 20 && color[1] < 20 }

    @Test func aRAWFileOpensAtItsOwnSizeWithCopiesForSmallerViews() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("sample.dng")
            try SampleRAW.write(to: url)
            let picture = try PictureDecoder.decode(PictureFile(url: url), fitting: view)
            #expect(picture.pixelSize == CGSize(width: 2400, height: 1600))
            #expect(picture.half?.width == 1200 && picture.fitted?.width == 600 && picture.fitted?.height == 400)
            #expect(picture.surface(covering: 600) === picture.fitted)
            #expect(picture.surface(covering: 900) === picture.half)
            #expect(picture.surface(covering: 2400) === picture.full)
            // The bright band is at the top, and light rises from left to right below it.
            #expect(color(picture.full, x: 0.1, y: 0.1)[1] > 200)
            #expect(color(picture.full, x: 0.1, y: 0.8)[1] < 40)
            #expect(color(picture.full, x: 0.95, y: 0.8)[1] > color(picture.full, x: 0.6, y: 0.8)[1])
        }
    }

    @Test func theCameraPictureInsideAFileOpensUpright() throws {
        try withFolder { folder in
            // The RAW data around it cannot be read, so only the embedded picture can give a result.
            let picture = try jpeg(width: 1500, height: 1000), start = 4096
            let url = folder.appendingPathComponent("portrait.ARW")
            try (Data(count: start) + picture + Data(count: 512)).write(to: url)
            let embedded = PictureFile.Embedded(offset: start, length: picture.count, orientation: 6)
            let turned = try PictureDecoder.decode(PictureFile(url: url, embedded: embedded), fitting: view)
            #expect(turned.pixelSize == CGSize(width: 1000, height: 1500) && turned.fitted?.height == 600)
            // Orientation 6 turns the left edge to the top.
            #expect(isRed(color(turned.full, x: 0.5, y: 0.2)) && isBlue(color(turned.full, x: 0.5, y: 0.8)))
        }
    }

    @Test func aPictureThatKnowsItsOwnOrientationTurnsOnce() throws {
        try withFolder { folder in
            let picture = try jpeg(width: 1500, height: 1000, orientation: 6)
            let url = folder.appendingPathComponent("portrait.ARW")
            try picture.write(to: url)
            let embedded = PictureFile.Embedded(offset: 0, length: picture.count, orientation: 6)
            let turned = try PictureDecoder.decode(PictureFile(url: url, embedded: embedded), fitting: view)
            #expect(turned.pixelSize == CGSize(width: 1000, height: 1500))
        }
    }

    @Test func aBrokenCameraPictureFallsBackToTheRAWData() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("sample.dng")
            try SampleRAW.write(to: url)
            let embedded = PictureFile.Embedded(offset: 0, length: 5000, orientation: 1)
            let picture = try PictureDecoder.decode(PictureFile(url: url, embedded: embedded), fitting: view)
            #expect(picture.pixelSize == CGSize(width: 2400, height: 1600))
        }
    }

    @Test func aJPEGKeepsItsColorsAndFitsAgainAfterTheWindowChanges() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("photo.jpg")
            try jpeg(width: 1500, height: 1000).write(to: url)
            let picture = try PictureDecoder.decode(PictureFile(url: url), fitting: view)
            let fitted = try #require(picture.fitted)
            #expect(isRed(color(picture.full, x: 0.2, y: 0.5)) && isBlue(color(fitted, x: 0.8, y: 0.5)))
            #expect(picture.fits(view) && !picture.fits(CGSize(width: 900, height: 900)))
            let larger = try PictureDecoder.refit(picture, fitting: CGSize(width: 900, height: 900))
            #expect(larger.full === picture.full && larger.fitted?.width == 900)
            // A view that is larger than the photo needs no copy.
            let full = try PictureDecoder.refit(picture, fitting: CGSize(width: 3000, height: 3000))
            #expect(full.fitted == nil && full.fits(CGSize(width: 3000, height: 3000)))
        }
    }

    @Test func aFileThatIsNoPhotoIsAnError() throws {
        try withFolder { folder in
            let url = folder.appendingPathComponent("broken.ARW")
            try Data("not a photo".utf8).write(to: url)
            #expect(throws: PictureError.self) { try PictureDecoder.decode(PictureFile(url: url), fitting: view) }
            let missing = folder.appendingPathComponent("missing.ARW")
            #expect(throws: (any Error).self) { try PictureDecoder.decode(PictureFile(url: missing), fitting: view) }
        }
    }
}
