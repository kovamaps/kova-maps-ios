import CoreLocation
import Testing
import XCTest
@testable import Waypoint

/// One name per floor, whatever shows it (`VenueFloorSigns`, `IndoorViewModel.shownNames`).
@MainActor struct VenueFloorSignsTests {
    private func at(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }

    @Test func mallOfAmericaKeepsItsSignsWhileDirectoryLoads() {
        let mall = at(44.8549, -93.2422)
        let airport = at(44.8820, -93.2120)
        #expect(VenueFloorSigns.groundIsOne(at: mall))
        #expect(!VenueFloorSigns.groundIsOne(at: airport))
        for halfSide in [200.0, 350.0] {
            let outline = IndoorViewModel.square(around: mall, halfSide: halfSide)
            for vote in [nil, 0.0, -1.0] as [Double?] {
                let offset = VenueFloorSigns.statedOffset(in: outline, calibrated: vote)
                let floors = [0.0, 1, 2]
                let names = IndoorViewModel.shownNames(signs: [:], floors: floors, countsFromZero: offset == -1)
                #expect(names == [0: "1", 1: "2", 2: "3"])
                #expect(StatedFloor.level(forStatedFloor: 2, venueLevels: floors, offset: offset) == 1)
            }
        }
        #expect(VenueFloorSigns.statedOffset(in: IndoorViewModel.square(around: airport, halfSide: 500), calibrated: 0) == 0)
    }

    @Test func countsTheGroundFloorAsTheCountryDoes() {
        for place in [at(40.7527, -73.9772), at(49.2263, -122.9998), at(43.6453, -79.3806), at(21.32, -157.92),
                      at(18.44, -66.0), at(25.9564, -80.1420), at(29.7395, -95.4635), at(32.7338, -117.1933), at(31.80, -106.40), at(61.17, -149.99), at(35.6812, 139.7671), at(37.4602, 126.4407), at(1.3592, 103.9894),
                      at(60.1718, 24.9414), at(59.4365, 24.7551)] {
            #expect(VenueFloorSigns.groundIsOne(at: place), "\(place)")
        }
        for place in [at(51.5032, -0.1123), at(48.8620, 2.3465), at(47.3780, 8.5400), at(45.4860, 9.2050),
                      at(-33.9375, 151.1660), at(22.3140, 113.9320), at(64.13, -21.94), at(59.3303, 18.0580), at(56.9490, 24.1210),
                      at(19.4361, -99.0719), at(25.6516, -100.3390), at(32.5149, -117.0382), at(21.0365, -86.8771)] {
            #expect(!VenueFloorSigns.groundIsOne(at: place), "\(place)")
        }
    }

    /// Denver's baggage claim is mapped on 5 and signed 5: counting it up would say 6.
    @Test func airportsMappedByTheirSignsAreNotCountedUp() throws {
        for airport in VenueFloorSigns.numberedAsSigned {
            let listed = try #require(KnownVenue.bundled.first { $0.shortName == airport.code })
            #expect(!VenueFloorSigns.groundIsOne(at: listed.center), "\(airport.code)")
        }
        #expect(VenueFloorSigns.groundIsOne(at: at(37.6213, -122.3790)), "SFO")
    }

    @Test func theFloorButtonCountsAsTheDirectoryDoes() {
        let floors: [Double] = [-1, 0, 0.5, 1, 2]
        let names = IndoorViewModel.shownNames(signs: [:], floors: floors, countsFromZero: true)
        let button = floors.map { IndoorLevel(value: $0, name: names[$0]).label }
        #expect(button == ["B1", "1", "1.5", "2", "3"])
        #expect(floors.map { StatedFloor.label(for: [$0], countsFromZero: true) } == button.map { "Level " + $0 })
        // A sign is never counted, and nothing is where the ground floor is 0.
        #expect(IndoorViewModel.shownNames(signs: [0: "G"], floors: [0, 1], countsFromZero: true) == [0: "G", 1: "2"])
        #expect(IndoorViewModel.shownNames(signs: [:], floors: floors, countsFromZero: false).isEmpty)
    }

    @Test func ourSignsFillOnlyTheFloorsNobodyMappedOneFor() throws {
        let oculus = try #require(VenueFloorSigns.venues.first { $0.name.contains("World Trade") })
        let outline = IndoorViewModel.square(around: oculus.center, halfSide: 50)
        #expect(VenueFloorSigns.adding(to: [:], outline: outline, floors: [-2, -1, 0, 1]) == [-2: "C2", -1: "C1", 0: "L1"])
        #expect(VenueFloorSigns.adding(to: [-1: "Balcony"], outline: outline, floors: [-1]) == [-1: "Balcony"])
        #expect(VenueFloorSigns.adding(to: [1: "C1"], outline: outline, floors: [-1, 1]) == [1: "C1"], "never two floors by one name")
        #expect(VenueFloorSigns.adding(to: [:], outline: IndoorViewModel.square(around: at(0, 0), halfSide: 50), floors: [-1]).isEmpty)
    }

    /// Siam Paragon's floor 1 is M, so its cinema on 6 is signed 5F: counting would be a floor out.
    @Test func mallsSayWhatAppleMapsSays() throws {
        let siam = try #require(VenueFloorSigns.venues.first { $0.name == "Siam Paragon" })
        let outline = IndoorViewModel.square(around: siam.center, halfSide: 50)
        #expect(VenueFloorSigns.adding(to: [:], outline: outline, floors: [-1, 0, 1, 2, 4, 6]) == [-1: "BF", 0: "GF", 1: "MF", 2: "1F", 4: "3F", 6: "5F"])
        let wolfchase = try #require(KnownVenue.bundled.first { $0.name == "Wolfchase Galleria" })
        #expect(VenueFloorSigns.venue(in: IndoorViewModel.square(around: wolfchase.center, halfSide: 100))?.signs == [0: "LL", 1: "UL"])
        // Lehigh's rooms count from L: its floor 1 is OpenStreetMap's 1, not its 0.
        let lehigh = try #require(KnownVenue.bundled.first { $0.name == "Health, Science, and Technology Building" })
        #expect(VenueFloorSigns.venue(in: IndoorViewModel.square(around: lehigh.center, halfSide: 30))?.signs == [0: "L", 1: "1", 2: "2"])
        for venue in VenueFloorSigns.venues { #expect(Set(venue.signs.values).count == venue.signs.count, "\(venue.name)") }
    }

    @Test func aRoomNumberIsNotAStore() {
        for name in ["150A", "12b", "207"] { #expect(!IndoorViewModel.isTenantName(name), "\(name)") }
        for name in ["7-Eleven", "2XU", "Macy's", "99 Ranch"] { #expect(IndoorViewModel.isTenantName(name), "\(name)") }
    }

    @Test func theGroundFloorsWordsFollowTheCountry() {
        #expect(StatedFloor.floor(in: "Ground Floor, Bullring, Birmingham", groundIsOne: false) == 0)
        #expect(StatedFloor.floor(in: "First Floor, Bullring, Birmingham", groundIsOne: false) == 1)
        #expect(StatedFloor.floor(in: "Upper Level, Bullring", groundIsOne: false) == nil)
        #expect(StatedFloor.floor(in: "Level 2, Bullring", groundIsOne: false) == 2)
    }
}

/// The venues outside New York open on a plan of their own with named places, from the built cells.
@MainActor final class WorldVenuePlanTests: XCTestCase {
    func testEveryStationMallAndHallOutsideTheUSHasAPlan() async throws {
        let first = try XCTUnwrap(KnownVenue.bundled.firstIndex { $0.shortName == "ZRH" })
        let venues = KnownVenue.bundled[first...].filter { !$0.isAirport && !KnownVenue.world.contains($0) }
        XCTAssertEqual(venues.count, 35)
        try await openPlans(venues)
    }

    /// Campus and public buildings listed as halls in batch 25 (#182).
    func testEveryCampusBuildingInBatch25HasAPlan() async throws {
        let names: Set<String> = ["TCC Southeast", "Health, Science, and Technology Building", "Southwest Justice Center",
                                  "Cedar Point Center", "Foundation Hall", "Hayes Hall", "Central Hall", "Vista Grande Dining Complex"]
        let venues = KnownVenue.bundled.filter { names.contains($0.shortName) }
        XCTAssertEqual(venues.count, names.count)
        try await openPlans(venues)
    }

    /// Venues with real floors to pick from, and fewer than four named places on them in
    /// OpenStreetMap (2026-12-28). They still have to open their floors; one that gains a fourth
    /// place fails here until it is taken off the list.
    private static let fewPlaces: Set<String> = [
        "Kings Plaza Shopping Center",  // Ulta Beauty on 0, Burlington on 3
        "Portland Union Station",       // the baggage claim and a restroom; the hall's rooms have no names
        "Barton Creek Square Mall",     // Apple on 1, two eateries on 2
        "Lenox Square",                 // Macy's and Apple on 3, one eatery on 1
        "Park Meadows Retail Resort",   // Apple on 0, two stores on 1
        "Woodfield Mall",               // Uniqlo and Zellano Home on 0, Primark on 1
    ]

    // Two halves, so the two can run side by side.
    // Yokohama's and Salzburg's buildings are mapped in pieces, none with enough in it to be a plan: they
    // have Browse and their places, no floors.
    func testEveryWorldStationHasAPlan() async throws {
        try await openPlans(KnownVenue.world.filter { $0.kind == .station && !["Yokohama", "Salzburg Hbf"].contains($0.shortName) })
    }
    func testEveryWorldMallHasAPlan() async throws { try await openPlans(KnownVenue.world.filter { $0.kind == .mall }) }

    /// An airport's directory is there whether or not Mapbox draws its plan.
    func testEveryWorldAirportHasADirectory() async throws {
        for venue in KnownVenue.world where venue.isAirport {
            let model = try await opened(venue) { !$0.directoryPOIs.isEmpty }
            XCTAssertEqual(model.knownVenue, venue)
            XCTAssertTrue(model.isAtAirport, venue.shortName)
            let rows = model.directoryPOIs
            XCTAssertGreaterThanOrEqual(rows.filter { $0.category != .parking && $0.category != .ground }.count, 5, venue.shortName)
            print("DIRECTORY \(venue.shortName): \(rows.filter { $0.category == .gate }.count) gates, \(rows.count) rows, \(rows.filter { !$0.floors.isEmpty }.count) on floors")
            model.cameraChanged(center: venue.center, distance: 50_000)
        }
    }

    private func opened(_ venue: KnownVenue, until isReady: (IndoorViewModel) -> Bool) async throws -> IndoorViewModel {
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        StubURLProtocol.reset()
        model.cameraChanged(center: venue.center, distance: 500)
        let deadline = Date().addingTimeInterval(5)
        while !isReady(model), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        return model
    }

    private func openPlans(_ venues: [KnownVenue]) async throws {
        for venue in venues {
            let model = try await opened(venue) { !$0.levels.isEmpty }
            model.show(applePlaces: [])
            XCTAssertEqual(model.knownVenue, venue)
            let placed = model.pois.filter { !$0.floors.isEmpty }.count
            if Self.fewPlaces.contains(venue.shortName) {
                XCTAssertTrue((2..<4).contains(placed), "\(venue.name): \(placed) places on floors")
            } else {
                XCTAssertGreaterThanOrEqual(placed, 4, venue.name)
            }
            let labels = model.levels.map(\.label)
            XCTAssertFalse(labels.isEmpty, "\(venue.name) has no floors")
            XCTAssertEqual(Set(labels).count, labels.count, "\(venue.name): \(labels)")
            print("PLAN \(venue.name): \(labels.joined(separator: " ")) opens \(model.levels.first { $0.value == model.selectedLevel }?.label ?? "-") (\(model.pois.count))")
            model.cameraChanged(center: venue.center, distance: 5_000)
        }
    }
}
