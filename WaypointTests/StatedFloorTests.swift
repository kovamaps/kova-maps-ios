import Testing
@testable import Waypoint

struct StatedFloorTests {
    @Test func readsTheFloorAnAddressStates() {
        #expect(StatedFloor.floor(in: "11401 NW 12th St, Level 2, Miami, FL 33172") == 2)
        #expect(StatedFloor.floor(in: "701 S Miami Ave, 3rd Floor, Miami, FL") == 3)
        #expect(StatedFloor.floor(in: "2223 N Westshore Blvd Fl 2, Tampa, FL") == 2)
        #expect(StatedFloor.floor(in: "Upper Level, 19501 Biscayne Blvd") == 2)
        #expect(StatedFloor.floor(in: "Ground Floor, 1 Penn Plaza, New York") == 1)
    }

    @Test func floorZeroIsAFloorWhereTheGroundIsZero() {
        for text in ["Level 0, Westfield London", "Floor 0, Westfield London"] {
            #expect(StatedFloor.floor(in: text, groundIsOne: false) == 0)
            #expect(StatedFloor.floor(in: text) == nil)
        }
        #expect(StatedFloor.floor(in: "Level 61, Westfield London", groundIsOne: false) == nil)
        #expect(StatedFloor.floor(in: "Level 0, Ground Floor, 1 Penn Plaza") == 1)
    }

    @Test func aFloorsOwnSignSaysWhichItIs() {
        let names: [Double: String] = [-2: "1", -1: "2", 0: "3", 1: "4", 2: "5"], levels = [-2.0, -1, 0, 1, 2]
        #expect(StatedFloor.level(forStatedFloor: 5, venueLevels: levels, offset: 0, names: names) == 2)
        #expect(StatedFloor.level(forStatedFloor: 1, venueLevels: levels, offset: -1, names: names) == -2)
        #expect(StatedFloor.level(forStatedFloor: 6, venueLevels: levels, offset: 0, names: names) == 6, "no such sign")
        #expect(StatedFloor.level(forStatedFloor: 2, venueLevels: [1, 2], names: [1: "2", 2: "2"]) == 2, "two floors signed alike")
        #expect(StatedFloor.level(forStatedFloor: 2, venueLevels: [1, 2], names: [1: "G", 2: "M"]) == 2, "not numbers")
    }

    @Test func aSuiteOrStreetNumberIsNotAFloor() {
        #expect(StatedFloor.floor(in: "8001 S Orange Blossom Trl, Ste 1420, Orlando, FL 32809") == nil)
        #expect(StatedFloor.floor(in: "2 Florida Ave, Orlando") == nil)   // "fl" needs a number after it
        #expect(StatedFloor.floor(in: "451 Flagler St, Miami, FL 33130") == nil)
        #expect(StatedFloor.floor(in: nil) == nil)
    }

    @Test func statedFloorFollowsTheVenuesOwnNumbering() {
        // A venue mapped from 0 calls the second storey 1; one mapped from 1 calls it 2.
        #expect(StatedFloor.level(forStatedFloor: 2, venueLevels: [0, 1]) == 1)
        #expect(StatedFloor.level(forStatedFloor: 2, venueLevels: [1, 2]) == 2)
        #expect(StatedFloor.level(forStatedFloor: 2, venueLevels: []) == 2)
    }

    @Test func unknownFloorsSayNothing() {
        #expect(StatedFloor.label(for: [], countsFromZero: true) == nil)
        // A venue mapped from 0: its floor 0 is the sign's "Level 1".
        #expect(StatedFloor.label(for: [0], countsFromZero: true) == "Level 1")
        #expect(StatedFloor.label(for: [0, 1], countsFromZero: true) == "Level 1, 2")
        // A venue mapped from 1 already matches the signs.
        #expect(StatedFloor.label(for: [2], countsFromZero: false) == "Level 2")
        #expect(StatedFloor.label(for: [-1], countsFromZero: true) == "Level B1")
        #expect(StatedFloor.countsFromZero([[1], [0, 1], []]))
        #expect(!StatedFloor.countsFromZero([[1], [2], []]))
    }
}
