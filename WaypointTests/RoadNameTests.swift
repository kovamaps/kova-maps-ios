import CoreLocation
import XCTest
@testable import Waypoint

final class RoadNameTests: XCTestCase {
    @MainActor
    func testRoadTransition() {
        let service = CurrentRoadService()
        service.roadChanged(instruction: "Turn left onto Pine St", at: .init(latitude: 40, longitude: -74))
        XCTAssertEqual(service.name, "Pine St")
        XCTAssertFalse(CurrentRoadService.isDue(movedMetres: 5, sinceLast: 10))
        service.roadChanged(instruction: "Turn right", at: nil)
        XCTAssertEqual(service.name, "Pine St")
        service.roadChanged(instruction: nil, at: nil)
        XCTAssertEqual(service.name, "Pine St")
        service.reset()
        XCTAssertNil(service.name)
        XCTAssertTrue(CurrentRoadService.isDue(movedMetres: nil, sinceLast: 0))
    }

    func testRoadIsWhatFollowsOnto() {
        XCTAssertEqual(RoadName.turnedOnto("Turn left onto CR-474"), "CR-474")
        XCTAssertEqual(RoadName.turnedOnto("Merge onto I-4 W toward Tampa"), "I-4 W")
        XCTAssertEqual(RoadName.turnedOnto("Turn right onto Main St."), "Main St")
        XCTAssertEqual(RoadName.turnedOnto("Keep left onto US-27 N, then turn onto Oak Ave "), "Oak Ave")
    }

    func testNoRoadWhenNoneIsNamed() {
        XCTAssertNil(RoadName.turnedOnto("Turn left"))
        XCTAssertNil(RoadName.turnedOnto(""))
        XCTAssertNil(RoadName.turnedOnto("Arrive at your destination"))
        XCTAssertNil(RoadName.turnedOnto("Turn left onto "))
    }

    private func step(_ text: String, _ lat: Double?) -> RouteStep {
        RouteStep(instruction: text, distanceMeters: 100,
                  startCoordinate: lat.map { CLLocationCoordinate2D(latitude: $0, longitude: -81) })
    }

    func testBubblesNameTheNextTwoStreetsAtTheirJunctions() {
        let steps = [step("Turn left onto First St", 28.0), step("Turn right onto Second Ave", 28.1),
                     step("Turn left onto Third Rd", 28.2), step("Arrive", 28.3)]
        let bubbles = RoadName.bubbles(steps: steps, currentIndex: 0)
        XCTAssertEqual(bubbles.map(\.name), ["First St", "Second Ave"])
        // A street is joined where the following step starts.
        XCTAssertEqual(bubbles.map(\.coordinate.latitude), [28.1, 28.2])
        XCTAssertEqual(RoadName.bubbles(steps: steps, currentIndex: 2).map(\.name), ["Third Rd"])
        XCTAssertTrue(RoadName.bubbles(steps: steps, currentIndex: 3).isEmpty)
        XCTAssertTrue(RoadName.bubbles(steps: steps, currentIndex: 9).isEmpty)
    }

    func testBubblesSkipNamelessTurnsRepeatsAndUnplacedSteps() {
        let steps = [step("Keep left", 28.0), step("Turn left onto First St", 28.1), step("Continue onto First St", 28.2),
                     step("Turn right onto Second Ave", 28.3), step("Arrive", 28.4)]
        XCTAssertEqual(RoadName.bubbles(steps: steps, currentIndex: 0).map(\.name), ["First St", "Second Ave"])
        // A street joined at a step with no known start has nowhere to stand.
        let unplaced = [step("Turn left onto First St", 28.0), step("Turn right onto Second Ave", nil), step("Arrive", 28.2)]
        XCTAssertEqual(RoadName.bubbles(steps: unplaced, currentIndex: 0).map(\.name), ["Second Ave"])
    }

    func testRoadLookupWaitsForDistanceAndTime() {
        XCTAssertTrue(CurrentRoadService.isDue(movedMetres: nil, sinceLast: 0))
        XCTAssertFalse(CurrentRoadService.isDue(movedMetres: 30, sinceLast: 60))
        XCTAssertFalse(CurrentRoadService.isDue(movedMetres: 500, sinceLast: 1))
        XCTAssertTrue(CurrentRoadService.isDue(movedMetres: 80, sinceLast: 5))
        XCTAssertNil(CurrentRoadService.cleaned("  "))
        XCTAssertEqual(CurrentRoadService.cleaned(" Graham Ave "), "Graham Ave")
    }
}
