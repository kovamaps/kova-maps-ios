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

    /// `1F`, `L3` and `Piso 1` are floor numbers like a plain 1 (#253).
    @Test func aSignsNumberIsReadHoweverItIsWritten() {
        for (sign, number) in [("1", 1), ("-1", -1), ("1F", 1), ("2 F", 2), ("3/F", 3), ("L3", 3), ("Level 4", 4), ("Piso 1", 1), ("Nivel 2", 2),
                               ("1st floor", 1), ("2nd Floor", 2), ("3rd", 3), ("1. OG", 1), ("1 OG", 1), ("Étage 2", 2), ("2º", 2), ("13F", 13)] {
            #expect(StatedFloor.number(onSign: sign) == number, "\(sign)")
        }
        for sign in ["G", "GF", "MF", "BF", "M", "LL", "UL", "B1", "B1F", "LG1", "UG2", "P1", "D3", "C1", "3A", "1R", "3. UG", "Hall 1", "1;2", "4.5", ""] {
            #expect(StatedFloor.number(onSign: sign) == nil, "\(sign)")
        }
        let siam: [Double: String] = [-1: "BF", 0: "GF", 1: "MF", 2: "1F", 3: "2F"]
        #expect(StatedFloor.level(forStatedFloor: 1, venueLevels: [-1, 0, 1, 2, 3], offset: 0, names: siam) == 2)
    }

    /// "Lower Level" is the floor below the ground where there is one, and the ground floor where there isn't (#253).
    @Test func lowerLevelIsBelowTheGroundWhereThereIsSuchAFloor() {
        #expect(StatedFloor.floor(in: "Lower Level, 1 Main St, Columbus, OH") == -1)
        #expect(StatedFloor.floor(in: "1 Main St, Lower Level 2, Columbus, OH") == -2, "not floor 2")
        #expect(StatedFloor.floor(in: "1 Main St, Lower Level, Level 2, Columbus, OH") == 2)
        #expect(StatedFloor.floor(in: "Lower Level 2100, Columbus, OH") == -1, "a unit's number")
        #expect(StatedFloor.floor(in: "Lower Level, Bullring", groundIsOne: false) == nil)
        func level(_ stated: Int, _ levels: [Double], offset: Double? = nil, names: [Double: String] = [:]) -> Double {
            StatedFloor.level(forStatedFloor: stated, venueLevels: levels, offset: offset, names: names)
        }
        #expect(level(-1, [-2, -1, 0, 1], offset: -1) == -1)
        #expect(level(-2, [-2, -1, 0, 1], offset: -1) == -2)
        #expect(level(-1, [0, 1]) == 0, "the lower of a mall's two floors")
        #expect(level(-1, [1, 2]) == 1)
        #expect(level(-1, [0, 1], names: [0: "LL", 1: "UL"]) == 0)
        #expect(level(-1, [-2, -1, 0], names: [-2: "LL", -1: "P1", 0: "GL"]) == -2, "its sign")
        #expect(level(-1, [-2, -1, 0], names: [-2: "1", -1: "2", 0: "3"]) == -2, "none of them is below the ground")
        #expect(StatedFloor.calibratedOffset([(-1, [-1]), (-1, [-1])]) == nil, "not floor -1 on a sign")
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
