import CoreLocation
import XCTest
@testable import Waypoint

/// Speed limits and lane markings are static infrastructure, so they're cached to disk by place
/// rather than by trip. These prove the second drive down a road costs no network — and, just as
/// importantly, that a failed lookup is never written down as "nothing here".
@MainActor
final class StaticDataCacheTests: XCTestCase {

    override func setUp() {
        super.setUp()
        CountingURLProtocol.reset()
    }

    override func tearDown() {
        CountingURLProtocol.reset()
        super.tearDown()
    }

    /// Somewhere outside the United States (the Canadian prairies), so only the Overpass query
    /// runs: inside the US a tile also asks our own database, which the stub can't answer. Different
    /// every run, so a previous run's cache file can't make this pass for the wrong reason.
    private func freshRoad() -> [CLLocationCoordinate2D] {
        let latitude = Double.random(in: 52...56)
        let longitude = Double.random(in: -110...(-100))
        return (0..<12).map {
            CLLocationCoordinate2D(latitude: latitude + Double($0) * 0.0005, longitude: longitude)
        }
    }

    private func service() -> SpeedLimitService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CountingURLProtocol.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        // No Mapbox token: this test is about the Overpass tile cache, and a real token in the build
        // would add a Map Matching request the stubbed Overpass reply can't answer.
        return SpeedLimitService(session: URLSession(configuration: configuration), matchingToken: "")
    }

    func testASecondDriveDownTheSameRoadCostsNoNetwork() async throws {
        CountingURLProtocol.handler = { _ in (200, Self.overpassResponse) }
        let road = freshRoad()

        // Held, not temporary: prefetch's task captures the service weakly, so a discarded one
        // would simply never run.
        let firstDrive = service()
        firstDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()
        let first = CountingURLProtocol.count
        XCTAssertGreaterThan(first, 0, "The first drive has to actually ask Overpass")

        // A brand new service, exactly like a relaunch or tomorrow's commute.
        let secondDrive = service()
        secondDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()

        XCTAssertEqual(CountingURLProtocol.count, first, "A cached tile must not hit the network again")
    }

    /// The dangerous failure mode: caching a timeout as "this road has no posted limit" would
    /// blank the sign there for a month.
    func testAFailedLookupIsNotCachedAsAnAnswer() async throws {
        CountingURLProtocol.handler = { _ in (500, Data()) }
        let road = freshRoad()

        let failedDrive = service()
        failedDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()
        let afterFailure = CountingURLProtocol.count
        XCTAssertGreaterThan(afterFailure, 0)

        // Now the endpoint recovers. The tile must be re-asked, not served as an empty answer.
        CountingURLProtocol.handler = { _ in (200, Self.overpassResponse) }
        let recoveredDrive = service()
        recoveredDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()

        XCTAssertGreaterThan(
            CountingURLProtocol.count, afterFailure,
            "A failed query must not be remembered as 'no speed limits here'"
        )
    }

    /// The tile cache records an answer for ~1.1km of ground, so the query behind it has to cover
    /// ~1.1km of ground. It used to ask Overpass only about 20m circles around the route's own
    /// samples, which meant a drive down one street wrote "this is everything in the tile" while
    /// holding one street's worth of roads — and the next drive down a parallel street in that
    /// tile trusted it and showed no limit at all.
    ///
    /// The stub here answers by area like the real endpoint does, so a query that doesn't cover
    /// the second street genuinely can't return it.
    func testDrivingOneStreetCachesTheRestOfTheTileToo() async throws {
        let origin = Self.randomTileOrigin()
        let driven = Self.street(in: origin, lonOffset: 0.001)
        let parallel = Self.street(in: origin, lonOffset: 0.006)   // ~400m east, same tile
        CountingURLProtocol.handler = { request in
            (200, Self.overpassResponse(for: request, roads: [(driven, "45 mph"), (parallel, "25 mph")]))
        }

        let firstDrive = service()
        firstDrive.prefetch(along: driven, metresRemaining: 5_000)
        try await settle()
        let afterFirstDrive = CountingURLProtocol.count
        XCTAssertGreaterThan(afterFirstDrive, 0, "The first drive has to actually ask Overpass")

        let secondDrive = service()
        secondDrive.prefetch(along: parallel, metresRemaining: 5_000)
        try await settle()
        await secondDrive.refreshIfNeeded(at: CLLocation(latitude: parallel[3].latitude,
                                                         longitude: parallel[3].longitude))

        XCTAssertEqual(
            CountingURLProtocol.count, afterFirstDrive,
            "The tile was already cached, so nothing here should reach the network"
        )
        XCTAssertEqual(
            secondDrive.speedLimitKph, 40,
            "25 mph on a street inside an already-cached tile has to come back from the cache"
        )
    }

    /// A tile origin on the 0.01 grid, far from NYC so only Overpass runs, and different every run
    /// so yesterday's cache file can't make this pass for the wrong reason.
    private static func randomTileOrigin() -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(
            latitude: Double(Int.random(in: 5_200...5_600)) * 0.01,
            longitude: Double(Int.random(in: -11_000...(-10_000))) * 0.01
        )
    }

    /// Ten points running north inside one tile, offset east by `lonOffset`.
    private static func street(in origin: CLLocationCoordinate2D, lonOffset: Double) -> [CLLocationCoordinate2D] {
        (0..<10).map {
            CLLocationCoordinate2D(
                latitude: origin.latitude + 0.001 + Double($0) * 0.0002,
                longitude: origin.longitude + lonOffset
            )
        }
    }

    /// Answers an Overpass query the way Overpass does: only roads inside an area the query
    /// actually asked about. A bbox-less query (the old `way(around:...)` form) matches nothing.
    nonisolated private static func overpassResponse(
        for request: URLRequest,
        roads: [([CLLocationCoordinate2D], String)]
    ) -> Data {
        let boxes = queriedBoxes(in: request)
        let elements = roads.filter { road, _ in
            guard let point = road.first else { return false }
            return boxes.contains { box in
                point.latitude >= box.0 && point.latitude <= box.2
                    && point.longitude >= box.1 && point.longitude <= box.3
            }
        }.map { road, maxspeed -> String in
            let geometry = road.map { #"{"lat":\#($0.latitude),"lon":\#($0.longitude)}"# }.joined(separator: ",")
            return #"{"type":"way","tags":{"maxspeed":"\#(maxspeed)"},"geometry":[\#(geometry)]}"#
        }
        return Data(#"{"elements":[\#(elements.joined(separator: ","))]}"#.utf8)
    }

    /// The `way(south,west,north,east)` clauses in the request body.
    nonisolated private static func queriedBoxes(in request: URLRequest) -> [(Double, Double, Double, Double)] {
        let body = requestBody(of: request).removingPercentEncoding ?? ""
        let pattern = #"way\((-?\d+\.?\d*),(-?\d+\.?\d*),(-?\d+\.?\d*),(-?\d+\.?\d*)\)"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(body.startIndex..., in: body)
        return regex.matches(in: body, range: range).compactMap { match in
            let numbers = (1...4).compactMap { index -> Double? in
                guard let sub = Range(match.range(at: index), in: body) else { return nil }
                return Double(body[sub])
            }
            guard numbers.count == 4 else { return nil }
            return (numbers[0], numbers[1], numbers[2], numbers[3])
        }
    }

    /// `URLProtocol` gets the body as a stream rather than as `httpBody`.
    nonisolated private static func requestBody(of request: URLRequest) -> String {
        if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
        guard let stream = request.httpBodyStream else { return "" }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while stream.hasBytesAvailable {
            let read = stream.read(&buffer, maxLength: buffer.count)
            if read <= 0 { break }
            data.append(buffer, count: read)
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Overpass stops at the element cap without saying so, so a reply sitting exactly on it is a
    /// prefix rather than an answer. Filing it would rebuild the parallel-street bug inside one
    /// dense tile: an entry claiming to hold everything while holding the first N roads.
    func testATruncatedReplyIsNotFiledAsTheTilesWholeAnswer() async throws {
        let saturated = Self.overpassElements(count: SpeedLimitService.overpassElementCap)
        CountingURLProtocol.handler = { _ in (200, saturated) }
        let road = freshRoad()

        let firstDrive = service()
        firstDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()
        let afterFirstDrive = CountingURLProtocol.count
        XCTAssertGreaterThan(afterFirstDrive, 0)

        let secondDrive = service()
        secondDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()

        XCTAssertGreaterThan(
            CountingURLProtocol.count, afterFirstDrive,
            "A possibly-clipped reply must be re-asked, not trusted as the tile's full answer"
        )
    }

    /// `count` ways, each a valid two-point road, to stand a reply up against the cap.
    nonisolated private static func overpassElements(count: Int) -> Data {
        let elements = (0..<count).map { index -> String in
            let latitude = 45.0 + Double(index) * 0.00001
            return #"{"type":"way","tags":{"maxspeed":"30"},"geometry":[{"lat":\#(latitude),"lon":-105.0},{"lat":\#(latitude + 0.00001),"lon":-105.0}]}"#
        }
        return Data(#"{"elements":[\#(elements.joined(separator: ","))]}"#.utf8)
    }

    /// The two sources fail independently, so they're cached independently. Filing the union
    /// under one key meant a flaky Overpass threw away a good NYC DOT reply for the same ground —
    /// safe, but it re-asked both on every drive through the city, which is where Overpass
    /// rate-limits hardest and where DOT carries the residential streets OSM leaves blank.
    func testOneSourceFailingDoesNotThrowAwayTheOthersAnswer() async throws {
        let counts = HostCounts()
        let road = Self.freshNYCStreet()
        CountingURLProtocol.handler = { request in
            counts.record(request.url?.host)
            if request.url?.host?.contains("cityofnewyork") == true { return (500, Data()) }
            return (200, Self.overpassResponse(for: request, roads: [(road, "25 mph")]))
        }

        let firstDrive = service()
        firstDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()
        let overpassAfterFirstDrive = counts.count(forHostContaining: "overpass")
        let dotAfterFirstDrive = counts.count(forHostContaining: "cityofnewyork")
        XCTAssertGreaterThan(overpassAfterFirstDrive, 0, "A NYC road has to ask Overpass")
        XCTAssertGreaterThan(dotAfterFirstDrive, 0, "...and DOT")

        let secondDrive = service()
        secondDrive.prefetch(along: road, metresRemaining: 5_000)
        try await settle()

        XCTAssertEqual(
            counts.count(forHostContaining: "overpass"), overpassAfterFirstDrive,
            "Overpass answered, so its tiles stay cached even though DOT failed alongside it"
        )
        XCTAssertGreaterThan(
            counts.count(forHostContaining: "cityofnewyork"), dotAfterFirstDrive,
            "DOT failed, so only its tiles are re-asked"
        )
    }

    /// A street inside NYC — so both sources are consulted — in a different tile every run.
    private static func freshNYCStreet() -> [CLLocationCoordinate2D] {
        let origin = CLLocationCoordinate2D(
            latitude: Double(Int.random(in: 4_050...4_090)) * 0.01,
            longitude: Double(Int.random(in: -7_420...(-7_380))) * 0.01
        )
        return street(in: origin, lonOffset: 0.005)
    }

    /// `prefetch` is fire-and-forget, so give its task room to finish before counting.
    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(700))
    }

    private static let overpassResponse = Data("""
    {"elements":[
      {"type":"way","tags":{"maxspeed":"45 mph"},
       "geometry":[{"lat":45.0,"lon":-105.0},{"lat":45.001,"lon":-105.0}]}
    ]}
    """.utf8)
}

/// Counts requests so the cache's effect can be measured rather than asserted.
final class CountingURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) private(set) static var count = 0
    private static let lock = NSLock()

    static func reset() {
        lock.lock(); count = 0; handler = nil; lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { handler != nil }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock(); Self.count += 1; let handler = Self.handler; Self.lock.unlock()
        guard let handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Requests per host, so "OSM was re-asked but DOT wasn't" is something a test can check.
private final class HostCounts: @unchecked Sendable {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func record(_ host: String?) {
        lock.lock(); defer { lock.unlock() }
        counts[host ?? "", default: 0] += 1
    }

    func count(forHostContaining needle: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return counts.filter { $0.key.contains(needle) }.values.reduce(0, +)
    }
}
