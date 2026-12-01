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
            let far = VenueTapTargets.farTarget(for: venue, outline: nil)
            XCTAssertGreaterThanOrEqual(VenueTapTargets.widthInPoints(far, atZoom: VenueTapTargets.minZoom),
                                        VenueTapTargets.minimumWidth, venue.name)
        }
    }

    func testTheLayersCoverZoom14UpToTheLookInsideBadge() {
        XCTAssertLessThanOrEqual(VenueTapTargets.minZoom, 14)
        // Far targets hand over to near ones a little past where the plan starts coming in, so
        // its all-but-transparent floor never leaves a band with nothing to tap…
        XCTAssertEqual(MapboxTapSelection.venueTapMaxZoom, IndoorPlanLayers.fadeIn.start)
        XCTAssertGreaterThan(VenueTapTargets.handOverZoom, IndoorPlanLayers.fadeIn.start)
        XCTAssertLessThan(VenueTapTargets.handOverZoom, IndoorPlanLayers.fadeIn.end)
        // …and near ones last as long as the venue is named on the map.
        XCTAssertEqual(VenueTapTargets.nearMaxZoom, IndoorLookInsideLayer.zoomRange.end)
        XCTAssertGreaterThan(MapboxTapSelection.venueTapMaxZoom - VenueTapTargets.minZoom, 1.5, "more than a sliver of zoom")
    }

    /// Up close a small venue's disc is its own size, so the buildings around it keep their taps.
    func testUpCloseASmallVenueIsItsOwnSize() {
        let small = KnownVenue(name: "Kiosk Hall", shortName: "Kiosk", center: brookfield.center, radius: 40, kind: .other)
        let near = VenueTapTargets.nearTarget(for: small, outline: nil)
        let far = VenueTapTargets.farTarget(for: small, outline: nil)
        func radius(_ ring: [CLLocationCoordinate2D]) -> Double {
            (ring.map(\.latitude).max()! - small.center.latitude) * 111_320
        }
        XCTAssertEqual(radius(near), 40, accuracy: 1)
        XCTAssertEqual(radius(far), VenueTapTargets.fingerRadius(at: small.center), accuracy: 1)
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
        let ring = VenueTapTargets.farTarget(for: big, outline: nil)
        let east = ring.map(\.longitude).max()! - big.center.longitude
        let metres = east * 111_320 * cos(big.center.latitude * .pi / 180)
        XCTAssertEqual(metres, VenueTapTargets.maxDiscRadius, accuracy: 1)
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
        XCTAssertEqual(outline.count, ring.count)
        XCTAssertEqual(VenueTapTargets.farTarget(for: aventura, outline: outline).count, ring.count)
        XCTAssertEqual(VenueTapTargets.nearTarget(for: aventura, outline: outline).count, ring.count)
        // Elsewhere, nothing.
        XCTAssertNil(VenueTapTargets.outline(for: ion, in: [footprint] + rooms))
    }

    func testAnOutlineTooSmallToHitFromAfarBecomesADisc() {
        let c = ion.center
        let tiny = [(0.0, 0.0), (0.0, 0.0002), (0.0002, 0.0002), (0.0002, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: c.latitude - 0.0001 + $0.0, longitude: c.longitude - 0.0001 + $0.1) }
        let far = VenueTapTargets.farTarget(for: ion, outline: tiny)
        XCTAssertGreaterThanOrEqual(VenueTapTargets.widthInPoints(far, atZoom: VenueTapTargets.minZoom), VenueTapTargets.minimumWidth)
        XCTAssertEqual(VenueTapTargets.nearTarget(for: ion, outline: tiny).count, tiny.count, "up close, the real outline")
    }

    @MainActor private func reaches(_ targets: VenueTapTargets) -> [String] {
        targets.content.features.compactMap { $0.properties?["reach"]??.string }
    }

    /// Up close the target stays until the plan is on screen: a plan still loading, or one that
    /// never draws, leaves nothing untappable.
    @MainActor
    func testTheCloseUpTargetGivesWayOnlyWhileThePlanIsOnScreen() async {
        let targets = VenueTapTargets()
        let visible = region(at: brookfield.center, zoom: 14.5, width: 402, height: 874)
        let looked = expectation(description: "looked up")
        targets.cameraChanged(region: visible, venues: [brookfield], enabled: true) { _ in
            looked.fulfill()
            return nil
        }
        await fulfillment(of: [looked], timeout: 5)
        XCTAssertEqual(reaches(targets), ["far", "near"])
        let c = brookfield.center
        let d = 150 / 111_320.0, dLon = 150 / (111_320.0 * cos(c.latitude * .pi / 180))
        let ring = [(-d, -dLon), (-d, dLon), (d, dLon), (d, -dLon), (-d, -dLon)]
            .map { CLLocationCoordinate2D(latitude: c.latitude + $0.0, longitude: c.longitude + $0.1) }
        targets.planShown(ring, name: "Brookfield Place", venues: [brookfield])
        XCTAssertEqual(reaches(targets), ["far"], "the plan takes the taps up close")
        targets.planShown(nil, name: nil, venues: [brookfield])
        XCTAssertEqual(reaches(targets), ["far", "near"], "the plan went: the target is back")
        // On a trip: nothing to tap.
        targets.cameraChanged(region: visible, venues: [brookfield], enabled: false) { _ in nil }
        XCTAssertTrue(targets.content.features.isEmpty)
    }

    /// A mall's footprint holding the station under it (both centres inside) is the mall's: by
    /// the plan's name, else by size. A station's own small plan is the station's.
    func testAPlanIsTheOutlineOfTheRightVenue() {
        let station = KnownVenue(name: "WTC PATH", shortName: "PATH", center: brookfield.center, radius: 80, kind: .station)
        let c = brookfield.center
        func square(_ half: Double) -> [CLLocationCoordinate2D] {
            let dLat = half / 111_320, dLon = half / (111_320 * cos(c.latitude * .pi / 180))
            return [(-dLat, -dLon), (-dLat, dLon), (dLat, dLon), (dLat, -dLon), (-dLat, -dLon)]
                .map { CLLocationCoordinate2D(latitude: c.latitude + $0.0, longitude: c.longitude + $0.1) }
        }
        let mallFootprint = square(180)
        XCTAssertEqual(VenueTapTargets.venue(ofPlan: mallFootprint, named: "Brookfield Place", among: [brookfield, station])?.name, "Brookfield Place")
        XCTAssertEqual(VenueTapTargets.venue(ofPlan: mallFootprint, named: nil, among: [station, brookfield])?.name, "Brookfield Place")
        XCTAssertEqual(VenueTapTargets.venue(ofPlan: square(70), named: nil, among: [brookfield, station])?.name, "WTC PATH")
        XCTAssertEqual(VenueTapTargets.venue(ofPlan: mallFootprint, named: "WTC PATH", among: [brookfield, station])?.name, "WTC PATH")
    }

    /// In a dense area the venues on screen come before ones off it, however near the middle.
    func testVenuesOnScreenComeFirst() {
        let visible = region(at: brookfield.center, zoom: 14, width: 402, height: 874)
        let offScreen = KnownVenue(name: "Off", shortName: "Off",
                                   center: CLLocationCoordinate2D(latitude: brookfield.center.latitude,
                                                                  longitude: brookfield.center.longitude + visible.span.longitudeDelta * 0.7),
                                   radius: 100, kind: .mall)
        let onScreenFar = KnownVenue(name: "On", shortName: "On",
                                     center: CLLocationCoordinate2D(latitude: brookfield.center.latitude + visible.span.latitudeDelta * 0.45,
                                                                    longitude: brookfield.center.longitude),
                                     radius: 100, kind: .mall)
        XCTAssertEqual(VenueTapTargets.candidates(in: visible, venues: [offScreen, onScreenFar]).map(\.name), ["On", "Off"])
    }

    /// Two cities' "Union Station" are two venues, each with its own outline.
    func testVenuesAreKeptApartByWhereTheyAre() {
        let dc = KnownVenue(name: "Union Station", shortName: "Union Sta",
                            center: CLLocationCoordinate2D(latitude: 38.8977, longitude: -77.0063), radius: 150, kind: .station)
        let chicago = KnownVenue(name: "Union Station", shortName: "Union Sta",
                                 center: CLLocationCoordinate2D(latitude: 41.8789, longitude: -87.6403), radius: 150, kind: .station)
        XCTAssertNotEqual(VenueTapTargets.key(of: dc), VenueTapTargets.key(of: chicago))
    }

    /// A plan the directory doesn't list (an airport drawing our own plan) still opens from afar.
    @MainActor
    func testAPlanOfNoListedVenueHasATargetOfItsOwn() {
        let targets = VenueTapTargets()
        let c = CLLocationCoordinate2D(latitude: 26.0726, longitude: -80.1527)
        let ring = [(-0.001, -0.001), (-0.001, 0.001), (0.001, 0.001), (0.001, -0.001), (-0.001, -0.001)]
            .map { CLLocationCoordinate2D(latitude: c.latitude + $0.0, longitude: c.longitude + $0.1) }
        targets.planShown(ring, name: "Terminal 1", venues: [])
        XCTAssertEqual(targets.content.features.count, 1)
        XCTAssertEqual(targets.content.features.first?.properties?["name"], .string("Terminal 1"))
        XCTAssertEqual(reaches(targets), ["far"])
        targets.planShown(nil, name: nil, venues: [])
        XCTAssertTrue(targets.content.features.isEmpty)
    }

    private func square(around c: CLLocationCoordinate2D, half: Double) -> [CLLocationCoordinate2D] {
        let dLat = half / 111_320, dLon = half / (111_320 * cos(c.latitude * .pi / 180))
        return [(-dLat, -dLon), (-dLat, dLon), (dLat, dLon), (dLat, -dLon), (-dLat, -dLon)]
            .map { CLLocationCoordinate2D(latitude: c.latitude + $0.0, longitude: c.longitude + $0.1) }
    }

    @MainActor
    private func settle(_ targets: VenueTapTargets, until done: @MainActor () -> Bool) async {
        for _ in 0..<1000 where !done() { await Task.yield() }
    }

    /// A building tap inside the venue's real outline opens the venue; one under a stand-in disc
    /// (the streets round a venue with no outline) keeps its own address card.
    @MainActor
    func testOnlyARealOutlineTakesABuildingTap() async {
        let visible = region(at: brookfield.center, zoom: 14.5, width: 402, height: 874)
        let outlined = VenueTapTargets()
        outlined.cameraChanged(region: visible, venues: [brookfield], enabled: true) { [self] _ in
            square(around: brookfield.center, half: 150)
        }
        await settle(outlined) { outlined.venue(at: self.brookfield.center, zoom: 15) != nil }
        XCTAssertEqual(outlined.venue(at: brookfield.center, zoom: 15)?.name, "Brookfield Place")
        // As the target layers: the near outline up close, nothing past them or before them.
        XCTAssertNotNil(outlined.venue(at: brookfield.center, zoom: 16.5))
        XCTAssertNil(outlined.venue(at: brookfield.center, zoom: VenueTapTargets.minZoom - 0.5))
        XCTAssertNil(outlined.venue(at: brookfield.center, zoom: VenueTapTargets.nearMaxZoom))
        let outside = CLLocationCoordinate2D(latitude: brookfield.center.latitude + 200 / 111_320, longitude: brookfield.center.longitude)
        XCTAssertNil(outlined.venue(at: outside, zoom: 15))

        let discOnly = VenueTapTargets()
        let looked = expectation(description: "looked up")
        discOnly.cameraChanged(region: visible, venues: [brookfield], enabled: true) { _ in
            looked.fulfill()
            return nil
        }
        await fulfillment(of: [looked], timeout: 5)
        XCTAssertFalse(discOnly.content.features.isEmpty)
        XCTAssertNil(discOnly.venue(at: brookfield.center, zoom: 15), "a disc never takes a building's tap")
    }

    /// The targets lie under places, landmark icons and buildings, which win the tap; and a venue
    /// opens only with no card up.
    func testPlacesAndBuildingsWinOverAVenueTarget() {
        XCTAssertEqual(VenueTapTargets.slot, .middle)
        XCTAssertNotEqual(VenueTapTargets.slot, .top)
        XCTAssertTrue(MapboxTapSelection.venueOpens(hasOpenCard: false))
        XCTAssertFalse(MapboxTapSelection.venueOpens(hasOpenCard: true))
    }

    /// A venue with no stored outline is looked for again a while later: its cell may have come
    /// down since.
    @MainActor
    func testAMissedOutlineIsLookedForAgainLater() async {
        let targets = VenueTapTargets()
        var clock = Date(timeIntervalSince1970: 1_000_000)
        targets.now = { clock }
        let visible = region(at: brookfield.center, zoom: 14.5, width: 402, height: 874)
        var asks = 0
        let ring = square(around: brookfield.center, half: 150)
        let lookUp: @MainActor (KnownVenue) async -> [CLLocationCoordinate2D]? = { _ in
            asks += 1
            return asks == 1 ? nil : ring
        }
        targets.cameraChanged(region: visible, venues: [brookfield], enabled: true, lookUp: lookUp)
        await settle(targets) { asks == 1 }
        for _ in 0..<20 { await Task.yield() }
        targets.cameraChanged(region: visible, venues: [brookfield], enabled: true, lookUp: lookUp)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(asks, 1, "not again at once")
        clock = clock.addingTimeInterval(VenueTapTargets.missRetry + 1)
        targets.cameraChanged(region: visible, venues: [brookfield], enabled: true, lookUp: lookUp)
        await settle(targets) { targets.venue(at: self.brookfield.center, zoom: 15) != nil }
        XCTAssertEqual(asks, 2)
        XCTAssertNotNil(targets.venue(at: brookfield.center, zoom: 15))
    }

    func testAVenueThatKeepsMissingIsLookedForLessOften() {
        XCTAssertEqual(VenueTapTargets.missRetry(after: 1), 60)
        XCTAssertEqual(VenueTapTargets.missRetry(after: 2), 120)
        XCTAssertEqual(VenueTapTargets.missRetry(after: 3), 240)
        XCTAssertEqual(VenueTapTargets.missRetry(after: 20), VenueTapTargets.maxMissRetry)
    }

    /// From afar a small venue's target is a disc, but a building inside its stored outline is
    /// still the venue.
    @MainActor
    func testASmallVenuesStoredOutlineStillOpensItFromAfar() async {
        let small = KnownVenue(name: "Little Hall", shortName: "Little", center: brookfield.center, radius: 30, kind: .mall)
        let targets = VenueTapTargets()
        let visible = region(at: small.center, zoom: 14.5, width: 402, height: 874)
        let tiny = square(around: small.center, half: 12)
        targets.cameraChanged(region: visible, venues: [small], enabled: true) { _ in tiny }
        await settle(targets) { targets.venue(at: small.center, zoom: 14.5) != nil }
        XCTAssertEqual(targets.venue(at: small.center, zoom: 14.5)?.name, "Little Hall")
        let outside = CLLocationCoordinate2D(latitude: small.center.latitude + 40 / 111_320, longitude: small.center.longitude)
        XCTAssertNil(targets.venue(at: outside, zoom: 14.5), "the disc around it isn't the venue")
    }

    /// Once the venue's plan takes taps, a building tap between its units isn't the venue's;
    /// before then, the plan's outline opens the venue as any outline does.
    @MainActor
    func testABuildingTapInsideAShownPlanIsThePlans() async {
        let targets = VenueTapTargets()
        let visible = region(at: brookfield.center, zoom: 14.5, width: 402, height: 874)
        let looked = expectation(description: "looked up")
        targets.cameraChanged(region: visible, venues: [brookfield], enabled: true) { _ in
            looked.fulfill()
            return nil
        }
        await fulfillment(of: [looked], timeout: 5)
        targets.planShown(square(around: brookfield.center, half: 150), name: "Brookfield Place", venues: [brookfield])
        XCTAssertEqual(targets.venue(at: brookfield.center, zoom: 15)?.name, "Brookfield Place")
        XCTAssertNotNil(targets.venue(at: brookfield.center, zoom: IndoorPlanLayers.fadeIn.start), "still fading in")
        // The plan's floor takes taps exactly where the venue's target stops: no zoom between
        // them with nothing to tap (16.0 was one).
        XCTAssertEqual(IndoorPlanLayers.takesTapsFrom, VenueTapTargets.handOverZoom)
        XCTAssertLessThan(IndoorPlanLayers.takesTapsFrom, IndoorPlanLayers.fadeIn.end)
        XCTAssertNil(targets.venue(at: brookfield.center, zoom: 16.0), "the plan's floor takes it")
        XCTAssertNil(targets.venue(at: brookfield.center, zoom: IndoorPlanLayers.takesTapsFrom))
        XCTAssertNil(targets.venue(at: brookfield.center, zoom: 17))
    }
}
