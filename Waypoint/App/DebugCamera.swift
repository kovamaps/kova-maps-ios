#if DEBUG
import CoreLocation
import Foundation

/// `-WaypointDebugCamera "lat,lon,distance"` opens the map at a fixed spot, so a venue can be
/// checked from `simctl launch` without the camera wandering off to follow the dot. A fourth
/// value tilts the map, which is the only way trees are drawn. Written `z16.5`, the third value
/// is a Mapbox zoom instead of metres, for screenshots that compare one view across builds; the
/// map applies that itself as it loads (`MapboxMapSurface`), where it knows its own size.
struct DebugCamera {
    let coordinate: CLLocationCoordinate2D
    /// Metres from the camera to the ground, or nil when given as a zoom.
    let distance: Double?
    let zoom: Double?
    let pitch: Double

    static var launch: DebugCamera? { parse(UserDefaults.standard.string(forKey: "WaypointDebugCamera")) }

    /// Nil unless every value is there and in range.
    static func parse(_ raw: String?) -> DebugCamera? {
        guard let raw else { return nil }
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard parts.count == 3 || parts.count == 4,
              let latitude = Double(parts[0]), let longitude = Double(parts[1]),
              latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180 else { return nil }
        var distance: Double?, zoom: Double?
        if parts[2].lowercased().hasPrefix("z") {
            guard let value = Double(parts[2].dropFirst()), value.isFinite, (0...22).contains(value) else { return nil }
            zoom = value
        } else {
            guard let value = Double(parts[2]), value.isFinite, (1...40_000_000).contains(value) else { return nil }
            distance = value
        }
        var pitch = 0.0
        if parts.count == 4 {
            guard let value = Double(parts[3]), value.isFinite, (0...85).contains(value) else { return nil }
            pitch = value
        }
        return DebugCamera(coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                           distance: distance, zoom: zoom, pitch: pitch)
    }
}
#endif
