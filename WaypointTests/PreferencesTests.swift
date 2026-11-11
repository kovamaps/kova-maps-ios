import Foundation
import Testing
@testable import Waypoint

/// Units follow the Profile sheet's choice, and fall back to the phone's region only when it's
/// left on Automatic. Each test gets its own defaults suite so the real app settings are untouched.
struct PreferencesTests {
    private func makeDefaults() -> UserDefaults {
        let name = "PreferencesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    @Test func mapOpensFlatUnless3DIsChosen() {
        let defaults = makeDefaults()
        #expect(!Preferences.prefers3DMap(defaults))
        #expect(MapViewModel.restingPitch(prefers3D: false) == 0)
        defaults.set(true, forKey: Preferences.prefers3DMapKey)
        #expect(Preferences.prefers3DMap(defaults))
        #expect(MapViewModel.restingPitch(prefers3D: true) == MapViewModel.tiltedPitch)
    }

    @Test func nearlyFlatSnapsFlatButARealTiltStays() {
        #expect(MapViewModel.snapsFlat(pitch: 4))
        #expect(!MapViewModel.snapsFlat(pitch: 0))
        #expect(!MapViewModel.snapsFlat(pitch: 30))
    }

    @Test func automaticFollowsTheRegion() {
        let defaults = makeDefaults()
        #expect(Preferences.usesMiles(defaults, locale: Locale(identifier: "en_US")))
        #expect(!Preferences.usesMiles(defaults, locale: Locale(identifier: "fr_FR")))
        #expect(Preferences.usesFahrenheit(defaults, locale: Locale(identifier: "en_US")))
        #expect(!Preferences.usesFahrenheit(defaults, locale: Locale(identifier: "de_DE")))
    }

    @Test func explicitChoiceBeatsTheRegion() {
        let defaults = makeDefaults()
        defaults.set(DistanceUnit.kilometers.rawValue, forKey: Preferences.distanceUnitKey)
        #expect(!Preferences.usesMiles(defaults, locale: Locale(identifier: "en_US")))
        defaults.set(DistanceUnit.miles.rawValue, forKey: Preferences.distanceUnitKey)
        #expect(Preferences.usesMiles(defaults, locale: Locale(identifier: "fr_FR")))

        defaults.set(TemperatureUnit.celsius.rawValue, forKey: Preferences.temperatureUnitKey)
        #expect(!Preferences.usesFahrenheit(defaults, locale: Locale(identifier: "en_US")))
    }

    @Test func unknownStoredValueFallsBackToAutomatic() {
        let defaults = makeDefaults()
        defaults.set("furlongs", forKey: Preferences.distanceUnitKey)
        #expect(Preferences.distanceUnit(defaults) == .automatic)
    }

    @Test func distanceRoundsLikeAppleMaps() {
        #expect(Units.formatDistance(meters: 150, usesMiles: true) == "492 ft")
        #expect(Units.formatDistance(meters: 536, usesMiles: true) == "0.3 mi")
        #expect(Units.formatDistance(meters: 16_093, usesMiles: true) == "10.0 mi")
        #expect(Units.formatDistance(meters: 150, usesMiles: false) == "150 m")
        #expect(Units.formatDistance(meters: 1_340, usesMiles: false) == "1.3 km")
    }

    @Test func speedConvertsAndRejectsInvalidFixes() {
        #expect(Units.speedValue(metersPerSecond: 13.4, usesMiles: true) == 30)
        #expect(Units.speedValue(metersPerSecond: 13.4, usesMiles: false) == 48)
        #expect(Units.speedValue(metersPerSecond: -1, usesMiles: true) == nil)
        #expect(Units.speedValue(metersPerSecond: .nan, usesMiles: false) == nil)
    }
}
