import XCTest
@testable import Waypoint

final class MapboxJourneyTimelineTests: XCTestCase {
    func testDurationProportions() {
        let result = MapboxJourneyTimeline.proportions([60, 180, 360])
        XCTAssertEqual(result[0], 0.1, accuracy: 0.000001)
        XCTAssertEqual(result[1], 0.3, accuracy: 0.000001)
        XCTAssertEqual(result[2], 0.6, accuracy: 0.000001)
    }

    func testUnknownDurationsDoNotInventTime() {
        XCTAssertEqual(MapboxJourneyTimeline.proportions([nil, 0, -1, .nan, .infinity, 60]),
                       [0, 0, 0, 0, 0, 1])
        XCTAssertEqual(MapboxJourneyTimeline.proportions([nil, 0]), [0, 0])
        XCTAssertEqual(MapboxJourneyTimeline.proportions([]), [])
    }

    func testOverflowSafeNormalization() {
        XCTAssertEqual(MapboxJourneyTimeline.proportions([Double.greatestFiniteMagnitude,
                                                         Double.greatestFiniteMagnitude]), [0.5, 0.5])
    }

    func testShortAndUnknownSegmentsRemainVisible() {
        let widths = MapboxJourneyTimeline.widths([60, 180, nil], available: 300, minimum: 20)
        XCTAssertEqual(widths, [80, 200, 20])
        XCTAssertEqual(widths.reduce(0, +), 300)
        XCTAssertEqual(MapboxJourneyTimeline.widths([60, 180], available: 10, minimum: 44), [5, 5])
        XCTAssertEqual(MapboxJourneyTimeline.widths([], available: 300, minimum: 44), [])
        XCTAssertEqual(MapboxJourneyTimeline.widths([nil, nil], available: 100, minimum: 20), [50, 50])
    }

    func testInvalidLayoutBoundsStayFinite() {
        XCTAssertEqual(MapboxJourneyTimeline.widths([60, nil], available: .nan, minimum: 20), [0, 0])
        XCTAssertEqual(MapboxJourneyTimeline.widths([60], available: -1, minimum: -10), [0])
    }

    func testMinuteLabels() {
        XCTAssertEqual(MapboxJourneyTimeline.durationLabel(20), "<1 min")
        XCTAssertEqual(MapboxJourneyTimeline.durationLabel(60), "1 min")
        XCTAssertEqual(MapboxJourneyTimeline.durationLabel(600), "10 min")
        XCTAssertEqual(MapboxJourneyTimeline.durationLabel(71), "2 min")
        XCTAssertEqual(MapboxJourneyTimeline.durationLabel(nil), "?")
    }

    func testConsecutiveWalksMergeWithoutCrossingRides() {
        let step = TransitStep(lineName: "6", lineShortName: "6", vehicle: "SUBWAY",
            departureStop: "Start", arrivalStop: "End", numStops: nil, headsign: nil, color: nil)
        var route = RouteOption(coordinates: [], travelTime: 900, distanceMeters: 1000,
                                summary: "", transitSteps: [step])
        func segment(_ ride: Int?, _ seconds: Double?) -> TransitSegment {
            TransitSegment(coordinates: [], range: 0..<1, isWalk: ride == nil,
                lineLabel: nil, providerColor: nil, isSubway: false, rideIndex: ride, seconds: seconds)
        }
        route.transitSegments = [segment(nil, 20), segment(nil, 71), segment(nil, 74),
                                 segment(nil, 67), segment(0, 120), segment(nil, 30), segment(nil, 40)]
        XCTAssertEqual(MapboxJourneyTimeline.segments(for: route).map(\.seconds), [232, 120, 70, nil])
        route.transitSegments[1].seconds = nil
        XCTAssertNil(MapboxJourneyTimeline.segments(for: route).first?.seconds)
        let widths = MapboxJourneyTimeline.widths(Array(repeating: 60, count: 12), available: 200, minimum: 48)
        XCTAssertEqual(widths.reduce(0, +), 200, accuracy: 0.00001)
    }

    func testTransferWaitUsesCushionWithoutDoubleCountingWalk() {
        let first = TransitStep(lineName: "A", lineShortName: nil, vehicle: "SUBWAY",
            departureStop: "Start", arrivalStop: "Change", numStops: nil, headsign: nil,
            color: nil, arrivalISO: "2026-11-09T00:00:00Z")
        var second = TransitStep(lineName: "B", lineShortName: nil, vehicle: "BUS",
            departureStop: "Change", arrivalStop: "End", numStops: nil, headsign: nil,
            color: nil, departureISO: "2026-11-09T00:05:00Z")
        second.arrivalISO = "2026-11-09T00:15:00Z"
        var route = RouteOption(coordinates: [], travelTime: 1500, distanceMeters: 1000,
                                summary: "", transitSteps: [first, second])
        func segment(_ ride: Int?, _ seconds: Double?) -> TransitSegment {
            TransitSegment(coordinates: [], range: 0..<1, isWalk: ride == nil,
                lineLabel: nil, providerColor: nil, isSubway: false, rideIndex: ride, seconds: seconds)
        }
        route.transitSegments = [segment(0, 600), segment(nil, 120), segment(1, 600)]
        XCTAssertEqual(MapboxJourneyTimeline.segments(for: route).map(\.seconds), [600, 120, 180, 600, nil])
        route.transitSegments[1].seconds = nil
        XCTAssertNil(MapboxJourneyTimeline.segments(for: route)[2].seconds)
        route.transitSegments.append(segment(nil, 120))
        let arrival = ISO8601DateFormatter().date(from: "2026-11-09T00:17:00Z")!
        XCTAssertEqual(MapboxJourneyTimeline.arrival(for: route),
                       "Arrive " + arrival.formatted(date: .omitted, time: .shortened))
        route.transitSegments[3].seconds = nil
        XCTAssertEqual(MapboxJourneyTimeline.arrival(for: route), "Arrival unavailable")
        route.transitSegments = [segment(1, 600)]
        let fallback = MapboxJourneyTimeline.segments(for: route)
        XCTAssertEqual(fallback.count, 4)
        XCTAssertTrue(fallback.allSatisfy { $0.seconds == nil })
    }
}
