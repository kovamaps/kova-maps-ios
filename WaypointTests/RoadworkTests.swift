import CoreLocation
import XCTest
@testable import Waypoint

final class RoadworkTests: XCTestCase {
    private let sample = Data(#"""
    {"type":"FeatureCollection","features":[
      {"id":"line","geometry":{"type":"LineString","coordinates":[[-74.2,40.7],[-74.3,40.8]]},"properties":{"core_details":{"event_type":"work-zone","road_names":["I-95"],"direction":"northbound","description":"Bridge repairs"},"vehicle_impact":"all-lanes-closed","start_date":"2026-11-08T00:00:00.123Z","end_date":"2026-11-09T12:00:00Z"}},
      {"id":42,"geometry":{"type":"Point","coordinates":[-74.1,40.6]},"properties":{"core_details":{"event_type":"work-zone"},"vehicle_impact":"some-lanes-closed"}},
      {"id":"expired","geometry":{"type":"MultiPoint","coordinates":[[-74.0,40.5],[-75,41]]},"properties":{"core_details":{"event_type":"detour"},"end_date":"2020-01-01T00:00:00Z"}},
      {"id":"bad","geometry":{"type":"Point","coordinates":[999,40]},"properties":{"core_details":{"event_type":"work-zone"}}}
    ]}
    """#.utf8)

    func testNormalizationAndActivity() throws {
        let events = try RoadworkEvent.parse(sample, source: "NJIT", sourceID: "nj")
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-08T12:00:00Z"))
        XCTAssertEqual(events.count, 3)
        XCTAssertEqual(events.map(\.kind), [.closure, .laneClosure, .roadwork])
        XCTAssertEqual(events.map(\.id), ["nj:line", "nj:42", "nj:expired"])
        XCTAssertEqual(events[0].coordinate.latitude, 40.7)
        XCTAssertEqual(events[0].coordinate.longitude, -74.2)
        XCTAssertEqual(events[1].coordinate.longitude, -74.1)
        XCTAssertEqual(events[2].coordinate.latitude, 40.5)
        XCTAssertEqual(events[0].roadName, "I-95")
        XCTAssertEqual(events[0].description, "Bridge repairs")
        XCTAssertNotNil(events[0].startDate)
        XCTAssertNotNil(events[0].endDate)
        XCTAssertTrue(events[0].isActive(now: now))
        XCTAssertTrue(events[1].isActive(now: now))
        XCTAssertFalse(events[2].isActive(now: now))
        XCTAssertFalse(events[0].isActive(now: now.addingTimeInterval(-172_800)))
        XCTAssertEqual(try RoadworkEvent.parse(sample, source: "Renamed", sourceID: "nj").map(\.id), events.map(\.id))
        XCTAssertNotEqual(try RoadworkEvent.parse(sample, source: "NJIT", sourceID: "other")[0].id, events[0].id)
    }

    @MainActor func testStateSelection() {
        let locations = [("MN", 44.98, -93.26), ("NJ", 40.73, -74.17), ("WA", 47.61, -122.33), ("AZ", 33.45, -112.07), ("FL", 28.54, -81.38)]
        for (state, lat, lon) in locations {
            let selected = RoadworkFeedDirectory.bundled.filter { $0.covers(CLLocationCoordinate2D(latitude: lat, longitude: lon)) }
            XCTAssertEqual(selected.map(\.state), [state])
        }
        let outside = CLLocationCoordinate2D(latitude: 0, longitude: 0)
        XCTAssertTrue(RoadworkFeedDirectory.bundled.allSatisfy { !$0.covers(outside) })
        let unknown = RoadworkFeedDirectory.Feed(state: "NY", name: "New feed", url: "https://example.com", format: "wzdx", enabled: true)
        XCTAssertTrue(unknown.covers(outside))
    }
}
