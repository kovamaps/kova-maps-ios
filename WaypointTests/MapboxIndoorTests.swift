import CoreLocation
import XCTest
@testable import Waypoint

final class MapboxIndoorTests: XCTestCase {
    private func floor(_ id: String, _ name: String, structure: String, z: Int, isDefault: Bool = false,
                       connected: [String] = [], conflicted: [String] = []) -> MapboxIndoorFloor {
        MapboxIndoorFloor(id: id, name: name, description: "", structureIDs: [structure], zIndex: z,
                          isDefault: isDefault, connectedFloorIDs: connected, conflictedFloorIDs: conflicted)
    }

    private var floors: [MapboxIndoorFloor] {
        [floor("t4-1", "1", structure: "t4", z: 0, isDefault: true, conflicted: ["t4-4"]),
         floor("t4-4", "4", structure: "t4", z: 3, connected: ["park-2"], conflicted: ["t4-1"]),
         floor("park-1", "1", structure: "park", z: 0, isDefault: true, conflicted: ["park-2"]),
         floor("park-2", "2", structure: "park", z: 1, conflicted: ["park-1"]),
         floor("t5-1", "1", structure: "t5", z: 0, isDefault: true)]
    }

    func testDefaultFloorsShowWithNothingChosen() {
        XCTAssertEqual(MapboxIndoor.visibleFloorIDs(floors: floors, selected: nil), ["park-1", "t4-1", "t5-1"])
    }

    func testChoosingAFloorSwapsThatBuildingAndWhatItConnectsTo() {
        // Terminal 4's floor 4 joins the garage's floor 2; Terminal 5 keeps its default.
        XCTAssertEqual(MapboxIndoor.visibleFloorIDs(floors: floors, selected: "t4-4"), ["park-2", "t4-4", "t5-1"])
    }

    func testFloorsOfABuildingAreLowestFirst() {
        let t4 = MapboxIndoorStructure(id: "t4", name: "JFK Terminal 4", center: CLLocationCoordinate2D(latitude: 40.643, longitude: -73.781))
        XCTAssertEqual(MapboxIndoor.floors(of: t4, in: floors.reversed()).map(\.id), ["t4-1", "t4-4"])
    }

    func testTerminalBeatsTheCarPark() {
        let here = CLLocationCoordinate2D(latitude: 40.6440, longitude: -73.7810)
        let structures = [
            MapboxIndoorStructure(id: "park", name: "Parking", center: CLLocationCoordinate2D(latitude: 40.6441, longitude: -73.7811)),
            MapboxIndoorStructure(id: "t4", name: "JFK Terminal 4", center: CLLocationCoordinate2D(latitude: 40.6430, longitude: -73.7820)),
        ]
        XCTAssertEqual(MapboxIndoor.structure(near: here, in: structures)?.id, "t4")
    }

    func testFloorButtonUsesTheFloorsName() {
        XCTAssertEqual(MapboxIndoor.levelValue(of: floor("x", "4", structure: "t4", z: 3)), 4)
        XCTAssertEqual(MapboxIndoor.levelValue(of: floor("x", "Departures", structure: "t4", z: 3)), 3)
    }
}
