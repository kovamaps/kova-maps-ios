import CoreLocation
import MapKit
import Testing
@testable import Waypoint

/// "Search Here" should only appear once there's an actual place-anchored search on screen — a
/// selected result or a browsed category — and panning while the field merely has leftover text
/// in it (typing, or the category title `browseCategory` writes into the field) shouldn't count.
@MainActor
struct SearchHereButtonTests {
    private let farAway = CLLocationCoordinate2D(latitude: 41.0, longitude: -75.0)
    private let nearby = CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0060)

    private func region(at coordinate: CLLocationCoordinate2D) -> MKCoordinateRegion {
        MKCoordinateRegion(center: coordinate, latitudinalMeters: 5000, longitudinalMeters: 5000)
    }

    @Test func leftoverTextAfterDismissingASearchDoesNotTriggerTheButton() {
        // The scenario this used to get wrong: select a place, back out of it. `clearSelection`
        // doesn't blank the search field or forget where the search happened — by design, so the
        // field still shows what you searched — but neither should be enough on their own to
        // bring the pill back on the next pan.
        let viewModel = SearchViewModel()
        let item = MKMapItem(placemark: MKPlacemark(coordinate: nearby))
        viewModel.selectResult(SearchResult(mapItem: item))
        viewModel.clearSelection()
        viewModel.updateSearchRegion(region(at: nearby))
        viewModel.updateSearchRegion(region(at: farAway))
        #expect(!viewModel.showSearchHereButton)
    }

    @Test func aSelectedResultTriggersTheButtonAfterAFarPan() {
        let viewModel = SearchViewModel()
        let item = MKMapItem(placemark: MKPlacemark(coordinate: nearby))
        viewModel.selectResult(SearchResult(mapItem: item))
        viewModel.updateSearchRegion(region(at: nearby))
        viewModel.updateSearchRegion(region(at: farAway))
        #expect(viewModel.showSearchHereButton)
    }

    @Test func aShortPanDoesNotTriggerTheButton() {
        let viewModel = SearchViewModel()
        let item = MKMapItem(placemark: MKPlacemark(coordinate: nearby))
        viewModel.selectResult(SearchResult(mapItem: item))
        viewModel.updateSearchRegion(region(at: nearby))
        let justAcrossTheStreet = CLLocationCoordinate2D(
            latitude: nearby.latitude + 0.0005, longitude: nearby.longitude
        )
        viewModel.updateSearchRegion(region(at: justAcrossTheStreet))
        #expect(!viewModel.showSearchHereButton)
    }
}
