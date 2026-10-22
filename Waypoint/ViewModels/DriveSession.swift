import CoreLocation
import Observation
import OSLog
import SwiftUI
import UIKit

/// The drive screen's preferences, kept across launches.
@Observable
@MainActor
final class DriveSettings {
    var showsCoverageCones: Bool {
        didSet { defaults.set(showsCoverageCones, forKey: Keys.cones) }
    }
    var alertHapticsEnabled: Bool {
        didSet { defaults.set(alertHapticsEnabled, forKey: Keys.haptics) }
    }
    /// Which kinds of camera are drawn and alerted on.
    var enabledTypes: Set<SpeedCamera.CameraType> {
        didSet { defaults.set(enabledTypes.map(\.rawValue), forKey: Keys.types) }
    }

    private let defaults: UserDefaults

    private enum Keys {
        static let cones = "drive.showsCoverageCones"
        static let haptics = "drive.alertHapticsEnabled"
        static let types = "drive.enabledCameraTypes"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        showsCoverageCones = defaults.object(forKey: Keys.cones) as? Bool ?? true
        alertHapticsEnabled = defaults.object(forKey: Keys.haptics) as? Bool ?? true
        if let raw = defaults.stringArray(forKey: Keys.types) {
            enabledTypes = Set(raw.compactMap(SpeedCamera.CameraType.init(rawValue:)))
        } else {
            enabledTypes = Set(SpeedCamera.CameraType.allCases)
        }
    }

    func isEnabled(_ type: SpeedCamera.CameraType) -> Binding<Bool> {
        Binding(
            get: { self.enabledTypes.contains(type) },
            set: { isOn in
                if isOn { self.enabledTypes.insert(type) } else { self.enabledTypes.remove(type) }
            }
        )
    }
}

/// Everything live about a drive that isn't the camera: where the car is, how fast it's going,
/// what the posted limit is, and which speed camera (if any) it's heading into.
@Observable
@MainActor
final class DriveSession {
    let location = LocationManager()
    let cameras: SpeedCameraService
    let speedLimit = SpeedLimitService()
    let settings: DriveSettings

    private(set) var alert: SpeedCameraAlert?
    /// The scripted car's position while a demo drive runs; nil the rest of the time.
    private(set) var demoFix: CLLocation?
    private var demoTask: Task<Void, Never>?

    init(cameras: SpeedCameraService = SpeedCameraService(), settings: DriveSettings = DriveSettings()) {
        self.cameras = cameras
        self.settings = settings
    }

    var authorization: CLAuthorizationStatus { location.authorizationStatus }

    var isLocationDenied: Bool {
        !isDemoDriving && (authorization == .denied || authorization == .restricted)
    }

    var isDemoDriving: Bool { demoFix != nil }

    /// Where the car is: the demo car while one is driving, the GPS otherwise. Everything on the
    /// drive screen reads this, so a demo drives the map, alerts and HUD exactly as a real fix would.
    var fix: CLLocation? { demoFix ?? location.currentLocation }

    /// The phone's compass is no use to a scripted car; nil makes heading-follow use its course.
    var compassHeading: Double? { isDemoDriving ? nil : location.currentHeading }

    /// Cameras the settings allow, for both drawing and alerting — a type switched off in
    /// settings shouldn't still buzz the phone.
    var visibleCameras: [SpeedCamera] {
        cameras.cameras.filter { settings.enabledTypes.contains($0.type) }
    }

    var usesMiles: Bool { Locale.current.measurementSystem != .metric }
    var speedUnit: String { usesMiles ? "mph" : "km/h" }

    /// Nil when CoreLocation has no valid speed (it reports -1 for that), rather than a zero that
    /// would claim the car is parked.
    var currentSpeed: Int? {
        guard let speed = fix?.speed, speed >= 0 else { return nil }
        return Int((usesMiles ? speed * 2.23694 : speed * 3.6).rounded())
    }

    var isOverSpeedLimit: Bool {
        guard let speed = currentSpeed, let limit = speedLimit.display?.value else { return false }
        return speed > limit
    }

    /// Streams location until the calling task is cancelled — tie it to the screen's `.task` so
    /// leaving the drive screen stops the GPS with it.
    func run() async {
        if location.authorizationStatus == .notDetermined {
            location.requestPermission()
        }
        // Automotive profile: road snapping helps in a car, and this screen is only for one.
        location.setProfile(.driving)
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = false }

        await location.startUpdating { [weak self] fix in
            // Real fixes wait while a demo drives, or the two would fight over the map.
            guard self?.isDemoDriving == false else { return }
            self?.handle(fix)
        }
        stopDemoDrive()
    }

    // MARK: Demo drive

    /// Drives through the nearest loaded camera. False when there's none to drive to.
    @discardableResult
    func startDemoDrive(near center: CLLocationCoordinate2D?) -> Bool {
        guard let origin = fix?.coordinate ?? center,
              let camera = DemoDrive.pickCamera(near: origin, from: visibleCameras) else { return false }
        stopDemoDrive()
        let route = DemoDrive.route(through: camera)
        Logger.speedCameras.info("Demo drive through \(camera.type.rawValue), \(route.count) fixes")
        demoTask = Task { [weak self] in
            for fix in route {
                guard let self, !Task.isCancelled else { return }
                self.demoFix = fix
                self.handle(fix)
                try? await Task.sleep(for: DemoDrive.interval)
            }
            self?.stopDemoDrive()
        }
        return true
    }

    func stopDemoDrive() {
        demoTask?.cancel()
        demoTask = nil
        guard demoFix != nil else { return }
        demoFix = nil
        alert = nil
        if let real = location.currentLocation { updateAlert(for: real) }
    }

    private func handle(_ fix: CLLocation) {
        cameras.refresh(around: fix.coordinate)
        cameras.pruneExpiredReports()
        Task { await speedLimit.refreshIfNeeded(at: fix) }
        updateAlert(for: fix)
    }

    /// Re-run when the settings change, so switching a type off clears its alert immediately
    /// instead of on the next fix.
    func reevaluate() {
        guard let fix else { return }
        updateAlert(for: fix)
    }

    private func updateAlert(for fix: CLLocation) {
        let next = SpeedCameraAlertEvaluator.evaluate(location: fix, cameras: visibleCameras)
        defer { alert = next }
        guard settings.alertHapticsEnabled, let next else { return }
        // Buzz on a new camera or an escalation only. Buzzing on every fix while the same alert
        // stands would be the fastest way to get alerts switched off.
        let isNewCamera = next.camera.id != alert?.camera.id
        let escalated = next.camera.id == alert?.camera.id && next.level > (alert?.level ?? .approaching)
        if isNewCamera || escalated {
            Haptics.warning()
            Logger.speedCameras.info("Alert: \(next.camera.type.rawValue) \(Int(next.distanceMeters))m")
        }
    }

    func reportSpeedTrap() {
        guard let fix else { return }
        cameras.reportSpeedTrap(at: fix)
        Haptics.success()
        updateAlert(for: fix)
    }

    /// "350 ft" / "120 m" — the units a driver reads on road signs.
    func formattedDistance(_ meters: Double) -> String {
        let formatter = MeasurementFormatter()
        formatter.unitOptions = .providedUnit
        formatter.unitStyle = .medium
        let measurement = Measurement(value: max(meters, 0), unit: UnitLength.meters)
        // Rounded to tens: "340 ft" is readable at a glance, "337 ft" is false precision off a
        // GPS fix that's only good to a few metres anyway.
        let near = usesMiles ? measurement.converted(to: .feet) : measurement
        if near.value < 1_000 {
            formatter.numberFormatter.maximumFractionDigits = 0
            return formatter.string(from: Measurement(value: (near.value / 10).rounded() * 10, unit: near.unit))
        }
        formatter.numberFormatter.maximumFractionDigits = 1
        return formatter.string(from: measurement.converted(to: usesMiles ? .miles : .kilometers))
    }
}
