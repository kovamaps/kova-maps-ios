import CoreLocation
import Foundation

/// A camera the phone's map showed: where, how close, and which way it faced.
struct RememberedMapCamera: Codable, Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    var zoom: Double
    var bearing: Double = 0
    var pitch: Double = 0

    var center: CLLocationCoordinate2D { CLLocationCoordinate2D(latitude: latitude, longitude: longitude) }

    init(center: CLLocationCoordinate2D, zoom: Double, bearing: Double = 0, pitch: Double = 0) {
        latitude = center.latitude
        longitude = center.longitude
        self.zoom = zoom
        self.bearing = bearing
        self.pitch = pitch
    }

    /// Heading and tilt may be missing from a stored value; it still opens, flat.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        latitude = try container.decode(Double.self, forKey: .latitude)
        longitude = try container.decode(Double.self, forKey: .longitude)
        zoom = try container.decode(Double.self, forKey: .zoom)
        bearing = try container.decodeIfPresent(Double.self, forKey: .bearing) ?? 0
        pitch = try container.decodeIfPresent(Double.self, forKey: .pitch) ?? 0
    }

    /// Only a real place on Earth at a zoom the map can draw. A decoded value is from an older
    /// build or a damaged store until it passes this.
    var isUsable: Bool {
        CLLocationCoordinate2DIsValid(center) && !(latitude == 0 && longitude == 0)
            && zoom.isFinite && zoom >= 0 && zoom <= 22 && bearing.isFinite && pitch.isFinite
    }
}

/// Where a newly built phone map opens. The map view is built afresh more than once in a run
/// (the car hands it back after a trip), and Mapbox only takes a starting camera when the view
/// is made. A map built before the first fix opened over lower
/// Manhattan whoever you were; this keeps that for the very first launch with no location at all.
enum MapStartingCamera {
    /// Lower Manhattan: only when nothing else is known.
    static let fallback = RememberedMapCamera(center: CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.006), zoom: 13)
    /// Street level around the dot, as the first fix frames it.
    static let locationZoom: Double = 15

    /// In order: the camera the screen has already asked for (what the new map would be moved
    /// to as soon as it loads), the live dot, what this run's map last showed, the phone's last
    /// known location, the camera the last run ended on, and only then the fallback. The dot
    /// comes before this run's camera: when the car hands the map back after a trip, that
    /// camera is from before the trip (the car's map never writes it), and the phone opened at
    /// the trip's start. Location and persisted starts open flat; the others keep their tilt.
    /// The later sources are only asked for when the earlier ones have nothing.
    static func resolve(commanded: RememberedMapCamera? = nil,
                        puck: CLLocationCoordinate2D?,
                        session: RememberedMapCamera?,
                        lastKnownLocation: @autoclosure () -> CLLocationCoordinate2D?,
                        persisted: @autoclosure () -> RememberedMapCamera?) -> RememberedMapCamera {
        if let commanded, commanded.isUsable { return commanded }
        if let puck, let start = located(puck) { return start }
        if let session, session.isUsable { return session }
        if let known = lastKnownLocation(), let start = located(known) { return start }
        if var persisted = persisted(), persisted.isUsable {
            persisted.bearing = 0
            persisted.pitch = 0
            return persisted
        }
        return fallback
    }

    /// The fallback as the map reports it back, which may differ from it in the last bits.
    static func isFallback(_ camera: RememberedMapCamera) -> Bool {
        abs(camera.latitude - fallback.latitude) < 1e-6 && abs(camera.longitude - fallback.longitude) < 1e-6
            && abs(camera.zoom - fallback.zoom) < 1e-3 && abs(camera.bearing) < 1e-3 && abs(camera.pitch) < 1e-3
    }

    private static func located(_ coordinate: CLLocationCoordinate2D) -> RememberedMapCamera? {
        let camera = RememberedMapCamera(center: coordinate, zoom: locationZoom)
        return camera.isUsable ? camera : nil
    }
}

/// The phone map's last settled camera, kept outside the map view so a rebuilt map (or the next
/// launch) can open where the last one was. Written at each idle, which is when the camera has
/// stopped moving; never during a gesture or a glide.
@MainActor
enum MapCameraMemory {
    static let storageKey = "WaypointLastMapCamera"

    /// This run's latest camera. Nil until the map has gone idle once.
    private(set) static var session: RememberedMapCamera?

    static func remember(_ camera: RememberedMapCamera, defaults: UserDefaults = .standard) {
        // The fallback untouched is not a place anyone chose: kept, a map rebuilt later with no
        // fix would pick it over the phone's last known location.
        guard camera.isUsable, camera != session, !MapStartingCamera.isFallback(camera) else { return }
        session = camera
        if let data = try? JSONEncoder().encode(camera) { defaults.set(data, forKey: storageKey) }
    }

    /// The camera the last run ended on, if it left one.
    static func persisted(defaults: UserDefaults = .standard) -> RememberedMapCamera? {
        guard let data = defaults.data(forKey: storageKey),
              let camera = try? JSONDecoder().decode(RememberedMapCamera.self, from: data),
              camera.isUsable else { return nil }
        return camera
    }

    /// The location the system last had for this app, without waiting for a fix. Asked once;
    /// only needed when a map is built before the first fix.
    static var lastKnownLocation: CLLocationCoordinate2D? { LastKnownLocation.current?.coordinate }

    static func startingCamera(commanded: RememberedMapCamera?, puck: CLLocationCoordinate2D?) -> RememberedMapCamera {
        MapStartingCamera.resolve(commanded: commanded, puck: puck, session: session,
                                  lastKnownLocation: lastKnownLocation, persisted: persisted())
    }

    #if DEBUG
    static func resetSessionForTesting() { session = nil }
    #endif
}

/// The fix Core Location already has for this app, read from one manager that never starts
/// updates. Views that only label distances ("0.4 mi") read this instead of building a
/// `CLLocationManager` per read: Discover's body built up to four on every evaluation.
@MainActor
enum LastKnownLocation {
    private static var manager: CLLocationManager?
    /// Tests: how many managers have been built (one at most, ever).
    private(set) static var managersBuilt = 0

    static var current: CLLocation? {
        if manager == nil {
            manager = CLLocationManager()
            managersBuilt += 1
        }
        return manager?.location
    }
}
