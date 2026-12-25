import Foundation

/// Writes a small DNG that macOS opens as a real RAW file, so tests need no private photo.
public enum SampleRAW {
    static let width = 2400, height = 1600

    /// Brightness rises from left to right over ten stops, with a bright band across the top quarter.
    public static func write(to url: URL, orientation: UInt16 = 1) throws {
        var samples = [UInt16](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width {
                let light = y < height / 4 ? 0.9 : pow(2, Double(x) / Double(width) * 10 - 10)
                samples[y * width + x] = UInt16(light * 16383)
            }
        }
        let xyzToCamera = [3.2406, -1.5372, -0.4986, -0.9689, 1.8758, 0.0415, 0.0557, -0.2040, 1.0570]
        let entries: [Entry] = [
            .longs(254, [0]), .longs(256, [UInt32(width)]), .longs(257, [UInt32(height)]),
            .shorts(258, [16]), .shorts(259, [1]), .shorts(262, [32803]),
            .text(271, "Latent"), .text(272, "Test"), .strip(273), .shorts(274, [orientation]),
            .shorts(277, [1]), .longs(278, [UInt32(height)]), .longs(279, [UInt32(samples.count * 2)]),
            .shorts(284, [1]), .shorts(33421, [2, 2]), .bytes(33422, [0, 1, 1, 2]),
            .bytes(50706, [1, 4, 0, 0]), .bytes(50707, [1, 1, 0, 0]), .text(50708, "Latent Test"),
            .shorts(50714, [0]), .longs(50717, [16383]), .rationals(50721, xyzToCamera, signed: true),
            .rationals(50728, [1, 1, 1], signed: false), .shorts(50778, [21]),
        ]
        var file = Data("II".utf8)
        file.append(UInt16(42)); file.append(UInt32(8)); file.append(UInt16(entries.count))
        let extraStart = 8 + 2 + entries.count * 12 + 4
        var extra = Data()
        let extraSize = entries.reduce(0) { $0 + ($1.data.count > 4 ? ($1.data.count + 1) & ~1 : 0) }
        for entry in entries {
            file.append(entry.tag); file.append(entry.type); file.append(entry.count)
            var data = entry.data
            if entry.tag == 273 { data = Data(); data.append(UInt32(extraStart + extraSize)) }
            if data.count <= 4 {
                file.append(data + Data(count: 4 - data.count))
            } else {
                file.append(UInt32(extraStart + extra.count))
                extra.append(data)
                if data.count % 2 == 1 { extra.append(0 as UInt8) }
            }
        }
        file.append(UInt32(0))
        file.append(extra)
        samples.withUnsafeBytes { file.append(contentsOf: $0) }
        try file.write(to: url)
    }

    private struct Entry {
        let tag: UInt16, type: UInt16, count: UInt32, data: Data

        static func bytes(_ tag: UInt16, _ values: [UInt8]) -> Entry {
            Entry(tag: tag, type: 1, count: UInt32(values.count), data: Data(values))
        }
        static func text(_ tag: UInt16, _ value: String) -> Entry {
            Entry(tag: tag, type: 2, count: UInt32(value.utf8.count + 1), data: Data(value.utf8) + [0])
        }
        static func shorts(_ tag: UInt16, _ values: [UInt16]) -> Entry {
            var data = Data(); values.forEach { data.append($0) }
            return Entry(tag: tag, type: 3, count: UInt32(values.count), data: data)
        }
        static func longs(_ tag: UInt16, _ values: [UInt32]) -> Entry {
            var data = Data(); values.forEach { data.append($0) }
            return Entry(tag: tag, type: 4, count: UInt32(values.count), data: data)
        }
        static func rationals(_ tag: UInt16, _ values: [Double], signed: Bool) -> Entry {
            var data = Data()
            for value in values { data.append(UInt32(bitPattern: Int32(value * 10000))); data.append(UInt32(10000)) }
            return Entry(tag: tag, type: signed ? 10 : 5, count: UInt32(values.count), data: data)
        }
        /// The pixel offset, filled in when the size of the header is known.
        static func strip(_ tag: UInt16) -> Entry { longs(tag, [0]) }
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
