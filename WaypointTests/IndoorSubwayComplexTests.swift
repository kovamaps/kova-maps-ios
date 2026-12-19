import CoreLocation
import XCTest
@testable import Waypoint

/// #84: subway complexes OpenStreetMap maps as platforms on several floors with no station outline.
@MainActor
final class IndoorSubwayComplexTests: XCTestCase {
    private func features(_ file: String) throws -> [IndoorFeature] {
        let url = try XCTUnwrap(Bundle.main.url(forResource: file, withExtension: "json"))
        return try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features
    }

    func testOutlineLessComplexesBecomeVenuesWithOnlyTheirPlatformFloors() throws {
        for (file, latitude, longitude, name, floors) in [
            ("indoor_6786_-12334", 40.7188, -74.0008, "Canal Street", [-3.0, -2.0, -1.0]),
            ("indoor_6793_-12328", 40.7627, -73.9677, "Lexington Avenue–59th Street", [-4.0, -2.0, -1.0]),
        ] {
            let all = try features(file)
            let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: all, around: .init(latitude: latitude, longitude: longitude),
                                                                  radius: 220), name)
            XCTAssertEqual(venue.footprint.subtype, "station", name)
            XCTAssertEqual(venue.footprint.name, name)
            XCTAssertLessThan(venue.footprint.id, 0, "a made outline never takes an OpenStreetMap id")
            XCTAssertEqual(IndoorViewModel.floorValues(in: venue.contents), floors, name)
            // The street-level shops and cafés over the station are not its places.
            XCTAssertFalse(venue.contents.contains { $0.kind == .shop || $0.levels.contains { $0 >= 0 } && $0.kind != .stairs
                && $0.subtype != "elevator" }, name)
            XCTAssertTrue(venue.contents.filter { $0.subtype == "platform" }.allSatisfy { $0.name != nil }, name)
        }
    }

    func testLexington53rdIsNotPartOf59th() throws {
        let complexes = IndoorViewModel.subwayComplexes(in: try features("indoor_6793_-12328"), outlines: [])
        XCTAssertEqual(complexes.count, 1)
        XCTAssertFalse(complexes[0].contents.contains { $0.id == 907542974 }, "Lexington Avenue–53rd Street's platform")
    }

    func testAComplexWithAStationOutlineKeepsTheOutline() throws {
        // Delancey Street–Essex Street has a building=train_station outline: no second venue is made.
        let all = try features("indoor_6786_-12332")
        let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: all, around: .init(latitude: 40.7185, longitude: -73.9882), radius: 220))
        XCTAssertGreaterThan(venue.footprint.id, 0)
    }

    func testTooFewPlatformsOrOneFloorIsNoComplex() {
        func platform(_ id: Int64, level: Double, dLon: Double) -> IndoorFeature {
            let lat = 40.75, lon = -73.98 + dLon
            let ring = [(0.0, 0.0), (0.0002, 0.0), (0.0002, 0.0008), (0.0, 0.0008), (0.0, 0.0)]
                .map { CLLocationCoordinate2D(latitude: lat + $0.0, longitude: lon + $0.1) }
            return IndoorFeature(id: id, kind: .area, name: "P\(id)", levels: [level], coordinates: ring, isArea: true, subtype: "platform")
        }
        let oneFloor = (1...5).map { platform(Int64($0), level: -1, dLon: Double($0) * 0.0002) }
        XCTAssertTrue(IndoorViewModel.subwayComplexes(in: oneFloor, outlines: []).isEmpty)
        let three = (1...3).map { platform(Int64($0), level: -Double($0), dLon: 0) }
        XCTAssertTrue(IndoorViewModel.subwayComplexes(in: three, outlines: []).isEmpty)
        let four = (1...4).map { platform(Int64($0), level: -Double($0 % 2 + 1), dLon: 0) }
        XCTAssertEqual(IndoorViewModel.subwayComplexes(in: four, outlines: []).count, 1)
    }

    func testAPlatformIsATransitPlace() {
        XCTAssertEqual(IndoorPOI.category(osmKind: .area, subtype: "platform"), .transit)
    }

    // MARK: - Review fixes (#110)

    /// A rectangle `width` × `length` metres (length along longitude) whose south-west corner is
    /// `east` metres east and `north` metres north of a fixed point; closed.
    private func rect(east: Double, north: Double, width: Double = 10, length: Double = 120) -> [CLLocationCoordinate2D] {
        let lat0 = 40.75, lon0 = -73.98
        let mLat = 111_320.0, mLon = 111_320.0 * cos(lat0 * .pi / 180)
        let corners = [(0.0, 0.0), (length, 0.0), (length, width), (0.0, width), (0.0, 0.0)]
        return corners.map { CLLocationCoordinate2D(latitude: lat0 + (north + $0.1) / mLat, longitude: lon0 + (east + $0.0) / mLon) }
    }

    private func platform(_ id: Int64, _ level: Double, _ ring: [CLLocationCoordinate2D]) -> IndoorFeature {
        IndoorFeature(id: id, kind: .area, name: "P\(id)", levels: [level], coordinates: ring, isArea: true, subtype: "platform")
    }

    /// Long platforms and short ones whose corners are far from each other's long edges: the
    /// asymmetric corner-to-edge measure linked them only one way round.
    private func longAndShort() -> [IndoorFeature] {
        [
            platform(1, -1, rect(east: 0, north: 0, length: 300)),
            // Short, 60 m north of the long one's middle: its corners are near the long edge, but
            // the long platform's corners are 120 m+ from it.
            platform(2, -2, rect(east: 140, north: 70, length: 20)),
            platform(3, -2, rect(east: 140, north: 90, length: 20)),
            platform(4, -1, rect(east: 0, north: -20, length: 300)),
        ]
    }

    func testGroupingIgnoresInputOrder() {
        let base = longAndShort()
        var generator = SystemRandomNumberGenerator()
        for order in [base, Array(base.reversed())] + (0..<8).map({ _ in base.shuffled(using: &generator) }) {
            let complexes = IndoorViewModel.subwayComplexes(in: order, outlines: [])
            XCTAssertEqual(complexes.count, 1, "\(order.map(\.id))")
            XCTAssertEqual(Set(complexes.first?.contents.map(\.id) ?? []), [1, 2, 3, 4])
        }
    }

    func testPolygonDistanceIsSymmetricAndCrossingEdgesAreZero() {
        let long = rect(east: 0, north: 0, length: 300), short = rect(east: 140, north: 70, length: 20)
        XCTAssertEqual(IndoorViewModel.polygonDistance(long, short), IndoorViewModel.polygonDistance(short, long))
        XCTAssertEqual(IndoorViewModel.polygonDistance(long, short), 60, accuracy: 1)
        // A cross: neither holds a corner of the other, but their edges cross.
        let across = rect(east: 140, north: -50, width: 110, length: 10)
        XCTAssertEqual(IndoorViewModel.polygonDistance(long, across), 0)
        XCTAssertEqual(IndoorViewModel.polygonDistance(across, long), 0)
        // Collinear but apart along the same line: not touching.
        XCTAssertEqual(IndoorViewModel.polygonDistance(rect(east: 0, north: 0, length: 10), rect(east: 50, north: 0, length: 10)), 40, accuracy: 1)
    }

    func testIntersectingPlatformsGroup() {
        let platforms = [
            platform(1, -1, rect(east: 0, north: 0, length: 200)),
            platform(2, -2, rect(east: 90, north: -50, width: 110, length: 10)),
            platform(3, -1, rect(east: 0, north: 30, length: 200)),
            platform(4, -2, rect(east: 120, north: -50, width: 110, length: 10)),
        ]
        XCTAssertEqual(IndoorViewModel.subwayComplexes(in: platforms, outlines: []).count, 1)
        XCTAssertEqual(IndoorViewModel.subwayComplexes(in: platforms.reversed(), outlines: []).count, 1)
    }

    func testAnUnrelatedOutlineDoesNotStopAComplex() {
        let station = IndoorFeature(id: 99, kind: .footprint, name: "Other", levels: [], coordinates: rect(east: 2_000, north: 0, width: 80),
                                    isArea: true, subtype: "station")
        let complexes = IndoorViewModel.subwayComplexes(in: longAndShort() + [station], outlines: [station])
        XCTAssertEqual(complexes.count, 1)
    }

    func testPlatformsTouchingARealOutlineAreItsOwn() {
        // Grand Central's track platforms run north out of its building, crossing its wall.
        let station = IndoorFeature(id: 99, kind: .footprint, name: "Terminal", levels: [], coordinates: rect(east: -50, north: -40, width: 160, length: 100),
                                    isArea: true, subtype: "station")
        XCTAssertTrue(IndoorViewModel.subwayComplexes(in: longAndShort(), outlines: [station]).isEmpty)
    }

    func testTheOutlineStandsTwelveMetresOffAlongALongNarrowPlatform() {
        let ring = rect(east: 0, north: 0, width: 8, length: 400)
        let widened = IndoorViewModel.widened(ring, by: IndoorViewModel.complexMarginMetres)
        // From the middle of each long side, straight out: 12 m of clearance, not ~0.5 m.
        let mLat = 111_320.0
        for (north, sign) in [(8.0, 1.0), (0.0, -1.0)] {
            let mid = rect(east: 200, north: north, width: 0, length: 0)[0]
            let inside = CLLocationCoordinate2D(latitude: mid.latitude + sign * 11.5 / mLat, longitude: mid.longitude)
            let outside = CLLocationCoordinate2D(latitude: mid.latitude + sign * 13.5 / mLat, longitude: mid.longitude)
            XCTAssertTrue(IndoorViewModel.contains(widened, inside))
            XCTAssertFalse(IndoorViewModel.contains(widened, outside))
        }
    }

    func testAnOutlinedVenuesContentsAreNotTheComplexs() {
        // A station outline overlaps the complex's hull, away from its platforms: its room stays its own.
        let station = IndoorFeature(id: 99, kind: .footprint, name: "Next door", levels: [], coordinates: rect(east: 100, north: 30, width: 20, length: 30),
                                    isArea: true, subtype: "station")
        let room = IndoorFeature(id: 50, kind: .room, name: "Mezzanine", levels: [-1], coordinates: rect(east: 110, north: 35, width: 5, length: 5),
                                 isArea: true)
        let free = IndoorFeature(id: 51, kind: .corridor, name: nil, levels: [-1], coordinates: rect(east: 20, north: 2, width: 3, length: 5),
                                 isArea: true)
        let complex = IndoorViewModel.subwayComplexes(in: longAndShort() + [station, room, free], outlines: [station])
        XCTAssertEqual(complex.count, 1)
        XCTAssertFalse(complex[0].contents.contains { $0.id == 50 })
        XCTAssertTrue(complex[0].contents.contains { $0.id == 51 })
    }

    func testAPlatformAnOutlineOwnsIsNotTheComplexsEvenInsideItsHull() {
        // A real outline at east 100–130, north 30–50, inside the complex's hull. A platform 3 m
        // outside its wall, on −7: the outline owns it, so the complex gets neither it nor floor −7.
        let station = IndoorFeature(id: 99, kind: .footprint, name: "Next door", levels: [], coordinates: rect(east: 100, north: 30, width: 20, length: 30),
                                    isArea: true, subtype: "station")
        let owned = platform(60, -7, rect(east: 133, north: 35, width: 5, length: 10))
        let room = IndoorFeature(id: 61, kind: .room, name: "Mezzanine", levels: [-1], coordinates: rect(east: 40, north: 40, width: 5, length: 5),
                                 isArea: true)
        let stairs = IndoorFeature(id: 62, kind: .stairs, name: nil, levels: [-1, 0], coordinates: rect(east: 60, north: 40, width: 2, length: 4),
                                   isArea: false)
        let complexes = IndoorViewModel.subwayComplexes(in: longAndShort() + [station, owned, room, stairs], outlines: [station])
        XCTAssertEqual(complexes.count, 1)
        let contents = complexes[0].contents
        XCTAssertTrue(IndoorViewModel.contains(complexes[0].footprint.coordinates, owned.centroid), "inside the hull")
        XCTAssertFalse(contents.contains { $0.id == 60 })
        XCTAssertEqual(IndoorViewModel.floorValues(in: contents), [-2, -1])
        XCTAssertTrue(contents.contains { $0.id == 61 }, "rooms still count")
        XCTAssertTrue(contents.contains { $0.id == 62 }, "stairs still count")
    }

    // MARK: - With #109's venue hysteresis

    func testHysteresisKeepsTheComplexAndItsFloor() throws {
        let all = try features("indoor_6793_-12328")
        let venues = IndoorViewModel.venueOutlines(in: all)
        let complex = try XCTUnwrap(venues.first { $0.footprint.id < 0 })
        let centre = CLLocationCoordinate2D(latitude: 40.7627, longitude: -73.9677)
        // Entering: the complex is picked from nothing.
        XCTAssertEqual(IndoorViewModel.selectVenue(from: venues, around: centre, radius: 220)?.footprint.id, complex.footprint.id)
        // Kept 250 m out (past the 220 m radius, inside 1.3×), toward Lexington Av–53 St, which is
        // no venue (two platforms, 468 m off): the plan doesn't drop or switch.
        let south = CLLocationCoordinate2D(latitude: centre.latitude - 250 / 111_320, longitude: centre.longitude)
        XCTAssertNil(IndoorViewModel.selectVenue(from: venues, around: south, radius: 0))
        XCTAssertEqual(IndoorViewModel.selectVenue(from: venues, around: south, radius: 220, keeping: complex.footprint.id)?.footprint.id,
                       complex.footprint.id)
        // Exiting: far past 1.3× the radius it goes.
        let far = CLLocationCoordinate2D(latitude: centre.latitude - 700 / 111_320, longitude: centre.longitude)
        XCTAssertNotEqual(IndoorViewModel.selectVenue(from: venues, around: far, radius: 220, keeping: complex.footprint.id)?.footprint.id,
                          complex.footprint.id)
        // The floor you were on stays while the complex is kept.
        let levels = IndoorViewModel.floorValues(in: complex.contents)
        XCTAssertEqual(IndoorViewModel.floorOnArrival(pendingFloors: nil, levels: levels, previous: -4, defaultLevel: -1).level, -4)
        // The id is the same each time the cells are read: hysteresis can hold on to it.
        XCTAssertEqual(IndoorViewModel.venueOutlines(in: all.reversed()).first { $0.footprint.id < 0 }?.footprint.id, complex.footprint.id)
    }
}
