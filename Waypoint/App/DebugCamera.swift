#if DEBUG
import MapboxMaps

/// `-WaypointDebugCamera lat,lon,zoom[,pitch]` opens the map on that spot at that zoom, a moment after
/// it loads: for screenshots that compare the same view at the same zoom across builds.
enum DebugCamera {
    static var options: CameraOptions? {
        guard let text = UserDefaults.standard.string(forKey: "WaypointDebugCamera") else { return nil }
        let parts = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 3 || parts.count == 4 else { return nil }
        return CameraOptions(center: CLLocationCoordinate2D(latitude: parts[0], longitude: parts[1]),
                             zoom: parts[2], bearing: 0, pitch: parts.count == 4 ? parts[3] : 0)
    }
}
#endif
