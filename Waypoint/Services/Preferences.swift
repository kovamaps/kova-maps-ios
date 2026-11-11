import Foundation

/// Which unit distances and speeds are shown in. `automatic` follows the phone's region, which is
/// what every screen did before this existed; the other two pin it for people whose phone is set
/// to one system but who think in the other — a US phone driving in Canada, or the reverse.
enum DistanceUnit: String, CaseIterable, Identifiable {
    case automatic, miles, kilometers

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .miles: "Miles"
        case .kilometers: "Kilometers"
        }
    }
}

enum TemperatureUnit: String, CaseIterable, Identifiable {
    case automatic, fahrenheit, celsius

    var id: String { rawValue }

    var title: String {
        switch self {
        case .automatic: "Automatic"
        case .fahrenheit: "°F"
        case .celsius: "°C"
        }
    }
}

/// The settings a person can change from the Profile sheet, and the one place that reads them.
///
/// Stored in `UserDefaults`, not iCloud key-value storage like favorites: units and route options
/// are per-device choices (a phone and an iPad can reasonably differ), and the SwiftUI settings
/// rows bind to the same keys through `@AppStorage`, so a change shows up everywhere on the next
/// render without any extra plumbing.
enum Preferences {
    static let distanceUnitKey = "waypoint.distanceUnit"
    static let temperatureUnitKey = "waypoint.temperatureUnit"
    static let avoidTollsKey = "waypoint.avoidTolls"
    static let avoidHighwaysKey = "waypoint.avoidHighways"
    static let voiceMutedKey = "waypoint.voiceMuted"
    /// The mode the directions card opens in. Apple Maps calls this "Preferred Type of Travel".
    static let preferredTravelModeKey = "waypoint.preferredTravelMode"
    /// The speed-limit sign while driving; Apple Maps and Google Maps both let you hide it.
    static let showsSpeedLimitKey = "waypoint.showsSpeedLimit"
    /// Start a drive north-up instead of heading-up, the Google Maps "Keep map north up" option.
    static let navigationNorthUpKey = "waypoint.navigationNorthUp"
    /// Keep the screen on while navigating, which both apps do and both let you turn off.
    static let keepsScreenAwakeKey = "waypoint.keepsScreenAwake"
    /// Live congestion colours on the roads in Driving mode and during a drive.
    static let showsTrafficKey = "waypoint.showsTraffic"
    static let prefers3DMapKey = "waypoint.prefers3DMap"
    static let speedCameraAlertsKey = "waypoint.speedCameraAlerts"

    /// Toggles that default to on read `true` when nothing was ever stored.
    static func bool(_ key: String, default fallback: Bool, _ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
    }

    static func showsSpeedLimit(_ defaults: UserDefaults = .standard) -> Bool { bool(showsSpeedLimitKey, default: true, defaults) }
    static func navigationNorthUp(_ defaults: UserDefaults = .standard) -> Bool { bool(navigationNorthUpKey, default: false, defaults) }
    /// Whether browsing was last left heading-up (the location button's second tap). North-up
    /// to begin with, as Apple Maps and Google Maps both open; unlike them the choice is kept,
    /// so someone who prefers the way they're going at the top only has to say so once.
    static func browsingHeadingUp(_ defaults: UserDefaults = .standard) -> Bool { bool("browsingHeadingUp", default: false, defaults) }
    static func setBrowsingHeadingUp(_ value: Bool, _ defaults: UserDefaults = .standard) { defaults.set(value, forKey: "browsingHeadingUp") }
    /// Whether the map you browse opens tilted, and goes back to tilted after a trip. Flat to
    /// begin with, as Apple Maps opens; the 2D/3D button still flips it for the moment.
    static func prefers3DMap(_ defaults: UserDefaults = .standard) -> Bool { bool(prefers3DMapKey, default: false, defaults) }
    static func keepsScreenAwake(_ defaults: UserDefaults = .standard) -> Bool { bool(keepsScreenAwakeKey, default: true, defaults) }
    static func showsTraffic(_ defaults: UserDefaults = .standard) -> Bool { bool(showsTrafficKey, default: true, defaults) }
    static func speedCameraAlerts(_ defaults: UserDefaults = .standard) -> Bool { bool(speedCameraAlertsKey, default: true, defaults) }

    static func distanceUnit(_ defaults: UserDefaults = .standard) -> DistanceUnit {
        DistanceUnit(rawValue: defaults.string(forKey: distanceUnitKey) ?? "") ?? .automatic
    }

    static func temperatureUnit(_ defaults: UserDefaults = .standard) -> TemperatureUnit {
        TemperatureUnit(rawValue: defaults.string(forKey: temperatureUnitKey) ?? "") ?? .automatic
    }

    /// Miles and feet (and mph on the speed-limit sign) rather than kilometres and metres.
    static func usesMiles(_ defaults: UserDefaults = .standard, locale: Locale = .current) -> Bool {
        switch distanceUnit(defaults) {
        case .miles: true
        case .kilometers: false
        case .automatic: locale.measurementSystem != .metric
        }
    }

    static func usesFahrenheit(_ defaults: UserDefaults = .standard, locale: Locale = .current) -> Bool {
        switch temperatureUnit(defaults) {
        case .fahrenheit: true
        case .celsius: false
        case .automatic: locale.measurementSystem != .metric
        }
    }
}

/// Distance text in the unit the person chose, with Apple Maps' rounding: feet or metres up
/// close, then miles or kilometres to one decimal.
///
/// Formatting with `.road` usage alone reads a third of a mile as "1,750 ft", where Apple says
/// "0.3 mi" — past about a thousand feet the big number stops being the useful one.
enum Units {
    static func formatDistance(meters: Double, usesMiles: Bool = Preferences.usesMiles()) -> String {
        let metres = Measurement(value: meters, unit: UnitLength.meters)
        // `.asProvided` matters: without it the format style re-converts to whatever unit it
        // thinks the locale wants, which threw away the conversion and handed back "1,748.7 ft"
        // for a distance this deliberately shows as "0.3 mi".
        func format(_ value: Measurement<UnitLength>, fractionDigits: Int) -> String {
            value.formatted(
                .measurement(
                    width: .abbreviated,
                    usage: .asProvided,
                    numberFormatStyle: .number.precision(.fractionLength(fractionDigits))
                )
            )
        }

        guard usesMiles else {
            return meters < 1_000
                ? format(metres, fractionDigits: 0)
                : format(metres.converted(to: .kilometers), fractionDigits: 1)
        }

        let feet = metres.converted(to: .feet)
        return feet.value < 1_000
            ? format(feet, fractionDigits: 0)
            : format(metres.converted(to: .miles), fractionDigits: 1)
    }

    /// The same distance for voice guidance, spelled out ("a quarter mile", "500 feet", "1.2 kilometers")
    /// so the speech engine never reads an abbreviation.
    static func spokenDistance(meters: Double, usesMiles: Bool = Preferences.usesMiles()) -> String {
        let metres = Measurement(value: meters, unit: UnitLength.meters)
        func format(_ value: Measurement<UnitLength>, fractionDigits: Int) -> String {
            value.formatted(.measurement(width: .wide, usage: .asProvided,
                                         numberFormatStyle: .number.precision(.fractionLength(fractionDigits))))
        }
        guard usesMiles else {
            return meters < 1_000
                ? format(Measurement(value: (meters / 10).rounded() * 10, unit: .meters), fractionDigits: 0)
                : format(metres.converted(to: .kilometers), fractionDigits: 1)
        }
        let miles = metres.converted(to: .miles).value
        switch miles {
        case ..<0.19: return format(Measurement(value: (metres.converted(to: .feet).value / 50).rounded() * 50, unit: .feet), fractionDigits: 0)
        case 0.19..<0.375: return "a quarter mile"
        case 0.375..<0.625: return "half a mile"
        case 0.625..<0.875: return "three quarters of a mile"
        default: return format(metres.converted(to: .miles), fractionDigits: miles < 10 ? 1 : 0)
        }
    }

    /// Speed from CoreLocation (m/s) in the display unit, or nil when the fix has no speed.
    static func speedValue(metersPerSecond speed: Double, usesMiles: Bool = Preferences.usesMiles()) -> Int? {
        guard speed.isFinite, speed >= 0 else { return nil }
        return Int((usesMiles ? speed * 2.23694 : speed * 3.6).rounded())
    }
}
