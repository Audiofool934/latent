import Foundation

/// The saved develop settings of one photo. They describe the edit; the original is never changed.
///
/// Zero leaves an adjustment out. A missing white balance or detail value means "as the camera
/// recorded it". The service checks the same names and limits in `latent/develop.py`.
public struct DevelopRecipe: Codable, Equatable, Sendable {
    /// Version 2 added the crop. A recipe without one is still written as version 1, so an older
    /// Latent opens it, and refuses a cropped one instead of dropping the crop.
    public static let currentVersion = 2

    public var version: Int { crop == nil ? 1 : 2 }
    public var exposure = 0.0
    public var contrast = 0.0
    public var highlights = 0.0
    public var shadows = 0.0
    public var whites = 0.0
    public var blacks = 0.0
    public var vibrance = 0.0
    public var saturation = 0.0
    public var whiteBalance: WhiteBalance?
    public var sharpness: Double?
    public var noise: Double?
    /// Missing means the whole photo.
    public var crop: DevelopCrop?

    public struct WhiteBalance: Equatable, Sendable {
        public var temperature: Double
        public var tint: Double
        public init(temperature: Double, tint: Double) {
            self.temperature = temperature
            self.tint = tint
        }
    }

    public static let neutral = DevelopRecipe()
    public var isNeutral: Bool { self == .neutral }

    /// The photo before the edits. It keeps the crop, so both pictures line up.
    public var before: DevelopRecipe {
        var recipe = DevelopRecipe()
        recipe.crop = crop
        return recipe
    }

    /// The size of the finished picture.
    public func pixelSize(of photo: CGSize) -> CGSize { crop?.pixelSize(in: photo) ?? photo }

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case version, exposure, contrast, highlights, shadows, whites, blacks, vibrance, saturation
        case temperature, tint, sharpness, noise, crop
    }

    private static let adjustments: [(CodingKeys, WritableKeyPath<DevelopRecipe, Double> & Sendable)] = [
        (.exposure, \.exposure), (.contrast, \.contrast), (.highlights, \.highlights),
        (.shadows, \.shadows), (.whites, \.whites), (.blacks, \.blacks),
        (.vibrance, \.vibrance), (.saturation, \.saturation),
    ]

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let version = try values.decode(Int.self, forKey: .version)
        guard (1...Self.currentVersion).contains(version) else {
            throw DecodingError.dataCorruptedError(forKey: .version, in: values,
                debugDescription: "These develop settings need a newer version of Latent.")
        }
        for (key, path) in Self.adjustments {
            self[keyPath: path] = try values.decodeIfPresent(Double.self, forKey: key) ?? 0
        }
        if let temperature = try values.decodeIfPresent(Double.self, forKey: .temperature),
           let tint = try values.decodeIfPresent(Double.self, forKey: .tint) {
            whiteBalance = WhiteBalance(temperature: temperature, tint: tint)
        }
        sharpness = try values.decodeIfPresent(Double.self, forKey: .sharpness)
        noise = try values.decodeIfPresent(Double.self, forKey: .noise)
        crop = try values.decodeIfPresent(DevelopCrop.self, forKey: .crop)
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        for (key, path) in Self.adjustments where self[keyPath: path] != 0 {
            try values.encode(self[keyPath: path], forKey: key)
        }
        try values.encodeIfPresent(whiteBalance?.temperature, forKey: .temperature)
        try values.encodeIfPresent(whiteBalance?.tint, forKey: .tint)
        try values.encodeIfPresent(sharpness, forKey: .sharpness)
        try values.encodeIfPresent(noise, forKey: .noise)
        try values.encodeIfPresent(crop, forKey: .crop)
    }
}

/// One slider: its range, step, and how its value reads.
public enum DevelopSetting: String, CaseIterable, Sendable {
    case exposure, contrast, highlights, shadows, whites, blacks
    case temperature, tint, vibrance, saturation
    case sharpness, noise

    public var range: ClosedRange<Double> {
        switch self {
        case .exposure: -5...5
        case .temperature: 2000...25000
        case .tint: -150...150
        case .sharpness, .noise: 0...100
        default: -100...100
        }
    }

    /// Values are rounded to this step, so a saved number is the number on screen.
    public var step: Double {
        switch self {
        case .exposure: 0.05
        case .temperature: 10
        default: 1
        }
    }

    public func clamped(_ value: Double) -> Double {
        guard value.isFinite else { return min(max(0, range.lowerBound), range.upperBound) }
        // Dividing by whole steps keeps 0.15 as 0.15 rather than 0.15000000000000002.
        let steps = (value / step).rounded()
        let rounded = step < 1 ? steps / (1 / step).rounded() : steps * step
        return min(max(rounded, range.lowerBound), range.upperBound)
    }

    /// Temperature moves evenly in mired, the unit in which equal steps look equal.
    public func position(of value: Double) -> Double {
        let value = min(max(value, range.lowerBound), range.upperBound)
        if self == .temperature {
            return (1 / range.lowerBound - 1 / value) / (1 / range.lowerBound - 1 / range.upperBound)
        }
        return (value - range.lowerBound) / (range.upperBound - range.lowerBound)
    }

    public func value(at position: Double) -> Double {
        let position = min(max(position, 0), 1)
        if self == .temperature {
            return clamped(1 / (1 / range.lowerBound - position * (1 / range.lowerBound - 1 / range.upperBound)))
        }
        return clamped(range.lowerBound + position * (range.upperBound - range.lowerBound))
    }
}

/// What the camera recorded, used as the starting value of the settings that have one.
public struct CameraSettings: Equatable, Sendable {
    public var temperature: Double
    public var tint: Double
    public var sharpness: Double
    public var noise: Double
    public init(temperature: Double, tint: Double, sharpness: Double, noise: Double) {
        self.temperature = DevelopSetting.temperature.clamped(temperature)
        self.tint = DevelopSetting.tint.clamped(tint)
        self.sharpness = DevelopSetting.sharpness.clamped(sharpness)
        self.noise = DevelopSetting.noise.clamped(noise)
    }
}

extension DevelopRecipe {
    public func value(of setting: DevelopSetting, camera: CameraSettings) -> Double {
        switch setting {
        case .exposure: exposure
        case .contrast: contrast
        case .highlights: highlights
        case .shadows: shadows
        case .whites: whites
        case .blacks: blacks
        case .vibrance: vibrance
        case .saturation: saturation
        case .temperature: whiteBalance?.temperature ?? camera.temperature
        case .tint: whiteBalance?.tint ?? camera.tint
        case .sharpness: sharpness ?? camera.sharpness
        case .noise: noise ?? camera.noise
        }
    }

    /// Returning a camera value to where it started removes it from the recipe.
    public mutating func set(_ setting: DevelopSetting, to requested: Double, camera: CameraSettings) {
        let value = setting.clamped(requested)
        switch setting {
        case .exposure: exposure = value
        case .contrast: contrast = value
        case .highlights: highlights = value
        case .shadows: shadows = value
        case .whites: whites = value
        case .blacks: blacks = value
        case .vibrance: vibrance = value
        case .saturation: saturation = value
        case .temperature, .tint:
            var balance = whiteBalance ?? WhiteBalance(temperature: camera.temperature, tint: camera.tint)
            if setting == .temperature { balance.temperature = value } else { balance.tint = value }
            let asShot = balance.temperature == camera.temperature && balance.tint == camera.tint
            whiteBalance = asShot ? nil : balance
        case .sharpness: sharpness = value == camera.sharpness ? nil : value
        case .noise: noise = value == camera.noise ? nil : value
        }
    }

    public mutating func reset(_ setting: DevelopSetting, camera: CameraSettings) {
        set(setting, to: DevelopRecipe.neutral.value(of: setting, camera: camera), camera: camera)
    }
}
