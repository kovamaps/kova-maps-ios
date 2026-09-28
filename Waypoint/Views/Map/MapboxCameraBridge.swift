import CoreLocation
import MapKit
import MapboxMaps
import SwiftUI

/// Translates between the camera the app reasons in and the one Mapbox draws.
///
/// Everything that decides *where the camera should be* — follow-mode, the course-up driving
/// camera, recentring into the part of the map the sheet isn't covering, heading continuity —
/// lives in `MapViewModel` and speaks MapKit's camera vocabulary: a centre, a distance in metres,
/// a heading and a pitch. Those are plain value types with a lot of tests around them, and none
/// of that logic cares what renders the tiles. So it stays exactly as it was, and this is the one
/// place that turns its answer into a Mapbox viewport (centre, zoom, bearing, pitch) and turns
/// Mapbox's camera back into one the rest of the app can read.
///
/// Distance and zoom are related through the viewport height. Mapbox's camera sits at 1.5× the
/// viewport height above the ground (its fixed 36.87° vertical field of view), so a camera
/// `distance` metres out sees `distance / 1.5` metres of ground top to bottom — and zoom is just
/// how many metres one point covers, on a log scale.
enum MapboxCameraBridge {
    /// Ground metres one point covers at zoom 0 on the equator, for Mapbox's 512-point tiles.
    static let metresPerPointAtZoomZero = 40_075_016.686 / 512
    /// Camera distance over visible ground height, from Mapbox's fixed field of view.
    static let distanceToVisibleHeight = 1.5
    static let zoomRange: ClosedRange<Double> = 0...22

    static func metresPerPoint(zoom: Double, latitude: CLLocationDegrees) -> Double {
        metresPerPointAtZoomZero * cos(latitude * .pi / 180) / pow(2, zoom)
    }

    static func zoom(forDistance distance: Double, latitude: CLLocationDegrees, viewportHeight: Double) -> Double {
        let visibleMetres = max(distance, 1) / distanceToVisibleHeight
        return zoom(forVisibleMetres: visibleMetres, latitude: latitude, viewportHeight: viewportHeight)
    }

    static func distance(forZoom zoom: Double, latitude: CLLocationDegrees, viewportHeight: Double) -> Double {
        metresPerPoint(zoom: zoom, latitude: latitude) * max(viewportHeight, 1) * distanceToVisibleHeight
    }

    static func zoom(forVisibleMetres metres: Double, latitude: CLLocationDegrees, viewportHeight: Double) -> Double {
        let metresPerPoint = max(metres, 1) / max(viewportHeight, 1)
        let zoom = log2(metresPerPointAtZoomZero * cos(latitude * .pi / 180) / metresPerPoint)
        return min(max(zoom, zoomRange.lowerBound), zoomRange.upperBound)
    }

    /// The Mapbox viewport for a camera position, or nil for positions that don't name a place
    /// (`.automatic`, or the placeholder written when the user takes the camera by hand).
    ///
    /// `overviewPadding` only applies to `.rect` — fitting a route — where it keeps the ends of
    /// the line out from under the sheet and the top controls.
    static func viewport(
        for position: MapCameraPosition,
        viewportHeight: Double,
        overviewPadding: SwiftUI.EdgeInsets
    ) -> Viewport? {
        if let camera = position.camera {
            return .camera(
                center: camera.centerCoordinate,
                zoom: zoom(
                    forDistance: camera.distance,
                    latitude: camera.centerCoordinate.latitude,
                    viewportHeight: viewportHeight
                ),
                bearing: camera.heading,
                pitch: camera.pitch
            )
        }
        if let region = position.region {
            return .camera(
                center: region.center,
                zoom: zoom(
                    forVisibleMetres: region.span.latitudeDelta * 111_320,
                    latitude: region.center.latitude,
                    viewportHeight: viewportHeight
                ),
                bearing: 0,
                pitch: 0
            )
        }
        if let rect = position.rect {
            let region = MKCoordinateRegion(rect)
            let halfLat = region.span.latitudeDelta / 2
            let halfLon = region.span.longitudeDelta / 2
            let corners = MultiPoint([
                CLLocationCoordinate2D(latitude: region.center.latitude - halfLat, longitude: region.center.longitude - halfLon),
                CLLocationCoordinate2D(latitude: region.center.latitude + halfLat, longitude: region.center.longitude + halfLon),
            ])
            return .overview(geometry: corners, geometryPadding: overviewPadding)
        }
        return nil
    }

    /// Mapbox's live camera, in the vocabulary `MapViewModel` and the rest of `MapScreen` read.
    static func mapCamera(from state: CameraState, viewportHeight: Double) -> MapCamera {
        MapCamera(
            centerCoordinate: state.center,
            distance: distance(forZoom: state.zoom, latitude: state.center.latitude, viewportHeight: viewportHeight),
            heading: state.bearing,
            pitch: state.pitch
        )
    }

    /// The ground the viewport covers, as the region search-here and the discover shelves key off.
    ///
    /// Taken from the zoom rather than asking the map for its bounds: on a tilted camera the true
    /// bounds run off toward the horizon, which is a far bigger "here" than anyone looking at the
    /// screen means.
    static func region(from state: CameraState, viewportSize: CGSize) -> MKCoordinateRegion {
        let metresPerPoint = metresPerPoint(zoom: state.zoom, latitude: state.center.latitude)
        let latitudeDelta = metresPerPoint * max(viewportSize.height, 1) / 111_320
        let longitudeDelta = metresPerPoint * max(viewportSize.width, 1)
            / (111_320 * max(cos(state.center.latitude * .pi / 180), 0.01))
        return MKCoordinateRegion(
            center: state.center,
            span: MKCoordinateSpan(latitudeDelta: latitudeDelta, longitudeDelta: longitudeDelta)
        )
    }
}
