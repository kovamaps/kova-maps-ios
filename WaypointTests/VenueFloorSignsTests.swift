import CoreLocation
import Testing
import XCTest
@testable import Waypoint

/// One name per floor, whatever shows it (`VenueFloorSigns`, `IndoorViewModel.shownNames`).
@MainActor struct VenueFloorSignsTests {
    private func at(_ lat: Double, _ lon: Double) -> CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }

    @Test func countsTheGroundFloorAsTheCountryDoes() {
        for place in [at(40.7527, -73.9772), at(49.2263, -122.9998), at(43.6453, -79.3806), at(21.32, -157.92),
                      at(18.44, -66.0), at(25.9564, -80.1420), at(29.7395, -95.4635), at(32.7338, -117.1933), at(31.80, -106.40), at(61.17, -149.99), at(35.6812, 139.7671), at(37.4602, 126.4407), at(1.3592, 103.9894)] {
            #expect(VenueFloorSigns.groundIsOne(at: place), "\(place)")
        }
        for place in [at(51.5032, -0.1123), at(48.8620, 2.3465), at(47.3780, 8.5400), at(45.4860, 9.2050),
                      at(-33.9375, 151.1660), at(22.3140, 113.9320), at(64.13, -21.94),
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

/// The venues added in #144 open on a plan of their own with named places, from the built cells.
@MainActor final class WorldVenuePlanTests: XCTestCase {
    func testEveryStationMallAndHallOutsideTheUSHasAPlan() async throws {
        let first = try XCTUnwrap(KnownVenue.bundled.firstIndex { $0.shortName == "ZRH" })
        let venues = KnownVenue.bundled[first...].filter { !$0.isAirport }
        XCTAssertEqual(venues.count, 35)
        for venue in venues {
            let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
            StubURLProtocol.reset()
            model.cameraChanged(center: venue.center, distance: 500)
            let deadline = Date().addingTimeInterval(5)
            while model.levels.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
            model.show(applePlaces: [])
            XCTAssertEqual(model.knownVenue, venue)
            XCTAssertGreaterThanOrEqual(model.pois.filter { !$0.floors.isEmpty }.count, 5, venue.name)
            let labels = model.levels.map(\.label)
            XCTAssertFalse(labels.isEmpty, "\(venue.name) has no floors")
            XCTAssertEqual(Set(labels).count, labels.count, "\(venue.name): \(labels)")
            print("PLAN \(venue.name): \(labels.joined(separator: " ")) (\(model.pois.count))")
            model.cameraChanged(center: venue.center, distance: 5_000)
        }
    }
}
