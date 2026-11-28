import CoreLocation
import MapKit
import XCTest
@testable import Waypoint

/// The venue's tap target from zoom 14: it used to come only with the floor plan, past the
/// plan's own zoom cut-off (a sliver of zoom in New York, never at Aventura or in Singapore).
final class VenueTapTargetsTests: XCTestCase {
    private let brookfield = KnownVenue(name: "Brookfield Place", shortName: "Brookfield Pl",
                                        center: CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0155), radius: 200, kind: .mall)
    private let aventura = KnownVenue(name: "Aventura Mall", shortName: "Aventura Mall",
                                      center: CLLocationCoordinate2D(latitude: 25.9569, longitude: -80.1420), radius: 320, kind: .mall)
    private let ion = KnownVenue(name: "ION Orchard", shortName: "ION Orchard",
                                 center: CLLocationCoordinate2D(latitude: 1.3040, longitude: 103.8318), radius: 90, kind: .mall)
    private let jfk = KnownVenue(name: "John F. Kennedy International Airport", shortName: "JFK",
                                 center: CLLocationCoordinate2D(latitude: 40.6440, longitude: -73.7830), radius: 1_500, kind: .airport)

    /// iPhone SE (667 pt tall) to Pro Max (956 pt), in points.
    private let screens: [(name: String, width: Double, height: Double)] = [("SE", 375, 667), ("17", 402, 874), ("Pro Max", 440, 956)]

    /// The map a phone shows centred on `center` at `zoom` (Mapbox's 512-point tiles).
    private func region(at center: CLLocationCoordinate2D, zoom: Double, width: Double, height: Double) -> MKCoordinateRegion {
        let metresPerPoint = 40_075_016.686 * cos(center.latitude * .pi / 180) / (512 * pow(2, zoom))
        let latitudeDelta = height * metresPerPoint / 111_320
        let longitudeDelta = width * metresPerPoint / (111_320 * cos(center.latitude * .pi / 180))
        return MKCoordinateRegion(center: center, span: MKCoordinateSpan(latitudeDelta: latitudeDelta, longitudeDelta: longitudeDelta))
    }

    func testEveryCityAndScreenGetsATargetFromZoom14() {
        for venue in [brookfield, aventura, ion] {
            for screen in screens {
                for zoom in [VenueTapTargets.minZoom, 15, 16.5] {
                    // The venue a little off-centre, as it is under the search sheet.
                    let center = CLLocationCoordinate2D(latitude: venue.center.latitude + 0.002, longitude: venue.center.longitude)
                    let visible = region(at: center, zoom: zoom, width: screen.width, height: screen.height)
                    XCTAssertTrue(VenueTapTargets.isCloseEnough(visible), "\(venue.name) on \(screen.name) at \(zoom)")
                    XCTAssertEqual(VenueTapTargets.candidates(in: visible, venues: [venue]).map(\.name), [venue.name],
                                   "\(venue.name) on \(screen.name) at \(zoom)")
                }
            }
            // With no outline on hand: a disc a finger can hit at zoom 14 (sizes are in points, the
            // same on every phone).
            let target = VenueTapTargets.target(for: venue, outline: nil)
            XCTAssertFalse(target.hasPlan)
            XCTAssertGreaterThanOrEqual(VenueTapTargets.widthInPoints(target.ring, atZoom: VenueTapTargets.minZoom),
                                        VenueTapTargets.minimumWidth, venue.name)
        }
    }

    func testTheLayersCoverZoom14UpToThePlanOrTheLookInsideBadge() {
        XCTAssertLessThanOrEqual(VenueTapTargets.minZoom, 14)
        // With a plan: handed over as it starts coming in.
        XCTAssertEqual(MapboxTapSelection.venueTapMaxZoom, IndoorPlanLayers.fadeIn.start)
        // Without one: as long as the venue is named on the map.
        XCTAssertEqual(VenueTapTargets.unplannedMaxZoom, IndoorLookInsideLayer.zoomRange.end)
        XCTAssertGreaterThan(MapboxTapSelection.venueTapMaxZoom - VenueTapTargets.minZoom, 1.5, "more than a sliver of zoom")
    }

    func testFarOutWorksNothingOut() {
        let visible = region(at: brookfield.center, zoom: 10, width: 440, height: 956)
        XCTAssertFalse(VenueTapTargets.isCloseEnough(visible))
        XCTAssertTrue(VenueTapTargets.candidates(in: visible, venues: [brookfield]).isEmpty)
    }

    func testAirportsAreLeftToTheirTerminals() {
        let visible = region(at: jfk.center, zoom: 14, width: 402, height: 874)
        XCTAssertTrue(VenueTapTargets.candidates(in: visible, venues: [jfk]).isEmpty)
    }

    func testAGenerousRadiusDoesNotSwallowTheStreets() {
        let big = KnownVenue(name: "King of Prussia", shortName: "KOP",
                             center: CLLocationCoordinate2D(latitude: 40.088, longitude: -75.392), radius: 500, kind: .mall)
        let ring = VenueTapTargets.target(for: big, outline: nil).ring
        let east = ring.map(\.longitude).max()! - big.center.longitude
        let metres = east * 111_320 * cos(big.center.latitude * .pi / 180)
        XCTAssertEqual(metres, VenueTapTargets.discRadius.upperBound, accuracy: 1)
    }

    func testTheStoredOutlineHoldingTheVenueIsItsTarget() throws {
        // A 200 m mall outline with enough inside to be a venue.
        let c = aventura.center
        let d = 100 / 111_320.0, dLon = 100 / (111_320.0 * cos(c.latitude * .pi / 180))
        let ring = [(-d, -dLon), (-d, dLon), (d, dLon), (d, -dLon), (-d, -dLon)]
            .map { CLLocationCoordinate2D(latitude: c.latitude + $0.0, longitude: c.longitude + $0.1) }
        let footprint = IndoorFeature(id: 1, kind: .footprint, name: "Aventura Mall", levels: [], coordinates: ring, isArea: true)
        let rooms = (0..<12).map { index -> IndoorFeature in
            let lat = c.latitude - d / 2 + Double(index) * d / 12, lon = c.longitude
            let room = [(lat, lon), (lat, lon + dLon / 20), (lat + d / 20, lon + dLon / 20), (lat + d / 20, lon), (lat, lon)]
                .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
            return IndoorFeature(id: Int64(10 + index), kind: .shop, name: "Shop \(index)", levels: [0], coordinates: room, isArea: true)
        }
        let outline = try XCTUnwrap(VenueTapTargets.outline(for: aventura, in: [footprint] + rooms))
        XCTAssertTrue(outline.hasPlan)
        XCTAssertEqual(outline.ring.count, ring.count)
        XCTAssertEqual(VenueTapTargets.target(for: aventura, outline: outline), outline)
        // Elsewhere, nothing.
        XCTAssertNil(VenueTapTargets.outline(for: ion, in: [footprint] + rooms))
    }

    func testAnOutlineTooSmallToHitBecomesADisc() {
        let c = ion.center
        let tiny = [(0.0, 0.0), (0.0, 0.0002), (0.0002, 0.0002), (0.0002, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: c.latitude - 0.0001 + $0.0, longitude: c.longitude - 0.0001 + $0.1) }
        let target = VenueTapTargets.target(for: ion, outline: .init(ring: tiny, hasPlan: true))
        XCTAssertTrue(target.hasPlan, "still handed to its plan")
        XCTAssertGreaterThanOrEqual(VenueTapTargets.widthInPoints(target.ring, atZoom: VenueTapTargets.minZoom), VenueTapTargets.minimumWidth)
    }

    @MainActor
    func testThePlansOutlineReplacesTheDiscAndMovesItToThePlannedLayer() async {
        let targets = VenueTapTargets()
        let visible = region(at: brookfield.center, zoom: 14.5, width: 402, height: 874)
        let looked = expectation(description: "looked up")
        targets.cameraChanged(region: visible, venues: [brookfield], enabled: true) { _ in
            looked.fulfill()
            return nil
        }
        await fulfillment(of: [looked], timeout: 5)
        await Task.yield()
        XCTAssertEqual(targets.content.features.count, 1)
        XCTAssertEqual(targets.content.features.first?.properties?["plan"], .boolean(false))
        let c = brookfield.center
        let d = 150 / 111_320.0, dLon = 150 / (111_320.0 * cos(c.latitude * .pi / 180))
        let ring = [(-d, -dLon), (-d, dLon), (d, dLon), (d, -dLon), (-d, -dLon)]
            .map { CLLocationCoordinate2D(latitude: c.latitude + $0.0, longitude: c.longitude + $0.1) }
        targets.planShown(ring, venues: [brookfield])
        XCTAssertEqual(targets.content.features.first?.properties?["plan"], .boolean(true))
        // On a trip: nothing to tap.
        targets.cameraChanged(region: visible, venues: [brookfield], enabled: false) { _ in nil }
        XCTAssertTrue(targets.content.features.isEmpty)
    }
}
