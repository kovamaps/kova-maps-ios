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
        for floor in [-1.0, 0, 1] { XCTAssertTrue(FloorNumbering.unknown.allows([floor], stated: -1), "\"Lower Level\" on \(floor)") }
        XCTAssertFalse(FloorNumbering.unknown.allows([2], stated: -1))
    }

    /// Floor 1 is a level of its own there, so a "Lower Level" is below it (#253).
    func testLowerLevelIsBelowGroundOnceTheNumberingIsKnown() {
        for (offset, ground) in [(-1.0, 0.0), (0, 1)] {
            let known = FloorNumbering(venueLevels: [-2, -1, 0, 1, 2], offset: offset)
            XCTAssertTrue(known.allows([-1], stated: -1))
            XCTAssertFalse(known.allows([ground], stated: -1))
            XCTAssertFalse(known.allows([-1], stated: 1))
            XCTAssertTrue(known.prefers([-1], stated: -1))
            XCTAssertFalse(known.prefers([-2], stated: -1))
        }
        XCTAssertTrue(FloorNumbering(venueLevels: [0, 1], offset: -1).allows([0], stated: -1), "nothing is below it")
        XCTAssertFalse(FloorNumbering(venueLevels: [0, 1], offset: -1).allows([1], stated: -1))
        let signed = FloorNumbering(venueLevels: [-2, -1, 0, 1], names: [-2: "LL", -1: "P1"])
        XCTAssertTrue(signed.allows([-2], stated: -1))
        XCTAssertFalse(signed.allows([-1], stated: -1), "parking")
    }

    /// How the country counts isn't known numbering until a sign agrees, however that sign is written (#253).
    func testTheCountrysWayOfCountingAloneIsntStrict() {
        let assumed = FloorNumbering(venueLevels: [0, 1, 2], assumed: 0)
        XCTAssertNil(assumed.level(forStatedFloor: 2))
        XCTAssertTrue(assumed.allows([1], stated: 2))
        XCTAssertTrue(assumed.allows([2], stated: 2))
        XCTAssertTrue(assumed.prefers([2], stated: 2))
        XCTAssertFalse(assumed.prefers([1], stated: 2), "the likelier of two branches")
        for sign in ["1", "1F", "L1", "Piso 1"] {
            let signed = FloorNumbering(venueLevels: [0, 1, 2], assumed: 0, names: [1: sign])
            XCTAssertEqual(signed.level(forStatedFloor: 2), 2, sign)
            XCTAssertFalse(signed.allows([1], stated: 2), sign)
        }
        let siam = FloorNumbering(venueLevels: [0, 1, 2, 3], assumed: 0, names: [0: "GF", 1: "MF", 2: "1F", 3: "2F"])
        XCTAssertEqual(siam.level(forStatedFloor: 1), 2)
        XCTAssertFalse(siam.allows([1], stated: 1), "the mezzanine")
        XCTAssertNil(siam.level(forStatedFloor: 0), "its signs don't count as the country does")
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
