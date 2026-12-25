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

/// How loud spoken guidance is, relative to the phone's volume. Applied as the utterance
/// volume, so it changes the prompts without touching music. Normal is full volume, as every
/// prompt was before this setting; there is no "Louder", since an utterance can't go past full
/// and anything louder is the phone's own volume buttons.
enum VoiceVolume: String, CaseIterable, Identifiable {
    case softer, normal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .softer: "Softer"
        case .normal: "Normal"
        }
    }

    /// `AVSpeechUtterance.volume`, 0...1.
    var utteranceVolume: Float {
        switch self {
        case .softer: 0.55
        case .normal: 1
        }
    }
}

/// The groups the camera alerts are switched on and off by. Each `CameraType` belongs to one.
enum CameraAlertGroup: CaseIterable {
    /// Speed and red-light enforcement, and speed traps drivers report.
    case enforcement
    /// Toll gantries and plazas.
    case tolls
    /// DOT traffic-watch cameras: shown on the map with their live picture, never spoken.
    case trafficCameras

    init(_ type: SpeedCamera.CameraType) {
        switch type {
        case .speedTrap, .redLight, .redLightSpeed, .averageSpeed, .fixedRadar: self = .enforcement
        case .tollGantry, .tollBooth: self = .tolls
        case .trafficCamera: self = .trafficCameras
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
    /// Speed, red-light and average-speed cameras and reported speed traps. The key predates the
    /// toll alerts, so it keeps its name and everyone's earlier choice.
    static let speedCameraAlertsKey = "waypoint.speedCameraAlerts"
    static let tollAlertsKey = "waypoint.tollAlerts"
    static let cameraSwitchesMigratedKey = "waypoint.cameraSwitchesMigrated"
    static let showsTrafficCamerasKey = "waypoint.showsTrafficCameras"
    static let voiceVolumeKey = "waypoint.voiceVolume"
    /// `AVSpeechSynthesisVoice.identifier`, or empty for the phone's own voice for its language.
    static let voiceIdentifierKey = "waypoint.voiceIdentifier"
    /// Pause podcasts and audiobooks while a prompt speaks (music is ducked either way).
    static let pausesSpokenAudioKey = "waypoint.pausesSpokenAudio"
    static let laneGuidanceKey = "waypoint.laneGuidance"
    /// Pull the driving camera back with speed and in for a turn; off holds one distance.
    static let autoZoomKey = "waypoint.autoZoom"
    static let shows3DBuildingsKey = "waypoint.shows3DBuildings"
    static let showsTreesKey = "waypoint.showsTrees"
    /// The car's own speed beside the limit on the CarPlay map.
    static let carShowsSpeedKey = "waypoint.carShowsSpeed"
    static let hapticsKey = "waypoint.haptics"
    /// The next turn as a notification while the app is in the background.
    static let turnNotificationsKey = "waypoint.turnNotifications"
    /// Share Install Count: the hourly check-in sent to Kova Tower (`report_client_hour`) at
    /// launch and on each return to the foreground, and the install id sent with Google proxy calls.
    static let sharesUsageCountKey = "waypoint.sharesUsageCount"
    /// The map type the app opens in, also written whenever the layers card changes it.
    static let mapModeKey = "waypoint.mapMode"
    /// Mapbox's own telemetry switch, the one its (i) attribution menu flips. The SDK observes
    /// this key, so writing it is all it takes.
    static let mapboxTelemetryKey = "MGLMapboxMetricsEnabled"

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
    static func tollAlerts(_ defaults: UserDefaults = .standard) -> Bool { bool(tollAlertsKey, default: true, defaults) }
    static func showsTrafficCameras(_ defaults: UserDefaults = .standard) -> Bool { bool(showsTrafficCamerasKey, default: true, defaults) }

    /// Run once at launch. Before tolls and traffic cameras had their own switches, Speed Camera
    /// Alerts covered every camera. Someone who turned that off gets the two new switches stored
    /// off too, once, so they don't start hearing toll alerts; from then on each switch is its own.
    static func migrate(_ defaults: UserDefaults = .standard) {
        // Recorded on the first launch with these switches, fresh install or not: run again, a
        // new user who later turned speed cameras off would lose tolls they never touched.
        guard !defaults.bool(forKey: cameraSwitchesMigratedKey) else { return }
        if defaults.object(forKey: speedCameraAlertsKey) != nil {
            let old = speedCameraAlerts(defaults)
            for key in [tollAlertsKey, showsTrafficCamerasKey] where defaults.object(forKey: key) == nil {
                defaults.set(old, forKey: key)
            }
        }
        // Marked last, so a launch cut short mid-way finishes the copy next time.
        defaults.set(true, forKey: cameraSwitchesMigratedKey)
    }
    static func pausesSpokenAudio(_ defaults: UserDefaults = .standard) -> Bool { bool(pausesSpokenAudioKey, default: true, defaults) }
    static func laneGuidance(_ defaults: UserDefaults = .standard) -> Bool { bool(laneGuidanceKey, default: true, defaults) }
    static func autoZoom(_ defaults: UserDefaults = .standard) -> Bool { bool(autoZoomKey, default: true, defaults) }
    static func shows3DBuildings(_ defaults: UserDefaults = .standard) -> Bool { bool(shows3DBuildingsKey, default: true, defaults) }
    static func showsTrees(_ defaults: UserDefaults = .standard) -> Bool { bool(showsTreesKey, default: true, defaults) }
    static func carShowsSpeed(_ defaults: UserDefaults = .standard) -> Bool { bool(carShowsSpeedKey, default: true, defaults) }
    static func haptics(_ defaults: UserDefaults = .standard) -> Bool { bool(hapticsKey, default: true, defaults) }
    static func turnNotifications(_ defaults: UserDefaults = .standard) -> Bool { bool(turnNotificationsKey, default: true, defaults) }
    static func sharesUsageCount(_ defaults: UserDefaults = .standard) -> Bool { bool(sharesUsageCountKey, default: true, defaults) }

    static func voiceVolume(_ defaults: UserDefaults = .standard) -> VoiceVolume {
        VoiceVolume(rawValue: defaults.string(forKey: voiceVolumeKey) ?? "") ?? .normal
    }

    /// The chosen voice's identifier, nil for the phone's default.
    static func voiceIdentifier(_ defaults: UserDefaults = .standard) -> String? {
        guard let id = defaults.string(forKey: voiceIdentifierKey), !id.isEmpty else { return nil }
        return id
    }

    static func mapMode(_ defaults: UserDefaults = .standard) -> MapMode {
        MapMode(rawValue: defaults.string(forKey: mapModeKey) ?? "") ?? .explore
    }

    /// Whether a camera of this type is warned about (enforcement, tolls) or drawn at all.
    /// Enforcement (speed and red-light cameras, speed traps) also needs a country where such
    /// warnings are legal (`CameraWarningLaw`); the stored switch is kept for when it is.
    static func alerts(for type: SpeedCamera.CameraType, _ defaults: UserDefaults = .standard,
                       enforcementAllowed: Bool = CameraWarningRegion.enforcementWarningsAllowedNow) -> Bool {
        switch CameraAlertGroup(type) {
        case .enforcement: enforcementAllowed && speedCameraAlerts(defaults)
        case .tolls: tollAlerts(defaults)
        case .trafficCameras: showsTrafficCameras(defaults)
        }
    }

    /// Any camera alert is on, so the cameras along the drive are worth fetching.
    static func anyCameraAlerts(_ defaults: UserDefaults = .standard,
                                enforcementAllowed: Bool = CameraWarningRegion.enforcementWarningsAllowedNow) -> Bool {
        (enforcementAllowed && speedCameraAlerts(defaults)) || tollAlerts(defaults) || showsTrafficCameras(defaults)
    }

    /// Whether drivers' speed-trap reports are shown and spoken. Reporting depends only on the country.
    static func showsSpeedTraps(_ defaults: UserDefaults = .standard,
                                enforcementAllowed: Bool = CameraWarningRegion.enforcementWarningsAllowedNow) -> Bool {
        alerts(for: .speedTrap, defaults, enforcementAllowed: enforcementAllowed)
    }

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
