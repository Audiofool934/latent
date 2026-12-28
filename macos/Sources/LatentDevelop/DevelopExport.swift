import CoreImage
import Darwin
import Foundation
import ImageIO

public struct DevelopExportOptions: Codable, Equatable, Sendable {
    public enum Format: String, Codable, CaseIterable, Sendable {
        case heic, jpeg
        public var fileExtension: String { self == .heic ? "heic" : "jpg" }
    }
    public enum ColorSpace: String, Codable, CaseIterable, Sendable { case displayP3, sRGB }

    public var format = Format.heic
    public var colorSpace = ColorSpace.displayP3
    /// 0.5...1
    public var quality = 0.9
    public init() {}
}

/// Writes a finished full-size photo. It never replaces a file.
public enum DevelopExport {
    public static func write(_ source: URL, recipe: DevelopRecipe, options: DevelopExportOptions,
                             name: String, to folder: URL) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try autoreleasepool { try export(source, recipe: recipe, options: options, name: name, to: folder) }
                })
            }
        }
    }

    private static func export(_ source: URL, recipe: DevelopRecipe, options: DevelopExportOptions,
                               name: String, to folder: URL) throws -> URL {
        guard let device = MTLCreateSystemDefaultDevice() else { throw DevelopError.graphicsUnavailable }
        // Exports use their own context, so a large file cannot push the open photo out of memory.
        let context = CIContext(mtlDevice: device, options: [
            .workingColorSpace: RawPhoto.workingSpace, .workingFormat: CIFormat.RGBAh.rawValue,
            .cacheIntermediates: false, .memoryTarget: 1024, .name: "Latent export",
        ])
        let photo = try RawPhoto(url: source, longEdge: 2048, context: context, device: device)
        let image = try photo.finished(recipe, covering: 1).settingProperties(metadata(photo.properties))
        let temporary = folder.appendingPathComponent(".latent-\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let space = CGColorSpace(name: options.colorSpace == .displayP3 ? CGColorSpace.displayP3 : CGColorSpace.sRGB)!
        let settings: [CIImageRepresentationOption: Any] = [
            CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String):
                min(1, max(0.5, options.quality)),
        ]
        switch options.format {
        case .heic: try context.writeHEIF10Representation(of: image, to: temporary, colorSpace: space, options: settings)
        case .jpeg: try context.writeJPEGRepresentation(of: image, to: temporary, colorSpace: space, options: settings)
        }
        return try publish(temporary, name: name, fileExtension: options.format.fileExtension, in: folder)
    }

    /// The pixels are already upright, and the camera's own thumbnail and notes no longer describe them.
    static func metadata(_ source: [String: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary,
                    kCGImagePropertyExifAuxDictionary, kCGImagePropertyIPTCDictionary] {
            result[key as String] = source[key as String]
        }
        result[kCGImagePropertyOrientation as String] = 1
        if var tiff = result[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            tiff[kCGImagePropertyTIFFSoftware as String] = "Latent"
            result[kCGImagePropertyTIFFDictionary as String] = tiff
        }
        if var exif = result[kCGImagePropertyExifDictionary as String] as? [String: Any] {
            for key in [kCGImagePropertyExifMakerNote, kCGImagePropertyExifPixelXDimension,
                        kCGImagePropertyExifPixelYDimension] { exif[key as String] = nil }
            result[kCGImagePropertyExifDictionary as String] = exif
        }
        return result
    }

    /// Gives the file the first free name. The rename itself refuses to replace a file.
    static func publish(_ temporary: URL, name: String, fileExtension: String, in folder: URL) throws -> URL {
        for number in 1...999 {
            let suffix = number == 1 ? "_Latent" : "_Latent_\(number)"
            let target = folder.appendingPathComponent("\(name)\(suffix).\(fileExtension)")
            if renamex_np(temporary.path, target.path, UInt32(RENAME_EXCL)) == 0 { return target }
            var code = errno
            if code == ENOTSUP || code == EINVAL {
                // Some network and cloud volumes lack the exclusive rename; a hard link has the same guarantee.
                if link(temporary.path, target.path) == 0 { return target }
                code = errno
            }
            guard code == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        }
        throw POSIXError(.EEXIST)
    }
}
