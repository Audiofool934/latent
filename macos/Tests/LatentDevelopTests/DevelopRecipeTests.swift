import Foundation
import LatentDevelop
import Testing

struct DevelopRecipeTests {
    private let camera = CameraSettings(temperature: 5064.979, tint: 10.12, sharpness: 90, noise: 1)

    @Test func savesOnlyWhatChangesThePhoto() throws {
        var recipe = DevelopRecipe()
        recipe.set(.exposure, to: 0.15, camera: camera)
        recipe.set(.tint, to: -4, camera: camera)
        recipe.set(.noise, to: 0, camera: camera)
        let data = try JSONEncoder().encode(recipe)
        let saved = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Double])
        #expect(saved == ["version": 1, "exposure": 0.15, "temperature": 5060, "tint": -4, "noise": 0])
        #expect(try JSONDecoder().decode(DevelopRecipe.self, from: data) == recipe)
    }

    @Test func refusesSettingsFromANewerVersion() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(DevelopRecipe.self, from: Data(#"{"version":2,"exposure":1}"#.utf8))
        }
    }

    @Test(arguments: DevelopSetting.allCases) func resetReturnsEverySettingToTheCameraValue(_ setting: DevelopSetting) {
        let start = DevelopRecipe.neutral.value(of: setting, camera: camera)
        var recipe = DevelopRecipe()
        recipe.set(setting, to: setting.value(at: 0.8), camera: camera)
        #expect(!recipe.isNeutral)
        #expect(recipe.value(of: setting, camera: camera) == setting.value(at: 0.8))
        recipe.reset(setting, camera: camera)
        #expect(recipe.isNeutral)
        #expect(recipe.value(of: setting, camera: camera) == start)
    }

    /// The slider writes a value and reads it back, so a rounding error would make a setting creep.
    @Test(arguments: DevelopSetting.allCases) func sliderPositionsKeepTheirValue(_ setting: DevelopSetting) {
        for step in 0...400 {
            let value = setting.value(at: Double(step) / 400)
            #expect(setting.range.contains(value))
            #expect(setting.value(at: setting.position(of: value)) == value)
        }
        #expect(setting.value(at: -1) == setting.range.lowerBound)
        #expect(setting.value(at: 2) == setting.range.upperBound)
    }
}
