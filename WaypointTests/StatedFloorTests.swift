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
        #expect(StatedFloor.label(for: []) == nil)
        #expect(StatedFloor.label(for: [0]) == "Ground floor")
        #expect(StatedFloor.label(for: [2]) == "Floor 2")
        #expect(StatedFloor.label(for: [0, 1]) == "Floor G, 1")
        #expect(StatedFloor.label(for: [-1]) == "Floor B1")
    }
}
