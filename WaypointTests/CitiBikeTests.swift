import CoreLocation
import XCTest
@testable import Waypoint

private actor BikeFixture {
    private(set) var requests: [URL] = []
    var errors: [String: Int] = [:]
    var headers: [String: String] = [:]

    private var heldPath: String?
    private var held: CheckedContinuation<Void, Never>?
    private var watcher: CheckedContinuation<Void, Never>?

    /// The next request for `path` gets no answer until `release`.
    func hold(_ path: String) { heldPath = path }
    /// Returns once the held request is in.
    func waitUntilHeld() async {
        if held == nil { await withCheckedContinuation { watcher = $0 } }
    }
    func release() {
        held?.resume()
        held = nil
    }

    func respond(_ path: String, with code: Int) { errors[path] = code }
    func setHeaders(_ fields: [String: String]) { headers = fields }

    static let discovery = """
    {"data":{"en":{"feeds":[
      {"name":"station_information","url":"https://bikes.example/station_information.json"},
      {"name":"station_status","url":"https://bikes.example/station_status.json"}
    ]}}}
    """

    // A station and matching report from the open bkn GBFS 1.1 feed, plus edge cases.
    static let information = """
    {"last_updated":1797389119,"ttl":60,"version":"1.1","data":{"stations":[
      {"station_id":"removed","name":"Removed","lat":40.742,"lon":-73.989},
      {"station_id":"epoch","name":"Invalid timestamp","lat":40.7421,"lon":-73.989},
      {"station_id":"broken","lat":"invalid"},
      {"station_id":"daefc84c-1b16-4220-8e1f-10ea4866fdc7","name":"Broadway & W 25 St",
       "short_name":"6173.08","lon":-73.98918628692627,"lat":40.74286877312112,"region_id":"71",
       "capacity":109,"rental_methods":["KEY","CREDITCARD"],"has_kiosk":true,"station_type":"classic"},
      {"station_id":"frozen","name":"Frozen","lat":40.744,"lon":-73.989},
      {"station_id":"paused","name":"Paused","lat":40.745,"lon":-73.989},
      {"station_id":"closed","name":"Closed","lat":40.746,"lon":-73.989},
      {"station_id":"missing","name":"Missing","lat":40.747,"lon":-73.989},
      {"station_id":"limit","name":"At limit","lat":40.748,"lon":-73.989},
      {"station_id":"extra","name":"Seventh","lat":40.749,"lon":-73.989}
    ]}}
    """

    static let status = """
    {"last_updated":1797389119,"ttl":60,"version":"1.1","data":{"stations":[
      {"station_id":"removed","is_installed":0,"is_renting":0,"is_returning":0,
       "num_bikes_available":0,"num_docks_available":0,"last_reported":1797389119},
      {"station_id":"epoch","is_installed":1,"is_renting":1,"is_returning":1,
       "num_bikes_available":0,"num_docks_available":0,"last_reported":86400},
      null,{"station_id":"bad","last_reported":"unknown"},
      {"station_id":"daefc84c-1b16-4220-8e1f-10ea4866fdc7","num_bikes_available":51,
       "num_bikes_disabled":6,"num_docks_available":51,"num_docks_disabled":0,"is_installed":1,
       "is_renting":1,"is_returning":1,"last_reported":1797389013,"legacy_id":"3641",
       "num_ebikes_available":47,"num_scooters_available":0,"eightd_has_available_keys":false},
      {"station_id":"frozen","is_installed":1,"is_renting":1,"is_returning":1,
       "num_bikes_available":8,"num_docks_available":0,"last_reported":1797387918},
      {"station_id":"paused","is_installed":1,"is_renting":0,"is_returning":1,
       "num_bikes_available":8,"num_ebikes_available":4,"num_docks_available":12,"last_reported":1797389119},
      {"station_id":"closed","is_installed":1,"is_renting":0,"is_returning":0,
       "num_bikes_available":8,"num_docks_available":12,"last_reported":1797389119},
      {"station_id":"limit","is_installed":1,"is_renting":1,"is_returning":0,
       "num_bikes_available":7,"num_docks_available":12,"last_reported":1797387919}
    ]}}
    """

    func load(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        requests.append(url)
        if url.lastPathComponent == heldPath {
            heldPath = nil
            await withCheckedContinuation {
                held = $0
                watcher?.resume()
                watcher = nil
            }
        }
        // Suspend so concurrent callers reach the service while the requests are in flight.
        try await Task.sleep(for: .milliseconds(10))
        let body: String
        switch url.lastPathComponent {
        case "gbfs.json": body = Self.discovery
        case "station_information.json": body = Self.information
        case "station_status.json": body = Self.status
        default: throw URLError(.badURL)
        }
        return (Data(body.utf8), HTTPURLResponse(url: url, statusCode: errors[url.lastPathComponent] ?? 200,
                                                 httpVersion: nil, headerFields: headers)!)
    }
}

final class CitiBikeTests: XCTestCase {
    private let center = CLLocationCoordinate2D(latitude: 40.742, longitude: -73.989)
    // Deliberately years apart from the feed's clock.
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    func testFiltersUninstalledAndEpochBeforeRankingAndSkipsMalformedRows() async {
        let fixture = BikeFixture()
        let service = CitiBikeService(fetch: fixture.load)
        let result = await service.nearby(center, now: now)
        XCTAssertFalse(result.failed)
        XCTAssertEqual(result.stations.map(\.site.name),
                       ["Broadway & W 25 St", "Frozen", "Paused", "Closed", "Missing", "At limit"])
        XCTAssertEqual(result.stations.map { $0.availability(at: now) }, [
            .active(bikes: 4, ebikes: 47, docks: 51), .stale,
            .active(bikes: nil, ebikes: nil, docks: 12), .closed, .unknown,
            .active(bikes: 7, ebikes: nil, docks: nil)
        ])
        XCTAssertEqual(result.stations.first?.updated, now.addingTimeInterval(-106))
        XCTAssertEqual(result.stations.last?.availability(at: now.addingTimeInterval(1)), .stale)
    }

    func testStaleServerFeedWithFreshStationAndSkewedDeviceClock() async {
        let fixture = BikeFixture()
        await fixture.setHeaders(["Date": "Wed, 16 Dec 2026 02:50:19 GMT", "Age": "1"])
        let result = await CitiBikeService(fetch: fixture.load).nearby(center, now: now)
        XCTAssertEqual(result.stations.first?.availability(at: now), .stale)
    }

    func testConcurrentCallsShareEachDownloadAndRankLocally() async {
        let fixture = BikeFixture()
        let service = CitiBikeService(fetch: fixture.load)
        let (center, now) = (self.center, self.now)
        async let nearby = service.nearby(center, now: now)
        async let far = service.nearby(.init(latitude: 0, longitude: 0), now: now)
        let (first, second) = await (nearby, far)
        XCTAssertEqual(first.stations.count, 6)
        XCTAssertTrue(second.stations.isEmpty)
        _ = await service.nearby(center, now: now.addingTimeInterval(179))
        let requests = await fixture.requests
        XCTAssertEqual(requests.map(\.lastPathComponent).sorted(),
                       ["gbfs.json", "station_information.json", "station_status.json"])
        XCTAssertTrue(requests.dropFirst().allSatisfy { $0.host == "bikes.example" && $0.query == nil })
        _ = await service.nearby(center, now: now.addingTimeInterval(180))
        let refreshed = await fixture.requests
        XCTAssertEqual(refreshed.count, 4)
        XCTAssertEqual(refreshed.last?.lastPathComponent, "station_status.json")
    }

    func testInformationSurvivesRelaunchAndRefreshesDaily() async {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = BikeFixture()
        let service = CitiBikeService(cacheURL: url, fetch: fixture.load)
        _ = await service.nearby(center, now: now)
        let relaunched = CitiBikeService(cacheURL: url, fetch: fixture.load)
        let cached = await relaunched.nearby(center, now: now.addingTimeInterval(86_399))
        XCTAssertEqual(cached.stations.count, 6)
        let before = await fixture.requests
        XCTAssertEqual(before.filter { $0.lastPathComponent == "station_information.json" }.count, 1)
        _ = await relaunched.nearby(center, now: now.addingTimeInterval(86_400))
        let after = await fixture.requests
        XCTAssertEqual(after.filter { $0.lastPathComponent == "station_information.json" }.count, 2)
    }

    // MARK: The phone locked, or the section closed, while a download is out

    func testTheOnlyCallerCancelledDuringDiscoveryStartsNoStationDownload() async {
        let fixture = BikeFixture()
        await fixture.hold("gbfs.json")
        let service = CitiBikeService(fetch: fixture.load)
        let (center, now) = (self.center, self.now)
        let caller = Task { await service.nearby(center, now: now) }
        await fixture.waitUntilHeld()
        caller.cancel()
        await fixture.release()
        _ = await caller.value
        let requests = await fixture.requests
        XCTAssertEqual(requests.map(\.lastPathComponent), ["gbfs.json"])

        // Back on screen: the feeds, with the discovery already made.
        let result = await service.nearby(center, now: now)
        XCTAssertEqual(result.stations.count, 6)
        let all = await fixture.requests
        XCTAssertEqual(all.map(\.lastPathComponent).sorted(),
                       ["gbfs.json", "station_information.json", "station_status.json"])
    }

    func testAnotherCallerStillGetsBothFeedsWhenOneIsCancelledDuringDiscovery() async {
        let fixture = BikeFixture()
        await fixture.hold("gbfs.json")
        let service = CitiBikeService(fetch: fixture.load)
        let (center, now) = (self.center, self.now)
        let cancelled = Task { await service.nearby(center, now: now) }
        await fixture.waitUntilHeld()
        async let active = service.nearby(center, now: now)
        cancelled.cancel()
        await fixture.release()
        _ = await cancelled.value
        let result = await active
        XCTAssertFalse(result.failed)
        XCTAssertEqual(result.stations.count, 6)
        let requests = await fixture.requests
        XCTAssertEqual(requests.map(\.lastPathComponent).sorted(),
                       ["gbfs.json", "station_information.json", "station_status.json"])
    }

    func testADownloadAlreadyOutOutlivesTheCallerThatStartedIt() async {
        let fixture = BikeFixture()
        await fixture.hold("station_status.json")
        let service = CitiBikeService(fetch: fixture.load)
        let (center, now) = (self.center, self.now)
        let starter = Task { await service.nearby(center, now: now) }
        await fixture.waitUntilHeld()
        async let active = service.nearby(center, now: now)
        starter.cancel()
        await fixture.release()
        let result = await active
        _ = await starter.value
        XCTAssertFalse(result.failed)
        XCTAssertEqual(result.stations.count, 6)
        let requests = await fixture.requests
        XCTAssertEqual(requests.filter { $0.lastPathComponent == "station_status.json" }.count, 1)
    }

    func testACallerAlreadyCancelledAsksForNothing() async {
        let fixture = BikeFixture()
        let service = CitiBikeService(fetch: fixture.load)
        let (center, now) = (self.center, self.now)
        let caller = Task {
            while !Task.isCancelled { await Task.yield() }
            return await service.nearby(center, now: now)
        }
        caller.cancel()
        _ = await caller.value
        let requests = await fixture.requests
        XCTAssertTrue(requests.isEmpty)
    }

    func testStatusFailureKeepsSitesAndDoesNotRenewOldCounts() async {
        let fixture = BikeFixture()
        await fixture.respond("station_status.json", with: 503)
        let service = CitiBikeService(fetch: fixture.load)
        let partial = await service.nearby(center, now: now)
        XCTAssertTrue(partial.failed)
        XCTAssertFalse(partial.stations.isEmpty)
        XCTAssertTrue(partial.stations.allSatisfy { $0.availability(at: now) == .unknown })
        await fixture.respond("station_status.json", with: 200)
        let retry = await service.nearby(center, now: now)
        XCTAssertFalse(retry.failed)
        await fixture.respond("station_status.json", with: 429)
        let later = now.addingTimeInterval(301)
        let stale = await service.nearby(center, now: later)
        XCTAssertTrue(stale.failed)
        XCTAssertEqual(stale.stations.first?.availability(at: later), .stale)
        let requests = await fixture.requests
        XCTAssertEqual(requests.filter { $0.lastPathComponent == "station_information.json" }.count, 1)
    }

    func testDiscoveryFallbackAndInformationFailureKeepSuccessfulStatus() async {
        let fixture = BikeFixture()
        await fixture.respond("gbfs.json", with: 404)
        await fixture.respond("station_information.json", with: 500)
        let service = CitiBikeService(fetch: fixture.load)
        let first = await service.nearby(center, now: now)
        XCTAssertTrue(first.failed)
        XCTAssertTrue(first.stations.isEmpty)
        await fixture.respond("station_information.json", with: 200)
        let retry = await service.nearby(center, now: now)
        XCTAssertFalse(retry.failed)
        XCTAssertEqual(retry.stations.first?.availability(at: now), .active(bikes: 4, ebikes: 47, docks: 51))
        let requests = await fixture.requests
        XCTAssertTrue(requests.dropFirst().allSatisfy { $0.host == "gbfs.lyft.com" })
        XCTAssertEqual(requests.filter { $0.lastPathComponent == "station_status.json" }.count, 1)
    }
}

#if os(iOS)
import MapKit

extension CitiBikeTests {
    @MainActor
    func testStationCardPreservesDirectionsDestination() async throws {
        let item = MKMapItem(location: CLLocation(latitude: 40.742, longitude: -73.989), address: nil)
        item.name = "Bike share · Broadway & W 25 St"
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
