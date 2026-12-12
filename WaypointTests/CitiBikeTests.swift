import CoreLocation
import XCTest
@testable import Waypoint

private actor BikeFixture {
    var requests: [URL] = []
    let time: Int

    init(time: Int) { self.time = time }

    func load(_ url: URL) throws -> Data {
        requests.append(url)
        if requests.count > 2 { throw URLError(.notConnectedToInternet) }
        let sites = ["Broadway & W 25 St", "W 26 St & 6 Ave", "Madison Ave & E 26 St", "W 22 St & 6 Ave", "Park Ave S & E 21 St"]
        let rows = sites.enumerated().compactMap { index, name -> String? in
            if url.lastPathComponent == "station_information.json" {
                return """
                {"station_id":"s\(index)","name":"\(name)","lat":\(40.742 + Double(index) * 0.001),"lon":-73.989}
                """
            }
            guard index != 4 else { return nil }
            return """
            {"station_id":"s\(index)","num_bikes_available":\(index == 0 ? 8 : 0),"num_docks_available":12,
            "is_installed":\(index == 2 ? 0 : 1),"is_renting":\(index == 1 ? 0 : 1),"is_returning":1,
            "last_reported":\(time - (index == 3 ? 900 : 30))}
            """
        }
        return Data("""
        {"last_updated":\(time),"ttl":60,"data":{"stations":[\(rows.joined(separator: ","))]}}
        """.utf8)
    }
}

final class CitiBikeTests: XCTestCase {
    func testStationStatesAndCache() async {
        let now = Date(timeIntervalSince1970: 1700000000)
        let fixture = BikeFixture(time: Int(now.timeIntervalSince1970))
        let service = CitiBikeService { try await fixture.load($0) }
        let center = CLLocationCoordinate2D(latitude: 40.742, longitude: -73.989)
        let first = await service.nearby(center, now: now)
        XCTAssertFalse(first.failed)
        XCTAssertEqual(first.stations.map { $0.availability(at: now) }, [
            .active(bikes: 8, docks: 12), .active(bikes: nil, docks: 12), .closed, .active(bikes: 0, docks: 12), .unknown
        ])
        XCTAssertEqual(first.stations[3].updated, now)
        XCTAssertEqual(first.stations[3].availability(at: now.addingTimeInterval(-61)), .unknown)
        let elsewhere = await service.nearby(.init(latitude: 0, longitude: 0), now: now.addingTimeInterval(59))
        XCTAssertTrue(elsewhere.stations.isEmpty)
        let retry = await service.nearby(center, now: now.addingTimeInterval(301))
        XCTAssertTrue(retry.failed)
        XCTAssertEqual(retry.stations.first?.availability(at: now.addingTimeInterval(301)), .stale)
        let requests = await fixture.requests
        XCTAssertEqual(requests.map(\.lastPathComponent), ["station_information.json", "station_status.json", "station_status.json"])
        XCTAssertTrue(requests.allSatisfy { $0.query == nil && $0.host == "gbfs.lyft.com" })
    }

    func testUnavailableFeeds() async {
        let service = CitiBikeService { _ in Data("{}".utf8) }
        let result = await service.nearby(.init(latitude: 40.742, longitude: -73.989))
        XCTAssertTrue(result.failed)
        XCTAssertTrue(result.stations.isEmpty)
    }
}

#if os(iOS)
import MapKit

extension CitiBikeTests {
    @MainActor
    func testStationCardPreservesDirectionsDestination() async throws {
        let item = MKMapItem(location: CLLocation(latitude: 40.742, longitude: -73.989), address: nil)
        item.name = "Citi Bike · Broadway & W 25 St"
        let search = SearchViewModel()
        search.selectBikeStation(item)
        let result = try XCTUnwrap(search.selectedResult)
        XCTAssertTrue(result.isBikeStation)
        XCTAssertTrue(result.mapItem === item)
        let detail = PlaceDetailViewModel()
        await detail.load(for: result)
        let place = try XCTUnwrap(detail.place)
        XCTAssertEqual(place.displayName?.text, item.name)
        XCTAssertEqual(place.coordinate?.latitude, item.location.coordinate.latitude)
        XCTAssertEqual(place.coordinate?.longitude, item.location.coordinate.longitude)
        XCTAssertFalse(place.isFromGoogle)
    }
}
#endif
