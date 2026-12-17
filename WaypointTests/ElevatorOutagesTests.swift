import CoreLocation
import XCTest
@testable import Waypoint

@MainActor
final class ElevatorOutagesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1000)
    private let inventory = Data("""
    [
      {"equipmentno":"EL1","elevatorsgtfsstopid":"127/725/902/A27/R16","linesservedbyelevator":"A/C/E","redundant":0},
      {"equipmentno":"EL2","elevatorsgtfsstopid":"127","linesservedbyelevator":"1","redundant":0},
      {"equipmentno":"EL290X","elevatorsgtfsstopid":"127/725/902/A27/R16","linesservedbyelevator":"A/C/E","redundant":1},
      {"equipmentno":"EL729X","elevatorsgtfsstopid":"229/418/A38/M22","linesservedbyelevator":"4/5","redundant":1}
    ]
    """.utf8)
    private let outages = Data("""
    [
      {"equipment":"EL1","equipmenttype":"EL","isupcomingoutage":"N"},
      {"equipment":"EL2","equipmenttype":"EL","isupcomingoutage":"Y"},
      {"equipment":"ES1","equipmenttype":"ES","isupcomingoutage":"N"}
    ]
    """.utf8)

    private func ride(_ line: String, _ from: String, _ to: String, vehicle: String = "SUBWAY") -> TransitStep {
        TransitStep(lineName: line, lineShortName: line, vehicle: vehicle, departureStop: from,
                    arrivalStop: to, numStops: nil, headsign: nil, color: nil,
                    departureCoordinate: CLLocationCoordinate2D(latitude: 40.75, longitude: -73.98))
    }

    func testComplexOnlyWarnsOnServedLinesAndIgnoresUpcomingAndEscalatorRows() throws {
        let report = try XCTUnwrap(ElevatorOutages.resolve(inventory: inventory, outages: outages, served: now, now: now))
        XCTAssertFalse(report.incomplete)
        let affected = ElevatorJourney([ride("A", "42 St-Port Authority Bus Terminal", "125 St", vehicle: "local_subway")])
        XCTAssertEqual(affected.warnings(report), ["Board at 42 St-Port Authority Bus Terminal"])
        XCTAssertFalse(affected.avoids(report))

        for step in [ride("1", "125 St", "Times Sq-42 St"), ride("7", "Grand Central-42 St", "Times Sq-42 St", vehicle: "Metro Rail")] {
            let other = ElevatorJourney([step])
            XCTAssertTrue(other.warnings(report).isEmpty)
            XCTAssertTrue(other.avoids(report))
        }
    }

    func testSharedStationIDStillRequiresTheLineAndExpressUsesBaseService() {
        let report = ElevatorOutages(linesByStation: ["621": ["6"]], incomplete: false, expires: .distantFuture)
        let express = ElevatorJourney([ride("6X", "Pelham Bay Park", "125 St")])
        let other = ElevatorJourney([ride("4", "Fulton St", "125 St")])
        XCTAssertEqual(express.warnings(report), ["Exit at 125 St"])
        XCTAssertTrue(other.avoids(report))
    }

    func testRedundantElevatorsDoNotBlockEvenTheLinesTheyServe() throws {
        let rows = Data("""
        [
          {"equipment":"EL290X","equipmenttype":"EL","isupcomingoutage":"N"},
          {"equipment":"EL729X","equipmenttype":"EL","isupcomingoutage":"N"}
        ]
        """.utf8)
        let report = try XCTUnwrap(ElevatorOutages.resolve(inventory: inventory, outages: rows, served: now, now: now))
        XCTAssertFalse(report.incomplete)
        XCTAssertTrue(report.linesByStation.isEmpty)
        XCTAssertTrue(ElevatorJourney([ride("A", "Fulton St", "42 St-Port Authority Bus Terminal")]).avoids(report))
        XCTAssertTrue(ElevatorJourney([ride("4", "125 St", "Fulton St")]).avoids(report))
    }

    func testIncompleteMappingKeepsKnownWarningsAndDisablesAlternatives() throws {
        let rows = Data("""
        [
          {"equipment":"EL1","equipmenttype":"EL","isupcomingoutage":"N"},
          {"equipment":"unknown","equipmenttype":"EL","isupcomingoutage":"N"}
        ]
        """.utf8)
        let report = try XCTUnwrap(ElevatorOutages.resolve(inventory: inventory, outages: rows, served: now, now: now))
        XCTAssertTrue(report.incomplete)
        XCTAssertEqual(ElevatorJourney([ride("A", "125 St", "42 St-Port Authority Bus Terminal")]).warnings(report),
                       ["Exit at 42 St-Port Authority Bus Terminal"])
        XCTAssertFalse(ElevatorJourney([ride("1", "125 St", "Times Sq-42 St")]).avoids(report))
    }

    func testCurrentOutagesRequiresOKAndValidHTTPDate() async {
        let url = URL(string: "https://example.org/outages")!
        let valid = "Thu, 01 Jan 1970 00:16:40 GMT"
        let payload = outages
        func response(_ status: Int, _ date: String?) async -> (Data, Date)? {
            await ElevatorOutages.currentOutages(url) { request in
                XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
                let headers = date.map { ["date": $0] }
                return (payload, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!)
            }
        }
        let ok = await response(200, valid)
        XCTAssertEqual(ok?.0, payload)
        XCTAssertEqual(ok?.1, now)
        let failure = await response(503, valid)
        let missing = await response(200, nil)
        let invalid = await response(200, "unknown")
        XCTAssertNil(failure)
        XCTAssertNil(missing)
        XCTAssertNil(invalid)
    }

    func testFailedRefreshPreservesNoticeUntilOriginalHTTPExpiry() throws {
        let served = now.addingTimeInterval(-300)
        let report = try XCTUnwrap(ElevatorOutages.resolve(inventory: inventory, outages: outages, served: served, now: now))
        XCTAssertFalse(report.incomplete)
        XCTAssertEqual(report.expires, served.addingTimeInterval(600))
        var notice = ElevatorNoticeState()
        notice.refresh(nil)
        XCTAssertTrue(notice.checked)
        XCTAssertNil(notice.current(at: now))
        notice.refresh(report)
        notice.refresh(nil)
        let retained = try XCTUnwrap(notice.current(at: report.expires.addingTimeInterval(-1)))
        XCTAssertEqual(retained.linesByStation, report.linesByStation)
        XCTAssertNil(notice.current(at: report.expires))
        XCTAssertNil(ElevatorOutages.resolve(inventory: inventory, outages: outages, served: served, now: report.expires))
        XCTAssertNil(ElevatorOutages.resolve(inventory: inventory, outages: outages, served: now.addingTimeInterval(301), now: now))
        XCTAssertNotNil(ElevatorOutages.resolve(inventory: inventory, outages: outages, served: now.addingTimeInterval(120), now: now),
                        "a phone clock two minutes slow still reads the report")
        XCTAssertNil(ElevatorOutages.resolve(inventory: inventory, outages: Data(), served: now, now: now))
    }

    func testSuccessfulEmptyRefreshClearsWarnings() throws {
        var notice = ElevatorNoticeState()
        notice.refresh(ElevatorOutages.resolve(inventory: inventory, outages: outages, served: now, now: now))
        notice.refresh(ElevatorOutages.resolve(inventory: inventory, outages: Data("[]".utf8), served: now, now: now))
        let current = try XCTUnwrap(notice.current(at: now))
        XCTAssertTrue(current.linesByStation.isEmpty)
        XCTAssertFalse(current.incomplete)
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
        let empty = ElevatorOutages(linesByStation: [:], incomplete: false, expires: .distantFuture)
        for step in [ride("B", "7 Av", "125 St"), ride("R", "36 St", "8 St-NYU"),
                     ride("L", "Bedford", "8 Av")] {
            let journey = ElevatorJourney([step])
            XCTAssertTrue(journey.unresolved)
            XCTAssertTrue(journey.stops.isEmpty)
            XCTAssertFalse(journey.avoids(empty))
        }
    }

    func testBothTransferPlatformsBoardingExitAndAlternatives() {
        let first = ride("J", "Flushing Av", "Fulton St")
        let second = ride("A", "Fulton St", "125 St")
        let journey = ElevatorJourney([first, second])
        let ids = Set(journey.stops.map(\.id))
        XCTAssertEqual(ids.count, 4)
        let transfers = journey.stops.filter { $0.role == "Transfer" }
        XCTAssertEqual(Set(transfers.map(\.id)).count, 2)
        for stop in transfers {
            let report = ElevatorOutages(linesByStation: [stop.id: [stop.line]], incomplete: false, expires: .distantFuture)
            XCTAssertEqual(journey.warnings(report), ["Transfer at Fulton St"])
            XCTAssertFalse(journey.avoids(report))
        }
        let lines = Dictionary(uniqueKeysWithValues: ids.map { ($0, Set(["A", "J"])) })
        let report = ElevatorOutages(linesByStation: lines, incomplete: false, expires: .distantFuture)
        XCTAssertEqual(journey.warnings(report), ["Board at Flushing Av", "Transfer at Fulton St", "Exit at 125 St"])
        XCTAssertFalse(journey.avoids(report))
        XCTAssertTrue(ElevatorJourney([ride("L", "Bedford Av", "Union Sq-14 St")]).avoids(report))
        XCTAssertFalse(ElevatorJourney([ride("L", "Bedford Av", "Union Sq-14 St"), ride("A", "Unknown", "125 St")]).avoids(report))
        var outside = first
        outside.departureCoordinate = nil
        XCTAssertTrue(ElevatorJourney([outside, ride("J", "Flushing Av", "Fulton St", vehicle: "BUS")]).stops.isEmpty)
    }
}
