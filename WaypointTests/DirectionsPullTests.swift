import SwiftUI
import XCTest
@testable import Waypoint

final class DirectionsPullTests: XCTestCase {
    func testPullAndFlickReturnToRest() {
        let drag = CGSize(width: 5, height: 80)
        let short = CGSize(width: 0, height: 16)
        XCTAssertEqual(DirectionsPull.distance(drag), 80)
        XCTAssertEqual(DirectionsPull.target(drag, predicted: drag), .directionsRest)
        XCTAssertEqual(DirectionsPull.target(short, predicted: short), .large)
        XCTAssertEqual(DirectionsPull.target(short, predicted: CGSize(width: 0, height: 160)), .directionsRest)
        let raised = CGSize(width: 0, height: -90)
        XCTAssertEqual(DirectionsPull.distance(raised), 0)
        XCTAssertEqual(DirectionsPull.target(raised, predicted: raised), .large)
    }

    func testOnlyADownwardPullFromTheTopBegins() {
        XCTAssertTrue(DirectionsPull.begins(velocity: CGPoint(x: 5, y: 80), atTop: true))
        XCTAssertFalse(DirectionsPull.begins(velocity: CGPoint(x: 0, y: 100), atTop: false))
        XCTAssertFalse(DirectionsPull.begins(velocity: CGPoint(x: 130, y: 80), atTop: true))
        XCTAssertFalse(DirectionsPull.begins(velocity: CGPoint(x: 0, y: -90), atTop: true))
    }

    /// The card's other views report the default, true, after the list's false.
    func testOneScrolledListIsEnoughToNotBeAtTop() {
        for reports in [[true, false, true], [false, true], [true, false]] {
            var value = RouteListAtTop.defaultValue, reads = 0
            for report in reports { RouteListAtTop.reduce(value: &value) { reads += 1; return report } }
            XCTAssertFalse(value, "\(reports)")
            XCTAssertEqual(reads, reports.count, "Every view is asked")
        }
        var value = RouteListAtTop.defaultValue
        for _ in 0..<3 { RouteListAtTop.reduce(value: &value) { true } }
        XCTAssertTrue(value)
    }

    /// Regular iPhone: a finger rested on Go, then pulled the list. The button must not fire on
    /// the way up, however the finger got back, and the next tap must.
    @MainActor
    func testAPullIsNotATap() {
        let travel = TouchTravel(), now = ContinuousClock.now
        let touch = NSObject(), finger = ObjectIdentifier(touch)
        let start = CGPoint(x: 100, y: 200)
        XCTAssertFalse(travel.isPull, "An activation without a touch")
        travel.began(finger, at: start)
        travel.moved(finger, to: CGPoint(x: 103, y: 206))
        travel.lifted(finger, at: now)
        XCTAssertFalse(travel.isPull(at: now), "A tap wanders a little")
        travel.began(finger, at: start)
        travel.moved(finger, to: CGPoint(x: 100, y: 250))
        travel.moved(finger, to: start)
        XCTAssertTrue(travel.isPull)
        travel.lifted(finger, at: now)
        XCTAssertTrue(travel.isPull(at: now))
        XCTAssertFalse(travel.isPull(at: now + .seconds(1)), "VoiceOver, after the finger has gone")
        travel.began(finger, at: start)
        travel.lifted(finger, at: now)
        XCTAssertFalse(travel.isPull(at: now), "The next tap")
        travel.began(finger, at: start)
        travel.moved(finger, to: CGPoint(x: 100, y: 250))
        travel.reset()
        travel.began(finger, at: start)
        XCTAssertFalse(travel.isPull, "A touch taken away leaves nothing behind")
    }

    @MainActor
    func testASecondFingerIsNotATapWhicheverLiftsFirst() {
        let now = ContinuousClock.now, touches = [NSObject(), NSObject()], start = CGPoint(x: 100, y: 200)
        let one = ObjectIdentifier(touches[0]), two = ObjectIdentifier(touches[1])
        for order in [[one, two], [two, one]] {
            let travel = TouchTravel()
            travel.began(one, at: start)
            travel.began(two, at: start)
            travel.lifted(order[0], at: now)
            XCTAssertTrue(travel.isPull(at: now + .seconds(1)), "A finger is still down")
            travel.lifted(order[1], at: now)
            XCTAssertTrue(travel.isPull(at: now))
            travel.began(one, at: start)
            travel.lifted(one, at: now)
            XCTAssertFalse(travel.isPull(at: now), "The next tap")
        }
    }
}
