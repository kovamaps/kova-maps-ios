import MapKit

extension MKCoordinateRegion {
    /// Whether a coordinate falls inside this region.
    ///
    /// MapKit has no public containment test on `MKCoordinateRegion` — only `MKMapRect`, which
    /// would mean converting every candidate. The map overlays filter hundreds of subway
    /// stations and line roundels on every camera change, so this stays as plain arithmetic on
    /// the span the region already holds.
    func contains(_ coordinate: CLLocationCoordinate2D) -> Bool {
        abs(coordinate.latitude - center.latitude) <= span.latitudeDelta / 2
            && abs(coordinate.longitude - center.longitude) <= span.longitudeDelta / 2
    }
}
