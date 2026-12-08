import CoreLocation
import XCTest
@testable import Waypoint

/// Answers every Mapbox map-matching request with one intersection, at `junction`, carrying a
/// three-lane row whose right lane takes the exit; every other host gets a 404.
final class StubLaneProtocol: URLProtocol {
    nonisolated(unsafe) static var junction = CLLocationCoordinate2D()
    nonisolated(unsafe) static var mapboxRequests = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url, url.host == "api.mapbox.com" else {
            let response = HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        Self.mapboxRequests += 1
        let coords = url.path.components(separatedBy: "/").last!.components(separatedBy: ";").map {
            $0.components(separatedBy: ",").compactMap(Double.init)
        }
        let body: [String: Any] = [
            "code": "Ok",
            "tracepoints": coords.map { ["location": $0, "matchings_index": 0] },
            "matchings": [["legs": [["steps": [["intersections": [[
                "location": [Self.junction.longitude, Self.junction.latitude],
                "bearings": [90, 110, 270], "in": 2, "out": 1, "entry": [true, true, false],
                "lanes": [
                    ["valid": false, "indications": ["straight"]],
                    ["valid": false, "indications": ["straight"]],
                    ["valid": true, "active": true, "indications": ["slight right"]],
                ],
            ]]]]]]]],
        ]
        let data = try! JSONSerialization.data(withJSONObject: body)
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
final class LaneGuidanceEndToEndTests: XCTestCase {
    func testProbeEndToEnd() async {
        UserDefaults.standard.set(true, forKey: "KovaSpeedDiag")
        let diagURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("speed-diag.log")
        try? FileManager.default.removeItem(at: diagURL)
        let origin = CLLocationCoordinate2D(latitude: 28.30 + Double.random(in: 0..<0.1), longitude: -81.40)
        func at(_ e: Double, _ n: Double) -> CLLocationCoordinate2D {
            CLLocationCoordinate2D(latitude: origin.latitude + n / 111_320,
                                   longitude: origin.longitude + e / (111_320 * cos(origin.latitude * .pi / 180)))
        }
        // East along a highway for 2 km, then a 20° exit to the right.
        var coordinates: [CLLocationCoordinate2D] = stride(from: 0.0, through: 2_000, by: 10).map { at($0, 0) }
        coordinates += stride(from: 10.0, through: 400, by: 10).map { at(2_000 + $0 * cos(.pi / 9), -$0 * sin(.pi / 9)) }
        var route = RouteOption(coordinates: coordinates, travelTime: 100, distanceMeters: 2_400, summary: "Exit", transitSteps: [])
        route.steps = [
            RouteStep(instruction: "Take the exit", distanceMeters: 2_000, startCoordinate: coordinates[0], maneuver: "TURN_SLIGHT_RIGHT"),
            RouteStep(instruction: "Arrive", distanceMeters: 400, startCoordinate: at(2_000, 0), maneuver: "ARRIVE_STOP"),
        ]
        StubLaneProtocol.junction = at(2_000, 0)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubLaneProtocol.self]
        let lanes = LaneGuidanceService(session: URLSession(configuration: config))

        let navigation = NavigationViewModel()
        navigation.coastsAutomatically = false
        let base = Date(timeIntervalSince1970: 2_000_000_000)
        var now = base
        navigation.clock = { now }
        navigation.rerouter.fetch = { _ in nil }
        navigation.start(route: route, destinationName: "End", destinationCoordinate: coordinates.last!)
        var shown: [Int] = []
        var log: [String] = []
        for second in 0..<72 {
            now = base.addingTimeInterval(Double(second))
            let s = Double(second) * 28
            let fix = CLLocation(coordinate: at(s, 0), altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5,
                                 course: 90, speed: 28, timestamp: now)
            navigation.update(with: fix)
            lanes.updateVisibility(for: navigation)
            await lanes.refresh(for: navigation, course: 90)
            let visible = lanes.visibleLanes(forTrip: navigation.route?.id, step: navigation.currentStepIndex + 1)
            if visible != nil { shown.append(second) }
            log.append("s=\(second) d=\(navigation.distanceToNextManeuver.map { Int($0) } ?? -1) clean=\(navigation.isCleanlyOnRoute) shownKey=\(String(describing: lanes.shownKey?.step)) lanes=\(lanes.lanes.count) loaded=\(lanes.lanes(forTrip: navigation.route?.id, step: navigation.currentStepIndex + 1)?.count ?? -1) visible=\(visible?.count ?? -1)")
        }
        print(log.joined(separator: "\n"))
        print("DIAG:\n" + ((try? String(contentsOf: diagURL, encoding: .utf8)) ?? "none"))
        print("mapbox requests: \(StubLaneProtocol.mapboxRequests)")
        XCTAssertFalse(shown.isEmpty)
    }
}

@MainActor
final class LaneProbeRealTripTests: XCTestCase {
    func testProbeRealTrip() throws {
        let url = URL(fileURLWithPath: "/private/tmp/claude-501/-Users-danielguzman--t3-worktrees-personalproject1-t3-eb0d52be-257fb05e3e653b95/4c86ec03-e50b-4d17-9e87-706c3c050be9/scratchpad/duo/active-trip.json")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let coords = (json["coordinates"] as! [[String: Double]]).map { CLLocationCoordinate2D(latitude: $0["latitude"]!, longitude: $0["longitude"]!) }
        let steps = (json["steps"] as! [[String: Any]]).map { s -> RouteStep in
            let st = s["start"] as! [String: Double]
            return RouteStep(instruction: s["instruction"] as! String, distanceMeters: s["distanceMeters"] as! Double,
                             startCoordinate: CLLocationCoordinate2D(latitude: st["latitude"]!, longitude: st["longitude"]!),
                             maneuver: s["maneuver"] as? String)
        }
        var route = RouteOption(coordinates: coords, travelTime: 1390, distanceMeters: 8890, summary: "x", transitSteps: [])
        route.steps = steps
        let navigation = NavigationViewModel()
        navigation.start(route: route, destinationName: "x", destinationCoordinate: coords.last!)
        for j in 1..<steps.count {
            let pivot = navigation.routeIndex(ofStep: j)
            let junction = LaneGuidanceService.junction(route: coords, pivot: pivot, at: steps[j].startCoordinate!,
                                                         maneuver: steps[j - 1].maneuver, bearing: nil)
            print("PROBE step \(j) pivot=\(pivot ?? -1) junction=\(junction != nil) \(steps[j - 1].instruction)")
        }
    }
}
