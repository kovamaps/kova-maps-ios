import XCTest
@testable import Waypoint

/// Whether a listing and a mapped store can be on one floor (#251).
final class FloorNumberingTests: XCTestCase {
    func testASettledNumberingIsStrict() {
        let fromZero = FloorNumbering(venueLevels: [0, 1, 2], offset: -1)
        XCTAssertTrue(fromZero.allows([1], stated: 2))
        XCTAssertFalse(fromZero.allows([2], stated: 2))
        XCTAssertFalse(fromZero.allows([0], stated: 2))
        XCTAssertTrue(fromZero.allows([0, 1], stated: 2), "a store on two floors")
        XCTAssertTrue(FloorNumbering(venueLevels: [1, 2], offset: 0).allows([2], stated: 2))
        XCTAssertFalse(FloorNumbering(venueLevels: [1, 2], offset: 0).allows([1], stated: 2), "the floor below")
        XCTAssertTrue(fromZero.allows([], stated: 2), "no floor mapped")
        XCTAssertTrue(fromZero.allows([2], stated: nil), "no floor stated")
    }

    func testSignsSettleIt() {
        let signed = FloorNumbering(venueLevels: [-2, -1, 0, 1, 2], offset: 0, names: [-2: "1", -1: "2", 0: "3", 1: "4", 2: "5"])
        XCTAssertTrue(signed.allows([2], stated: 5))
        XCTAssertFalse(signed.allows([1], stated: 5))
        // One floor's sign is missing, and the others contradict the country's way of counting: not known.
        let partly = FloorNumbering(venueLevels: [-2, -1, 0, 1, 2], offset: 0, names: [-2: "1", -1: "2"])
        XCTAssertNil(partly.level(forStatedFloor: 4))
        XCTAssertEqual(partly.level(forStatedFloor: 2), -1)
        XCTAssertEqual(FloorNumbering(venueLevels: [0, 1], offset: 0, names: [0: "G", 1: "1"]).level(forStatedFloor: 2), 2)
    }

    func testAnUnknownNumberingTakesEitherWayOfCounting() {
        XCTAssertTrue(FloorNumbering.unknown.allows([2], stated: 2))
        XCTAssertTrue(FloorNumbering.unknown.allows([1], stated: 2))
        XCTAssertFalse(FloorNumbering.unknown.allows([0], stated: 2))
        XCTAssertFalse(FloorNumbering.unknown.allows([-1], stated: 1))
        XCTAssertTrue(FloorNumbering.unknown.allows([-1], stated: 1, basement: true), "\"Lower Level\" is read as 1")
        XCTAssertFalse(FloorNumbering.unknown.allows([-1], stated: 2, basement: true))
    }

    /// Two listings of one mapped store on two floors: one of them is another branch, so neither votes, in either order.
    func testListingsThatDisagreeDontVote() {
        func poi(_ id: String, _ level: Double?, stated: Int? = nil) -> IndoorPOI {
            IndoorPOI(id: id, name: id, category: .food, level: level, coordinate: .init(latitude: 40, longitude: -83), statedFloor: stated)
        }
        let a = poi("osm:1", 1), b = poi("osm:2", 2)
        let pairs: [(IndoorPOI, IndoorPOI?)] = [(poi("1", nil, stated: 1), a), (poi("2", nil, stated: 2), a), (poi("3", nil, stated: 2), b)]
        XCTAssertNil(IndoorViewModel.calibratedOffset(pairs))
        XCTAssertNil(IndoorViewModel.calibratedOffset(pairs.reversed()))
        XCTAssertEqual(IndoorViewModel.calibratedOffset([pairs[0], pairs[2]]), 0)
    }
}
