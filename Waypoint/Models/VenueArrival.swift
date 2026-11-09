import CoreLocation

/// Apple Maps opens straight onto the floor plan when you're standing in a venue it has mapped:
/// the camera drops to you at a zoom where the rooms read, and the floor button shows the floor
/// you're on. This decides when to do the same, once per visit, and never against a camera the
/// person has taken hold of.
struct VenueArrival {
    /// Close enough that shops and gates have names, far enough to see the concourse you're in.
    static let cameraDistance = 420.0
    /// A fix vaguer than this could be the car park or the highway outside.
    static let maximumAccuracy = 250.0
    /// How near a terminal the map found by itself (not in the directory) counts as inside it.
    static let structureReach = 600.0

    /// The venue already opened this visit; cleared on leaving so the next visit opens again.
    private(set) var presented: String?

    /// The venue to fly into for this fix, or nil when there's nothing new to show.
    mutating func venueToPresent(at location: CLLocation, venue: KnownVenue?, cameraIsFree: Bool) -> KnownVenue? {
        guard location.horizontalAccuracy >= 0, location.horizontalAccuracy <= Self.maximumAccuracy else { return nil }
        guard let venue else {
            presented = nil
            return nil
        }
        guard venue.name != presented, cameraIsFree else { return nil }
        presented = venue.name
        return venue
    }

    /// The venue the person is standing in: a listed one, else an airport building the map
    /// found on its own that they're within reach of.
    static func venue(at coordinate: CLLocationCoordinate2D, listed: [KnownVenue], found: KnownVenue?) -> KnownVenue? {
        if let venue = KnownVenue.at(coordinate, in: listed) { return venue }
        guard let found else { return nil }
        let here = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let centre = CLLocation(latitude: found.center.latitude, longitude: found.center.longitude)
        return here.distance(from: centre) <= structureReach ? found : nil
    }

    /// Core Location counts floors from 0 at the ground; floor buttons in US venues count from 1,
    /// with basements negative either way.
    static func pickerValue(forDeviceFloor level: Int) -> Double {
        Double(level >= 0 ? level + 1 : level)
    }
}

/// Moves the floor picker when the phone changes floors, and only then, so a floor picked by
/// hand stays until you actually take the escalator.
struct DeviceFloorFollower {
    private var last: Int?

    /// The picker value to switch to, or nil when the device floor hasn't changed or the venue
    /// has no such floor.
    mutating func floorToSelect(deviceFloor: Int?, available: [Double], groundIsZero: Bool = false) -> Double? {
        guard let deviceFloor else { last = nil; return nil }
        guard deviceFloor != last else { return nil }
        let value = groundIsZero ? Double(deviceFloor) : VenueArrival.pickerValue(forDeviceFloor: deviceFloor)
        guard available.contains(value) else { return nil }
        last = deviceFloor
        return value
    }
}
