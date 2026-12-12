import CoreLocation
import XCTest
@testable import Waypoint

@MainActor
final class ElevatorOutagesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1000)
    private let inventory = Data(#"[{"equipmentno":"EL1","elevatorsgtfsstopid":"A31/L01"},{"equipmentno":"EL2","elevatorsgtfsstopid":"123"}]"#.utf8)
    private let outages = Data(#"[{"equipment":"EL1","equipmenttype":"EL","isupcomingoutage":"N"},{"equipment":"EL2","equipmenttype":"EL","isupcomingoutage":"Y"},{"equipment":"ES1","equipmenttype":"ES","isupcomingoutage":"N"}]"#.utf8)

    private func feed(_ timestamp: Int = 999) -> Data {
        Data("""
        {"header":{"timestamp":\(timestamp)},"entity":[
          {"alert":{"informed_entity":[{"route_id":"6"},{"stop_id":"635N"},{"stop_id":"635"}],"header_text":{"translation":[{"text":"Elevator outage"}]}}},
          {"alert":{"informed_entity":[{"route_id":"6","stop_id":"619S"}],"header_text":{"translation":[{"text":"Elevator out of service"}]}}},
          {"alert":{"informed_entity":[{"route_id":"6"}],"header_text":{"translation":[{"text":"Elevator unavailable"}]}}},
          {"alert":{"informed_entity":[{"stop_id":"123"}],"header_text":{"translation":[{"text":"Elevator service restored"}]}}},
          {"alert":{"informed_entity":[{"stop_id":"123"}],"active_period":[{"end":1000}],"header_text":{"translation":[{"text":"Elevator outage"}]}}},
          {"alert":{"informed_entity":[{"stop_id":"123"}],"active_period":[{"start":1001}],"header_text":{"translation":[{"text":"Elevator outage"}]}}},
          {"alert":{"informed_entity":[{"agency_id":"other","stop_id":"123"}],"header_text":{"translation":[{"text":"Elevator outage"}]}}}
        ]}
        """.utf8)
    }

    func testStationOnlyAndCombinedSelectorsDoNotLeakAlongLine() {
        let snapshot = ElevatorOutages.resolve(alerts: feed(), inventory: inventory, outages: outages, served: now, now: now)
        XCTAssertEqual(snapshot.stations, ["635", "619", "A31", "L01"])
        XCTAssertFalse(snapshot.incomplete)
        XCTAssertEqual(MTARealtimeService.parseAlerts(feed(), routeID: "6", stations: ["635"], now: now), ["Elevator outage"])
        XCTAssertEqual(MTARealtimeService.parseAlerts(feed(), routeID: "6", stations: ["123"], now: now), ["Elevator service restored"])
    }

    func testExpiredMissingOrMalformedSourcesNeverClearAnIndependentWarning() {
        for bad in [feed(819), feed(1100), Data(), nil] {
            let partial = ElevatorOutages.resolve(alerts: bad, inventory: inventory, outages: outages, served: now, now: now)
            XCTAssertTrue(partial.incomplete)
            XCTAssertEqual(partial.stations, ["A31", "L01"])
        }
        let old = ElevatorOutages.resolve(alerts: nil, inventory: inventory, outages: outages, served: now.addingTimeInterval(-181), now: now)
        XCTAssertTrue(old.incomplete)
        XCTAssertTrue(old.stations.isEmpty)
        let partial = ElevatorOutages.resolve(alerts: feed(), inventory: nil, outages: outages, served: now, now: now)
        XCTAssertTrue(partial.incomplete)
        XCTAssertEqual(partial.stations, ["619", "635"])
    }

    func testInventoryExpiresAndFailedRefreshCanRetry() async {
        let cache = ElevatorOutages.InventoryCache()
        let data = inventory
        let first = await cache.read(now: now) { data }
        let hit = await cache.read(now: now.addingTimeInterval(7200)) { nil }
        let later = now.addingTimeInterval(21600)
        let miss = await cache.read(now: later) { Data("[]".utf8) }
        let retry = await cache.read(now: later) { data }
        XCTAssertEqual(first, data)
        XCTAssertEqual(hit, data)
        XCTAssertNil(miss)
        XCTAssertEqual(retry, data)
    }

    func testPartialAndAmbiguousNamesCannotWarnOrClear() {
        for step in [ride("B", "7 Av", "125 St"), ride("R", "36 St", "8 St-NYU"),
                     ride("L", "Bedford", "8 Av")] {
            let journey = ElevatorJourney([step])
            XCTAssertTrue(journey.unresolved)
            XCTAssertTrue(journey.stops.isEmpty)
            XCTAssertFalse(journey.avoids([]))
        }
    }

    private func ride(_ line: String, _ from: String, _ to: String, vehicle: String = "SUBWAY") -> TransitStep {
        TransitStep(lineName: line, lineShortName: line, vehicle: vehicle, departureStop: from,
                    arrivalStop: to, numStops: nil, headsign: nil, color: nil,
                    departureCoordinate: CLLocationCoordinate2D(latitude: 40.75, longitude: -73.98))
    }

    func testBothTransferPlatformsBoardingExitAndAlternatives() throws {
        let first = ride("J", "Flushing Av", "Fulton St")
        let second = ride("A", "Fulton St", "125 St")
        let journey = ElevatorJourney([first, second])
        let ids = Set(journey.stops.map(\.id))
        XCTAssertEqual(ids.count, 4)
        let transfers = journey.stops.filter { $0.role == "Transfer" }
        XCTAssertEqual(Set(transfers.map(\.id)).count, 2)
        for stop in transfers {
            XCTAssertEqual(journey.warnings([stop.id]), ["Transfer at Fulton St"])
            XCTAssertFalse(journey.avoids([stop.id]))
        }
        XCTAssertEqual(journey.warnings(ids), ["Board at Flushing Av", "Transfer at Fulton St", "Exit at 125 St"])
        XCTAssertFalse(journey.avoids(ids))
        XCTAssertTrue(ElevatorJourney([ride("L", "Bedford Av", "Union Sq-14 St")]).avoids(ids))
        XCTAssertFalse(ElevatorJourney([first, ride("A", "Unknown", "125 St")]).avoids(["999"]))
        var outside = first
        outside.departureCoordinate = nil
        XCTAssertTrue(ElevatorJourney([outside, ride("J", "Flushing Av", "Fulton St", vehicle: "BUS")]).stops.isEmpty)
    }
}
