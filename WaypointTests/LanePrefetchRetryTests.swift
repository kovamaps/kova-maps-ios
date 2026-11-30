import CoreLocation
import XCTest
@testable import Waypoint

/// The OpenStreetMap prefetch for junctions ahead, against a fake network: a junction whose
/// Overpass request found the slot busy is asked again on a later fix, while the junction
/// being approached waits after a failed lookup, and with two junctions already queued; and a
/// live retry that is due keeps the slot even when the prefetch is scheduled first.
/// Every request goes to the stub; Mapbox and Overpass both fail, so nothing is cached. The
/// service runs on a clock of the test's own (its sleeps move that clock, not real time), and
/// each step waits for the live load and the prefetch to finish rather than polling.
@MainActor
final class LanePrefetchRetryTests: XCTestCase {
    /// Open ocean, so no row the app stored for a real road can answer from disk.
    private var origin = CLLocationCoordinate2D(latitude: 10.0, longitude: -40.0)
    private let base = Date(timeIntervalSince1970: 2_000_000_000)

    override func setUp() {
        super.setUp()
        FailingNetwork.reset()
        HeldMapboxNetwork.close()
    }

    override func tearDown() {
        HeldMapboxNetwork.release()
        super.tearDown()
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

    /// The service's uptime, in seconds.
    private final class Uptime { var now: TimeInterval = 1_000 }

    /// The service on the stub network and a test clock; `advance` moves that clock five seconds.
    private func service(network: AnyClass = FailingNetwork.self) -> (LaneGuidanceService, advance: () -> Void) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [network, BlockGoogleURLProtocol.self]
        let uptime = Uptime()
        let clock = LaneGuidanceService.Clock(now: { uptime.now }, sleep: { uptime.now += $0 })
        let lanes = LaneGuidanceService(session: URLSession(configuration: configuration), clock: clock)
        return (lanes, { uptime.now += 5 })
    }

    /// The trip's clock, in seconds from `base`: the fix being taken is the time now.
    private final class TripClock { var second = 0.0 }

    private func trip(_ r: RouteOption, to end: Double) -> (NavigationViewModel, TripClock) {
        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        navigation.rerouter.fetch = { _ in nil }
        let clock = TripClock()
        navigation.clock = { [base] in base.addingTimeInterval(clock.second) }
        navigation.start(route: r, destinationName: "End", destinationCoordinate: at(end, 0))
        return (navigation, clock)
    }

    /// Drives the car along the route to `east`, one fix a second.
    private func move(_ navigation: NavigationViewModel, from start: Double, to east: Double, clock: TripClock) {
        var e = start
        while e <= east {
            navigation.update(with: CLLocation(coordinate: at(e, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                               course: 90, speed: 15, timestamp: base.addingTimeInterval(clock.second)))
            e += 15
            clock.second += 1
        }
    }

    /// Drives to `east`, then asks the lane service once and waits for the live load and the
    /// prefetch it scheduled to finish.
    private func drive(_ navigation: NavigationViewModel, _ lanes: LaneGuidanceService, from start: Double, to east: Double,
                       clock: TripClock) async {
        move(navigation, from: start, to: east, clock: clock)
        await lanes.refresh(for: navigation, course: 90)
        await lanes.prefetchFinished()
    }

    /// How many Overpass requests asked about the junction at `coordinate`.
    private func overpassRequests(about coordinate: CLLocationCoordinate2D) -> Int {
        FailingNetwork.overpassBodies().filter { $0.contains("around:30,\(coordinate.latitude),\(coordinate.longitude)") }.count
    }

    /// The junction being approached fails (both sources down) and waits eight seconds; the one
    /// after it found the Overpass slot busy. Five seconds on the slot is free and the live
    /// junction has nothing about to run: the junction ahead is asked then, not left pending.
    func testPendingOSMPrefetchRunsWhileTheLiveLookupWaits() async {
        let r = route(length: 2_500, steps: [(0, "TURN_RIGHT"), (1_000, "TURN_LEFT"), (1_300, "TURN_RIGHT"), (2_500, nil)])
        let (lanes, advance) = service()
        let (navigation, clock) = trip(r, to: 2_500)
        let live = r.steps[1].startCoordinate!, ahead = r.steps[2].startCoordinate!
        await drive(navigation, lanes, from: 450, to: 600, clock: clock)
        XCTAssertEqual(FailingNetwork.overpassBodies().count, 1, "only the junction being approached asked OSM")
        XCTAssertEqual(overpassRequests(about: live), 1)
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 1, "the junction ahead found the slot busy and waits")
        XCTAssertEqual(overpassRequests(about: ahead), 0)

        advance()
        await drive(navigation, lanes, from: 615, to: 615, clock: clock)
        XCTAssertEqual(overpassRequests(about: ahead), 1, "retried while the live junction waits out its failure")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 0)
        XCTAssertEqual(overpassRequests(about: live), 1, "the live junction is not asked again before its wait")
        XCTAssertEqual(FailingNetwork.overpassBodies().count, 2)
    }

    /// Two junctions ahead queued, both waiting for the slot: queuing two stops the search for
    /// more, not the retry. One is asked per free slot, the second on the fix after.
    func testPendingOSMPrefetchRunsWithTwoJunctionsQueued() async {
        let r = route(length: 3_000, steps: [(0, "TURN_RIGHT"), (1_000, "TURN_LEFT"), (1_300, "TURN_RIGHT"),
                                             (1_500, "TURN_LEFT"), (3_000, nil)])
        let (lanes, advance) = service()
        let (navigation, clock) = trip(r, to: 3_000)
        let live = r.steps[1].startCoordinate!, first = r.steps[2].startCoordinate!, second = r.steps[3].startCoordinate!
        await drive(navigation, lanes, from: 450, to: 600, clock: clock)
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 2, "both junctions ahead wait for the slot")

        advance()
        await drive(navigation, lanes, from: 615, to: 615, clock: clock)
        XCTAssertEqual(overpassRequests(about: first), 1, "retried with two junctions queued")
        XCTAssertEqual(overpassRequests(about: second), 0, "one request per four-second slot")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 1)

        // Ten seconds on, the junction being approached is due its retry and keeps priority.
        advance()
        await drive(navigation, lanes, from: 630, to: 630, clock: clock)
        XCTAssertEqual(overpassRequests(about: live), 2, "the live junction's retry")
        XCTAssertEqual(overpassRequests(about: second), 0, "not the junction ahead")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 1)
        XCTAssertEqual(FailingNetwork.overpassBodies().count, 3)

        // Failed twice, it waits five minutes: the next free slot is the junction ahead's.
        advance()
        await drive(navigation, lanes, from: 645, to: 645, clock: clock)
        XCTAssertEqual(overpassRequests(about: second), 1, "the second on the next free slot")
        XCTAssertEqual(overpassRequests(about: live), 2)
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 0)
    }

    /// The live junction's eight-second wait is over, but its retry has not claimed anything
    /// yet: the prefetch is scheduled at the start of each fix, before the live load reads the
    /// disk. Scheduled on its own (the live load held back at that point), the prefetch leaves
    /// the pending junction pending; then the live retry asks first.
    func testDueLiveRetryKeepsTheSlotWhenThePrefetchIsScheduledFirst() async {
        let r = route(length: 2_500, steps: [(0, "TURN_RIGHT"), (1_000, "TURN_LEFT"), (1_300, "TURN_RIGHT"), (2_500, nil)])
        let (lanes, advance) = service()
        let (navigation, clock) = trip(r, to: 2_500)
        let live = r.steps[1].startCoordinate!, ahead = r.steps[2].startCoordinate!
        await drive(navigation, lanes, from: 450, to: 600, clock: clock)
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 1)

        advance(); advance()
        move(navigation, from: 615, to: 615, clock: clock)
        lanes.schedulePrefetch(for: navigation)
        await lanes.prefetchFinished()
        XCTAssertEqual(overpassRequests(about: ahead), 0, "the due live retry keeps OpenStreetMap's slot")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 1, "still pending, not dropped")

        await lanes.refresh(for: navigation, course: 90)
        await lanes.prefetchFinished()
        XCTAssertEqual(overpassRequests(about: live), 2, "the live junction asked first")
        XCTAssertEqual(overpassRequests(about: ahead), 0)

        // Failed twice, the live junction waits five minutes: the junction ahead on the next slot.
        advance()
        await drive(navigation, lanes, from: 630, to: 630, clock: clock)
        XCTAssertEqual(overpassRequests(about: ahead), 1)
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 0)
    }

    /// The live junction's lookup fails and its retry falls due, then the junction is answered
    /// from a fresh row on disk (a prefetch or another trip stored it): that retry will never
    /// run, so it no longer holds OpenStreetMap's slot, and the junction ahead is asked on the
    /// next free slot instead of waiting out the step.
    func testFreshRowOnDiskEndsTheLiveRetrysHoldOnTheSlot() async throws {
        // Its own patch of ocean each run: a row left on disk by a crash before teardown can
        // never answer this or any other test's junction later.
        origin = CLLocationCoordinate2D(latitude: 11 + .random(in: 0..<1), longitude: -41 - .random(in: 0..<1))
        let r = route(length: 2_500, steps: [(0, "TURN_RIGHT"), (1_000, "TURN_LEFT"), (1_300, "TURN_RIGHT"), (2_500, nil)])
        let (lanes, advance) = service()
        let (navigation, clock) = trip(r, to: 2_500)
        let live = r.steps[1].startCoordinate!, ahead = r.steps[2].startCoordinate!
        await drive(navigation, lanes, from: 450, to: 600, clock: clock)
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 1)
        let stored = await lanes.storeFreshRowForLiveJunction()
        let key = try XCTUnwrap(stored)
        addTeardownBlock { await lanes.removeRow(forKey: key) }

        // Ten seconds on the retry is due; this fix the live junction answers from disk.
        advance(); advance()
        await drive(navigation, lanes, from: 615, to: 615, clock: clock)
        XCTAssertEqual(overpassRequests(about: live), 1, "answered from disk, not asked again")
        XCTAssertEqual(overpassRequests(about: ahead), 0, "the retry was still due as this fix's prefetch was scheduled")

        await drive(navigation, lanes, from: 630, to: 630, clock: clock)
        XCTAssertEqual(overpassRequests(about: ahead), 1, "the junction ahead on the next fix, not held off for the step")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 0)
        XCTAssertEqual(overpassRequests(about: live), 1)
    }

    /// A prefetch waiting on Mapbox for the junction ahead when the car passes the junction
    /// being approached (a new step): let go, its junction takes no OpenStreetMap slot and
    /// queues nothing once Mapbox fails. (That junction is now the one being approached, whose
    /// own lookup is not run here.)
    func testPrefetchLetGoAtANewStepTakesNoSlot() async throws {
        // The held network only sees a Mapbox request the app can build, which needs its token.
        try XCTSkipIf((Bundle.main.object(forInfoDictionaryKey: "MBXAccessToken") as? String ?? "").isEmpty, "no Mapbox token")
        let r = route(length: 2_500, steps: [(0, "TURN_RIGHT"), (1_000, "TURN_LEFT"), (1_300, "TURN_RIGHT"), (2_500, nil)])
        let (lanes, _) = service(network: HeldMapboxNetwork.self)
        let (navigation, clock) = trip(r, to: 2_500)
        let ahead = r.steps[2].startCoordinate!
        let started = expectation(description: "the prefetch's Mapbox request is out")
        started.assertForOverFulfill = false
        HeldMapboxNetwork.onStart = { started.fulfill() }
        move(navigation, from: 450, to: 600, clock: clock)
        lanes.schedulePrefetch(for: navigation)
        await fulfillment(of: [started], timeout: 10)

        move(navigation, from: 615, to: 1_050, clock: clock)
        XCTAssertEqual(navigation.currentStepIndex, 1, "past the junction at 1,000 m")
        lanes.schedulePrefetch(for: navigation)
        HeldMapboxNetwork.release()
        await lanes.prefetchFinished()
        XCTAssertEqual(overpassRequests(about: ahead), 0, "the old step's prefetch took no slot")
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 0, "and queued nothing")
    }

    /// A reroute while the live junction waits out its failure: the same junction comes back
    /// under the new route's key, and its backoff (kept by junction) stops the lookup without
    /// any record of it waiting. It is marked waiting again, so the junction ahead is asked on
    /// the next free slot rather than after the backoff.
    func testBackoffCarriedOverAReRouteDoesNotHoldThePrefetch() async {
        let steps: [(Double, String?)] = [(0, "TURN_RIGHT"), (1_000, "TURN_LEFT"), (1_300, "TURN_RIGHT"), (2_500, nil)]
        let r = route(length: 2_500, steps: steps)
        let (lanes, advance) = service()
        let (navigation, clock) = trip(r, to: 2_500)
        let live = r.steps[1].startCoordinate!, ahead = r.steps[2].startCoordinate!
        await drive(navigation, lanes, from: 450, to: 600, clock: clock)
        XCTAssertEqual(lanes.pendingOSMPrefetchCount, 1)
        navigation.reroute(to: route(length: 2_500, steps: steps))
        // Five seconds on: inside the eight-second wait.
        advance()
        await drive(navigation, lanes, from: 615, to: 630, clock: clock)
        await drive(navigation, lanes, from: 645, to: 645, clock: clock)
        XCTAssertEqual(overpassRequests(about: live), 1, "the live junction waits out its backoff")
        XCTAssertEqual(overpassRequests(about: ahead), 1, "the junction ahead is not held off by it")
    }
}

/// Answers every request with a 500 and records Overpass request bodies. Nothing reaches the
/// network. A failed lookup tries every server in `SpeedCameraService.overpassEndpoints` in
/// turn; only the first server's request is recorded, so each lookup counts once.
class FailingNetwork: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var bodies: [String] = []

    static func reset() { lock.withLock { bodies = [] } }
    static func overpassBodies() -> [String] { lock.withLock { bodies } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        if request.url?.host?.contains("overpass") == true,
           request.url?.absoluteString == SpeedCameraService.overpassEndpoints.first {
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

/// The stub network, with every Mapbox request held until `release()`: a prefetch can be
/// caught waiting on Mapbox. `onStart` is called as each one arrives.
final class HeldMapboxNetwork: FailingNetwork {
    private static let condition = NSCondition()
    nonisolated(unsafe) private static var open = true
    nonisolated(unsafe) static var onStart: (@Sendable () -> Void)?

    static func close() { condition.withLock { open = false; onStart = nil } }
    static func release() { condition.withLock { open = true; condition.broadcast() } }

    override func startLoading() {
        if request.url?.host?.contains("overpass") != true {
            let onStart = Self.condition.withLock { Self.onStart }
            onStart?()
            Self.condition.lock()
            while !Self.open { Self.condition.wait() }
            Self.condition.unlock()
        }
        super.startLoading()
    }
}
