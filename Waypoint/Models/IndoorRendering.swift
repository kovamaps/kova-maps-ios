/// Which map draws venue interiors in this version of the app.
///
/// The MapKit version shows Apple's own indoor venues (MapKit draws them for any app); the
/// Mapbox version draws Mapbox's airport floor plans instead. Everything else about indoor maps
/// — places, the directory, gates, floors — is shared code that asks this.
enum IndoorRendering {
    case appleMapKit
    case mapboxAirports

    static let current: IndoorRendering = .mapboxAirports
}
