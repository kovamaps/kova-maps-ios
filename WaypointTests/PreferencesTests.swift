import CoreLocation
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

    /// Nothing stored: every new setting starts where the app behaved before Settings had it.
    @Test func newSettingsDefaultToTheOldBehaviour() {
        let defaults = makeDefaults()
        #expect(Preferences.tollAlerts(defaults))
        #expect(!Preferences.liveCameras(defaults), "a layer somebody asks for")
        #expect(Preferences.pausesSpokenAudio(defaults))
        #expect(Preferences.laneGuidance(defaults))
        #expect(Preferences.autoZoom(defaults))
        #expect(Preferences.shows3DBuildings(defaults))
        #expect(Preferences.showsTrees(defaults))
        #expect(Preferences.carShowsSpeed(defaults))
        #expect(Preferences.haptics(defaults))
        #expect(Preferences.turnNotifications(defaults))
        #expect(Preferences.sharesUsageCount(defaults))
        #expect(Preferences.voiceVolume(defaults) == .normal)
        #expect(Preferences.voiceIdentifier(defaults) == nil)
        #expect(Preferences.mapMode(defaults) == .explore)
    }

    @Test func storedChoicesAreRead() {
        let defaults = makeDefaults()
        for key in [Preferences.tollAlertsKey, Preferences.laneGuidanceKey, Preferences.autoZoomKey,
                    Preferences.showsTreesKey, Preferences.hapticsKey, Preferences.sharesUsageCountKey] {
            defaults.set(false, forKey: key)
        }
        #expect(!Preferences.tollAlerts(defaults))
        #expect(!Preferences.laneGuidance(defaults))
        #expect(!Preferences.autoZoom(defaults))
        #expect(!Preferences.showsTrees(defaults))
        #expect(!Preferences.haptics(defaults))
        #expect(!Preferences.sharesUsageCount(defaults))
        defaults.set(VoiceVolume.softer.rawValue, forKey: Preferences.voiceVolumeKey)
        #expect(Preferences.voiceVolume(defaults) == .softer)
        defaults.set("", forKey: Preferences.voiceIdentifierKey)
        #expect(Preferences.voiceIdentifier(defaults) == nil)
        defaults.set("com.apple.voice.compact.en-US.Samantha", forKey: Preferences.voiceIdentifierKey)
        #expect(Preferences.voiceIdentifier(defaults) == "com.apple.voice.compact.en-US.Samantha")
        defaults.set(MapMode.satellite.rawValue, forKey: Preferences.mapModeKey)
        #expect(Preferences.mapMode(defaults) == .satellite)
        defaults.set("loudest", forKey: Preferences.voiceVolumeKey)
        #expect(Preferences.voiceVolume(defaults) == .normal)
    }

    /// The keys people already have choices stored under must never change.
    @Test func existingKeysKeepTheirNames() {
        #expect(Preferences.speedCameraAlertsKey == "waypoint.speedCameraAlerts")
        #expect(Preferences.voiceMutedKey == "waypoint.voiceMuted")
        #expect(Preferences.showsTrafficKey == "waypoint.showsTraffic")
        #expect(Preferences.mapModeKey == "waypoint.mapMode")
        #expect(Preferences.navigationNorthUpKey == "waypoint.navigationNorthUp")
        #expect(MapLook.storageKey == "waypoint.mapLook")
        #expect(CarScreenDetail.key == "waypoint.carScreenDetail")
    }

    /// Someone who switched camera alerts off before tolls had their own switch keeps silence:
    /// the launch migration stores the new switches off, once.
    @Test func migrationCarriesTheOldCameraOptOut() {
        let defaults = makeDefaults()
        defaults.set(false, forKey: Preferences.speedCameraAlertsKey)
        Preferences.migrate(defaults)
        #expect(!Preferences.tollAlerts(defaults))
        #expect(!Preferences.anyCameraAlerts(defaults))
        // From then on each switch is its own: cameras back on doesn't bring tolls with it.
        defaults.set(true, forKey: Preferences.speedCameraAlertsKey)
        Preferences.migrate(defaults)
        #expect(!Preferences.tollAlerts(defaults))
        defaults.removeObject(forKey: Preferences.tollAlertsKey)
        Preferences.migrate(defaults)
        #expect(Preferences.tollAlerts(defaults), "the migration runs only once")
        defaults.set(true, forKey: Preferences.tollAlertsKey)
        defaults.set(false, forKey: Preferences.speedCameraAlertsKey)
        #expect(Preferences.tollAlerts(defaults))
    }

    @Test func migrationLeavesNewUsersAndExplicitChoicesAlone() {
        let fresh = makeDefaults()
        Preferences.migrate(fresh)
        #expect(fresh.object(forKey: Preferences.tollAlertsKey) == nil)
        #expect(Preferences.tollAlerts(fresh))
        // A new user who later turns speed cameras off keeps the tolls they never touched.
        fresh.set(false, forKey: Preferences.speedCameraAlertsKey)
        Preferences.migrate(fresh)
        #expect(Preferences.tollAlerts(fresh))
        let chosen = makeDefaults()
        chosen.set(false, forKey: Preferences.speedCameraAlertsKey)
        chosen.set(true, forKey: Preferences.tollAlertsKey)
        Preferences.migrate(chosen)
        #expect(Preferences.tollAlerts(chosen))
    }

    /// The New York pins were on unless turned off; whatever was stored for them, the layer that
    /// took their place starts off.
    @Test func liveCamerasStartOffForEveryone() {
        let defaults = makeDefaults()
        defaults.set(true, forKey: "waypoint.showsTrafficCameras")
        Preferences.migrate(defaults)
        #expect(!Preferences.liveCameras(defaults))
        #expect(Preferences.bool(Preferences.liveCamerasFoldedKey, default: true, defaults))
    }

    @Test func eachCameraTypeFollowsItsGroupsSwitch() {
        let defaults = makeDefaults()
        #expect(SpeedCamera.CameraType.allCases.allSatisfy { Preferences.alerts(for: $0, defaults, enforcementAllowed: true) })
        defaults.set(false, forKey: Preferences.tollAlertsKey)
        #expect(!Preferences.alerts(for: .tollGantry, defaults, enforcementAllowed: true))
        #expect(!Preferences.alerts(for: .tollBooth, defaults, enforcementAllowed: true))
        #expect(Preferences.alerts(for: .redLight, defaults, enforcementAllowed: true))
        defaults.set(false, forKey: Preferences.speedCameraAlertsKey)
        #expect(!Preferences.alerts(for: .speedTrap, defaults, enforcementAllowed: true))
        #expect(!Preferences.alerts(for: .averageSpeed, defaults, enforcementAllowed: true))
        #expect(!Preferences.anyCameraAlerts(defaults, enforcementAllowed: true))
    }

    /// Where camera warnings are illegal, enforcement is off whatever the stored switch says;
    /// tolls keep their own switch, and the stored choice is untouched.
    @Test func enforcementAlertsNeedALegalCountry() {
        let defaults = makeDefaults()
        for type in SpeedCamera.CameraType.allCases {
            let expected = CameraAlertGroup(type) != .enforcement
            #expect(Preferences.alerts(for: type, defaults, enforcementAllowed: false) == expected, "\(type)")
        }
        #expect(!Preferences.showsSpeedTraps(defaults, enforcementAllowed: false))
        #expect(Preferences.showsSpeedTraps(defaults, enforcementAllowed: true))
        #expect(Preferences.speedCameraAlerts(defaults), "the stored choice is kept for a legal country")
        defaults.set(false, forKey: Preferences.tollAlertsKey)
        #expect(Preferences.anyCameraAlerts(defaults, enforcementAllowed: true))
        #expect(!Preferences.anyCameraAlerts(defaults, enforcementAllowed: false))
    }

    @Test func voiceVolumeStepsUpAndAudioPausingIsOptional() {
        #expect(VoiceVolume.softer.utteranceVolume < VoiceVolume.normal.utteranceVolume)
        // Normal is the full volume every prompt had before the setting existed.
        #expect(Preferences.voiceVolume(makeDefaults()).utteranceVolume == 1)
        #expect(VoiceGuidanceService.sessionOptions(pausesSpokenAudio: true).contains(.interruptSpokenAudioAndMixWithOthers))
        #expect(!VoiceGuidanceService.sessionOptions(pausesSpokenAudio: false).contains(.interruptSpokenAudioAndMixWithOthers))
        #expect(VoiceGuidanceService.sessionOptions(pausesSpokenAudio: false).contains(.duckOthers))
    }

    @Test func clearCacheTouchesOnlyTheAppsOwnCaches() {
        #expect(CacheMaintenance.isOwnCache("waypoint-cache-places.json"))
        #expect(CacheMaintenance.isOwnCache("waypoint-photos"))
        #expect(!CacheMaintenance.isOwnCache("com.mapbox.offline"))
        #expect(!CacheMaintenance.isOwnCache("waypoint-cache-notes.txt"))
    }

    /// Settings' Download Map Area: a rotated view's four corners all count, and a view across
    /// the antimeridian gives one valid box rather than one with east before west.
    @Test func visibleBoundsTakeEveryCornerAndCrossTheAntimeridian() {
        func near(_ a: Double?, _ b: Double) -> Bool { abs((a ?? .nan) - b) < 1e-9 }
        let rotated = [CLLocationCoordinate2D(latitude: 40.80, longitude: -73.95),
                       CLLocationCoordinate2D(latitude: 40.75, longitude: -73.90),
                       CLLocationCoordinate2D(latitude: 40.70, longitude: -74.00),
                       CLLocationCoordinate2D(latitude: 40.72, longitude: -74.05)]
        let box = OfflineMapBounds.visible(corners: rotated, center: CLLocationCoordinate2D(latitude: 40.75, longitude: -73.97))
        #expect(near(box?.south, 40.70) && near(box?.north, 40.80))
        #expect(near(box?.west, -74.05) && near(box?.east, -73.90))

        let fiji = [CLLocationCoordinate2D(latitude: -17, longitude: 179.5),
                    CLLocationCoordinate2D(latitude: -17, longitude: -179.5),
                    CLLocationCoordinate2D(latitude: -18, longitude: 179.5),
                    CLLocationCoordinate2D(latitude: -18, longitude: -179.5)]
        let wrapped = OfflineMapBounds.visible(corners: fiji, center: CLLocationCoordinate2D(latitude: -17.5, longitude: 180))
        #expect(wrapped?.isValid == true)
        #expect(near((wrapped?.east ?? 0) - (wrapped?.west ?? 0), 1))

        // A zoomed-out view through Greenwich is not mistaken for one across the antimeridian.
        let world = [CLLocationCoordinate2D(latitude: 60, longitude: -100),
                     CLLocationCoordinate2D(latitude: 60, longitude: 100),
                     CLLocationCoordinate2D(latitude: -20, longitude: -100),
                     CLLocationCoordinate2D(latitude: -20, longitude: 100)]
        let greenwich = OfflineMapBounds.visible(corners: world, center: CLLocationCoordinate2D(latitude: 20, longitude: 0))
        #expect(near(greenwich?.west, -100) && near(greenwich?.east, 100))

        // Centred at 95°E, edges at 5°W and 165°W: 200° wide across ±180, kept, not dropped.
        let wide = [CLLocationCoordinate2D(latitude: 50, longitude: -5),
                    CLLocationCoordinate2D(latitude: 50, longitude: -165),
                    CLLocationCoordinate2D(latitude: 0, longitude: -5),
                    CLLocationCoordinate2D(latitude: 0, longitude: -165)]
        let pacific = OfflineMapBounds.visible(corners: wide, center: CLLocationCoordinate2D(latitude: 25, longitude: 95))
        #expect(pacific?.isValid == true)
        #expect(near((pacific?.east ?? 0) - (pacific?.west ?? 0), 200))
        #expect(pacific.map { $0.clamped.contains(CLLocationCoordinate2D(latitude: 25, longitude: 95)) } == true)
    }

    @Test func clearCacheJudgesLeftoversByContent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let empty = dir.appendingPathComponent("waypoint-cache-a.json")
        try Data("{}".utf8).write(to: empty)
        let full = dir.appendingPathComponent("waypoint-cache-b.json")
        try Data(#"{"k":1}"#.utf8).write(to: full)
        #expect(CacheMaintenance.isEmptyRemnant(empty))
        #expect(!CacheMaintenance.isEmptyRemnant(full))
        #expect(CacheMaintenance.isEmptyRemnant(dir.appendingPathComponent("missing.json")))
    }

    /// The size after a clear is measured with the same URL as before it; a `URL` keeps the
    /// resource values it read, so without a fresh read the row would show the old size.
    @Test func cacheSizeIsReadFreshEachTime() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("waypoint-cache-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data((0..<(256 * 1024)).map { _ in UInt8.random(in: 0...255) }).write(to: file)
        let before = CacheMaintenance.directorySize(file)
        #expect(before >= 256 * 1024)
        try Data("{}".utf8).write(to: file)
        #expect(CacheMaintenance.directorySize(file) < before)
    }
}
