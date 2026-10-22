import Foundation
import CoreLocation
import Observation

@MainActor
@Observable
public final class LocationManager: NSObject {
    public private(set) var authorizationStatus: CLAuthorizationStatus = .notDetermined
    public private(set) var currentLocation: CLLocation?
    public private(set) var currentHeadingDegrees: Double = 0.0
    public private(set) var speedMps: Double = 0.0
    public private(set) var isSimulatingDrive: Bool = false

    private let clManager = CLLocationManager()
    private var simulationTask: Task<Void, Never>?

    public override init() {
        super.init()
        clManager.delegate = self
        clManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        clManager.distanceFilter = 2.0
        clManager.headingFilter = 2.0
        authorizationStatus = clManager.authorizationStatus
    }

    public func requestWhenInUsePermission() {
        if clManager.authorizationStatus == .notDetermined {
            clManager.requestWhenInUseAuthorization()
        } else if isAuthorized {
            startLiveUpdates()
        }
    }

    public var isAuthorized: Bool {
        authorizationStatus == .authorizedWhenInUse || authorizationStatus == .authorizedAlways
    }

    public var isDeniedOrRestricted: Bool {
        authorizationStatus == .denied || authorizationStatus == .restricted
    }

    public func startLiveUpdates() {
        guard !isSimulatingDrive else { return }
        clManager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() {
            clManager.startUpdatingHeading()
        }
    }

    public func stopLiveUpdates() {
        clManager.stopUpdatingLocation()
        clManager.stopUpdatingHeading()
    }

    /// Built-in route simulator for testing in Xcode Simulator without GPX setup.
    /// Drives North along Manhattan's West Side Highway (12th Ave) toward a demo camera at ~180° (pointing South).
    public func toggleSimulatedDrive(around startCoord: CLLocationCoordinate2D? = nil) {
        if isSimulatingDrive {
            simulationTask?.cancel()
            simulationTask = nil
            isSimulatingDrive = false
            if isAuthorized {
                startLiveUpdates()
            }
            return
        }

        stopLiveUpdates()
        isSimulatingDrive = true

        let base = startCoord ?? CLLocationCoordinate2D(latitude: 40.7580, longitude: -74.0020)
        let heading: Double = 28.0 // Driving NNE along the avenue
        let simulatedSpeedMps: Double = 16.5 // ~59 km/h / 37 mph

        simulationTask = Task { [weak self] in
            var currentCoord = base
            while !Task.isCancelled {
                guard let self else { return }
                let loc = CLLocation(
                    coordinate: currentCoord,
                    altitude: 8.0,
                    horizontalAccuracy: 4.0,
                    verticalAccuracy: 4.0,
                    course: heading,
                    speed: simulatedSpeedMps,
                    timestamp: Date()
                )
                self.currentLocation = loc
                self.currentHeadingDegrees = heading
                self.speedMps = simulatedSpeedMps

                try? await Task.sleep(for: .milliseconds(250))
                currentCoord = ConeGeometry.destinationCoordinate(
                    from: currentCoord,
                    bearingDegrees: heading,
                    distanceMeters: simulatedSpeedMps * 0.25
                )
            }
        }
    }
}

extension LocationManager: @preconcurrency CLLocationManagerDelegate {
    public func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorizationStatus = manager.authorizationStatus
        if isAuthorized && !isSimulatingDrive {
            startLiveUpdates()
        }
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard !isSimulatingDrive, let latest = locations.last else { return }
        currentLocation = latest
        speedMps = max(0.0, latest.speed)
        if latest.course >= 0 {
            currentHeadingDegrees = latest.course
        }
    }

    public func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard !isSimulatingDrive else { return }
        if newHeading.trueHeading >= 0 {
            currentHeadingDegrees = newHeading.trueHeading
        } else {
            currentHeadingDegrees = newHeading.magneticHeading
        }
    }
}
