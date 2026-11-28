import CoreLocation
import XCTest
@testable import Waypoint

/// The OpenStreetMap prefetch for junctions ahead, against a fake network: a junction whose
/// Overpass request found the slot busy is asked again on a later fix, while the junction
/// being approached waits after a failed lookup, and with two junctions already queued.
/// Every request goes to the stub; Mapbox and Overpass both fail, so nothing is cached.
@MainActor
final class LanePrefetchRetryTests: XCTestCase {
    /// Open ocean, so no row the app stored for a real road can answer from disk.
    private let origin = CLLocationCoordinate2D(latitude: 10.0, longitude: -40.0)
    private let base = Date(timeIntervalSince1970: 2_000_000_000)

    override func setUp() {
        super.setUp()
        FailingNetwork.reset()
    }

    private func at(_ east: Double, _ north: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: origin.latitude + north / 111_320,
                               longitude: origin.longitude + east / (111_320 * cos(origin.latitude * .pi / 180)))
    }

    /// A straight route east with a step (and its turn) at each distance given.
    private func route(length: Double, steps: [(Double, String?)]) -> RouteOption {
        let marks = Set(stride(from: 0.0, through: length, by: 10)).union(steps.map(\.0)).sorted()
        var option = RouteOption(coordinates: marks.map { at($0, 0) }, travelTime: length / 15,
                                 distanceMeters: length, summary: "Lanes", transitSteps: [])
        option.steps = steps.map { s, maneuver in
            RouteStep(instruction: maneuver ?? "Arrive", distanceMeters: 0, startCoordinate: at(s, 0), maneuver: maneuver)
        }
        return option
    }

    private func service() -> (LaneGuidanceService, clock: () -> Void) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FailingNetwork.self]
        let lanes = LaneGuidanceService(session: URLSession(configuration: configuration))
        var now: TimeInterval = 1_000
        lanes.uptime = { now }
        return (lanes, { now += 5 })
    }

    /// The trip's clock, in seconds from `base`: the fix being taken is the time now.
    private final class Clock { var second = 0.0 }

    /// Drives the car along the route to `east`, then asks the lane service once.
    private func drive(_ navigation: NavigationViewModel, _ lanes: LaneGuidanceService, from start: Double, to east: Double,
                       clock: Clock) async {
        var e = start
        while e <= east {
            navigation.update(with: CLLocation(coordinate: at(e, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: base.addingTimeInterval(clock.second)))
            e += 15
            clock.second += 1
        }
        await lanes.refresh(for: navigation, course: 90)
    }

    /// Until the prefetch has finished, or two seconds.
    private func settle(_ lanes: LaneGuidanceService, until done: () -> Bool = { true }) async {
        for _ in 0..<100 {
            if !lanes.isPrefetching, done() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private func overpassAsked(about coordinate: CLLocationCoordinate2D) -> Bool {
        FailingNetwork.overpassBodies().contains { $0.contains("around:30,\(coordinate.latitude),\(coordinate.longitude)") }
    }

    /// The junction being approached fails (both sources down) and waits eight seconds; the one
    /// after it found the Overpass slot busy. Five seconds on the slot is free and the live
    /// junction has nothing about to run: the junction ahead is asked then, not left pending.
    func testPendingOSMPrefetchRunsWhileTheLiveLookupWaits() async {
        let r = route(length: 2_500, steps: [(0, "TURN_RIGHT"), (1_000, "TURN_LEFT"), (1_300, "TURN_RIGHT"), (2_500, nil)])
        let (lanes, advance) = service()
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        let clock = Clock()
        navigation.clock = { [base] in base.addingTimeInterval(clock.second) }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(2_500, 0))
        await drive(navigation, lanes, from: 450, to: 600, clock: clock)
        await settle(lanes) { lanes.pendingOSMPrefetchCount == 1 }
        XCTAssertEqual(FailingNetwork.overpassBodies().count, 1, "only the junction being approached asked OSM")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 1, "the junction ahead found the slot busy and waits")
        let ahead = r.steps[2].startCoordinate!
        XCTAssertFalse(overpassAsked(about: ahead))

        advance()
        await drive(navigation, lanes, from: 615, to: 615, clock: clock)
        await settle(lanes) { self.overpassAsked(about: ahead) }
        XCTAssertTrue(overpassAsked(about: ahead), "retried while the live junction waits out its failure")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 0)
        XCTAssertEqual(FailingNetwork.overpassBodies().count, 2, "the live junction is not asked again before its wait")
    }

    /// Two junctions ahead queued, both waiting for the slot: queuing two stops the search for
    /// more, not the retry. One is asked per free slot, the second on the fix after.
    func testPendingOSMPrefetchRunsWithTwoJunctionsQueued() async {
        let r = route(length: 3_000, steps: [(0, "TURN_RIGHT"), (1_000, "TURN_LEFT"), (1_300, "TURN_RIGHT"),
                                             (1_500, "TURN_LEFT"), (3_000, nil)])
        let (lanes, advance) = service()
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        let clock = Clock()
        navigation.clock = { [base] in base.addingTimeInterval(clock.second) }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(3_000, 0))
        await drive(navigation, lanes, from: 450, to: 600, clock: clock)
        await settle(lanes) { lanes.pendingOSMPrefetchCount == 2 }
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 2, "both junctions ahead wait for the slot")
        let first = r.steps[2].startCoordinate!, second2 = r.steps[3].startCoordinate!

        advance()
        await drive(navigation, lanes, from: 615, to: 615, clock: clock)
        await settle(lanes) { self.overpassAsked(about: first) && lanes.pendingOSMPrefetchCount == 1 }
        XCTAssertTrue(overpassAsked(about: first), "retried with two junctions queued")
        XCTAssertFalse(overpassAsked(about: second2), "one request per four-second slot")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 1)

        // Ten seconds on, the junction being approached is due its retry and keeps priority.
        advance()
        await drive(navigation, lanes, from: 630, to: 630, clock: clock)
        await settle(lanes) { lanes.pendingOSMPrefetchCount == 1 }
        XCTAssertTrue(overpassAsked(about: r.steps[1].startCoordinate!))
        XCTAssertEqual(FailingNetwork.overpassBodies().count, 3, "the live junction's retry, not the one ahead")
        XCTAssertFalse(overpassAsked(about: second2))

        // Failed twice, it waits five minutes: the next free slot is the junction ahead's.
        advance()
        await drive(navigation, lanes, from: 645, to: 645, clock: clock)
        await settle(lanes) { self.overpassAsked(about: second2) }
        XCTAssertTrue(overpassAsked(about: second2), "the second on the next free slot")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 0)
    }
}

/// Answers every request with a 500 and records Overpass request bodies. Nothing reaches the
/// network.
final class FailingNetwork: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bodies: [String] = []

    static func reset() { lock.withLock { bodies = [] } }
    static func overpassBodies() -> [String] { lock.withLock { bodies } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if request.url?.host?.contains("overpass") == true {
            var data = request.httpBody ?? Data()
            if data.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                var buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let read = stream.read(&buffer, maxLength: buffer.count)
                    if read <= 0 { break }
                    data.append(buffer, count: read)
                }
                stream.close()
            }
            let body = String(decoding: data, as: UTF8.self).removingPercentEncoding ?? ""
            Self.lock.withLock { Self.bodies.append(body) }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data())
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
