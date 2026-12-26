import CoreLocation
import SwiftUI
import Vision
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

    private func labels(_ floors: [MapboxIndoorFloor]) -> [String] { MapboxIndoor.levels(of: floors).map(\.level.label) }
    private func values(_ floors: [MapboxIndoorFloor]) -> [Double] { MapboxIndoor.levels(of: floors).map(\.level.value) }

    func testFloorButtonUsesTheFloorsName() {
        XCTAssertEqual(labels([floor("x", "4", structure: "t4", z: 3)]), ["4"])
        XCTAssertEqual(labels([floor("x", "-1", structure: "t8", z: -1), floor("y", "1", structure: "t8", z: 0)]), ["B1", "1"])
        XCTAssertEqual(values([floor("x", "Departures", structure: "t4", z: 3)]), [3])
        XCTAssertEqual(labels([floor("x", "", structure: "t4", z: 3)]), ["3"])
    }

    /// Newark's Terminals B and C as Mapbox has them: "M", where the gates are, is third in order,
    /// which was floor 2's number, so the button left it out. LaGuardia's Terminal B has a "3A".
    func testAFloorNamedByALetterKeepsItsPlaceAndName() {
        let newark = [("1", 0), ("2", 1), ("M", 2), ("3", 3), ("4", 4)].map { floor($0.0, $0.0, structure: "c", z: $0.1) }
        XCTAssertEqual(labels(newark), ["1", "2", "M", "3", "4"])
        XCTAssertEqual(values(newark), [1, 2, 2.5, 3, 4])
        let laguardia = [("1", 0), ("2", 1), ("3", 2), ("3A", 3), ("4", 4)].map { floor($0.0, $0.0, structure: "b", z: $0.1) }
        XCTAssertEqual(labels(laguardia), ["1", "2", "3", "3A", "4"])
        XCTAssertEqual(values(laguardia), [1, 2, 3, 3.5, 4])
        let odd = [("P", -2), ("1", 0), ("M1", 1), ("M2", 2), ("2", 3), ("2", 4), ("Roof", 5)].map { floor("\($0.1)", $0.0, structure: "o", z: $0.1) }
        XCTAssertEqual(values(odd), values(odd).sorted())
        XCTAssertEqual(Set(values(odd)).count, odd.count, "every floor can be picked")
        let b = MapboxIndoorStructure(id: "c", name: "EWR Terminal C", center: .init(latitude: 40.696, longitude: -74.177))
        XCTAssertEqual(MapboxIndoor.floor(in: b, matching: [2], among: newark)?.id, "2")
    }

    @MainActor
    func testPickingTheLetteredFloorShowsIt() {
        let floors = [("1", 0), ("2", 1), ("M", 2), ("3", 3)].map {
            MapboxIndoorFloor(id: $0.0, name: $0.0, description: "", structureIDs: ["c"], zIndex: $0.1, isDefault: $0.1 == 0,
                              connectedFloorIDs: [], conflictedFloorIDs: [])
        }
        let c = MapboxIndoorStructure(id: "c", name: "EWR Terminal C", center: .init(latitude: 40.696, longitude: -74.177))
        let model = MapboxIndoorViewModel()
        model.update(floors: floors, structures: [c], center: c.center)
        model.pickedLevel = IndoorFloorButton.neighbour(of: 2, in: model.levels, step: 1)
        XCTAssertEqual(model.visibleFloorIDs, ["M"])
        XCTAssertEqual(model.levels.first { $0.value == model.pickedLevel }?.label, "L2")
    }

    @MainActor
    func testATerminalOpensOnItsGates() {
        func floor(_ id: String, _ purpose: String, in building: String, z: Int, opens: Bool = false) -> MapboxIndoorFloor {
            MapboxIndoorFloor(id: id, name: "\(z + 1)", description: purpose, structureIDs: [building], zIndex: z, isDefault: opens,
                              connectedFloorIDs: [], conflictedFloorIDs: [])
        }
        let floors = [floor("a1", "Baggage Claim & Gates Level", in: "a", z: 0, opens: true), floor("a2", "Check-In & Gates Level", in: "a", z: 1),
                      floor("a3", "Gates Level", in: "a", z: 2),
                      floor("b1", "Baggage Claim", in: "b", z: 0, opens: true), floor("b2", "", in: "b", z: 1),
                      floor("c1", "Gates Level", in: "c", z: 0), floor("c2", "Gates Level", in: "c", z: 1, opens: true)]
        XCTAssertEqual(MapboxIndoor.openingAtGates(floors).filter(\.isDefault).map(\.id), ["a3", "b1", "c2"])
        // JFK Terminal 4: two floors described alike, most gates on the upper.
        let four = [floor("d1", "Baggage Claim & Gates Level", in: "d", z: 0, opens: true), floor("d2", "Gates Level", in: "d", z: 1),
                    floor("d3", "Gates Level", in: "d", z: 2), floor("d4", "Check-In & Lounge Level", in: "d", z: 3)]
        XCTAssertEqual(MapboxIndoor.openingAtGates(four).filter(\.isDefault).map(\.id), ["d3"])
        // LaGuardia Terminal B: its gates share a floor with baggage claim, and no other has any.
        let b = [floor("e1", "Ground Floor Entrance", in: "e", z: 0, opens: true), floor("e2", "Baggage Claim & Gates Level", in: "e", z: 1),
                 floor("e3", "Check-In Level", in: "e", z: 2)]
        XCTAssertEqual(MapboxIndoor.openingAtGates(b).filter(\.isDefault).map(\.id), ["e2"])
        let a = MapboxIndoorStructure(id: "a", name: "Terminal A", center: .init(latitude: 40.696, longitude: -74.177))
        let model = MapboxIndoorViewModel()
        model.update(floors: floors, structures: [a], center: a.center)
        XCTAssertEqual(model.selectedLevel, 3)
        // A floor picked by hand still wins, and stays.
        model.pickedLevel = 1
        model.update(floors: floors, structures: [a], center: a.center)
        XCTAssertEqual(model.selectedLevel, 1)
    }

    // MARK: A directory row's floor from Mapbox's label of it

    private let t4 = MapboxIndoorStructure(id: "t4", name: "JFK Terminal 4", center: .init(latitude: 40.6420, longitude: -73.7815))
    private var t4Floors: [MapboxIndoorFloor] {
        (0...2).map { MapboxIndoorFloor(id: "f\($0 + 1)", name: "\($0 + 1)", description: "", structureIDs: ["t4"], zIndex: $0,
                                        isDefault: $0 == 0, connectedFloorIDs: [], conflictedFloorIDs: []) }
    }
    private func match(_ floor: String, metresNorth: Double) -> MapboxIndoorPlaceMatch {
        .init(floorID: floor, coordinate: .init(latitude: 40.6420 + metresNorth / 111_000, longitude: -73.7815))
    }

    @MainActor
    private func picked(floors wanted: [Double], loaded: Bool = true) -> MapboxIndoorViewModel {
        let model = MapboxIndoorViewModel()
        if loaded { model.update(floors: t4Floors, structures: [t4], center: t4.center) }
        model.focus(at: t4.center, floors: wanted, name: "Gate B20 · Terminal 4")
        return model
    }

    @MainActor
    func testAGateOpensOnTheFloorMapboxHasItOn() throws {
        // OpenStreetMap says level 1; Mapbox's label is on floor 3.
        let model = picked(floors: [1])
        XCTAssertEqual(model.selectedLevel, 1)
        let query = try XCTUnwrap(model.placeQuery)
        XCTAssertTrue(query.names.contains("b20"))
        model.placeFound(query, matches: [match("f1", metresNorth: 900), match("f3", metresNorth: 20)])
        XCTAssertEqual(model.selectedLevel, 3)
        XCTAssertNil(model.placeQuery)
        // A gate with no floor at all, its building's tiles still to come.
        let early = picked(floors: [], loaded: false)
        let waiting = try XCTUnwrap(early.placeQuery)
        early.placeFound(waiting, matches: [])
        early.placeFound(waiting, matches: [match("f3", metresNorth: 5)])
        XCTAssertNotNil(early.placeQuery, "the label's floor isn't known yet")
        early.update(floors: t4Floors, structures: [t4], center: t4.center)
        early.placeFound(waiting, matches: [match("f3", metresNorth: 5)])
        XCTAssertEqual(early.selectedLevel, 3)
    }

    @MainActor
    func testALabelThatDoesntSettleItLeavesTheFloor() throws {
        let far = picked(floors: [2])
        far.placeFound(try XCTUnwrap(far.placeQuery), matches: [match("f3", metresNorth: 90)])
        XCTAssertEqual(far.selectedLevel, 2, "another place of that name")
        let stacked = picked(floors: [2])
        stacked.placeFound(try XCTUnwrap(stacked.placeQuery), matches: [match("f3", metresNorth: 1), match("f2", metresNorth: 4)])
        XCTAssertEqual(stacked.selectedLevel, 2, "as near on two floors: the row's own number stands")
        let byHand = picked(floors: [1])
        let query = try XCTUnwrap(byHand.placeQuery)
        byHand.pickedLevel = 2
        byHand.placeFound(query, matches: [match("f3", metresNorth: 1)])
        XCTAssertEqual(byHand.selectedLevel, 2, "a floor picked by hand stands")
        let again = picked(floors: [1])
        let old = try XCTUnwrap(again.placeQuery)
        again.focus(at: t4.center, floors: [2], name: "Gate B22")
        again.placeFound(old, matches: [match("f3", metresNorth: 1)])
        XCTAssertEqual(again.selectedLevel, 2, "an answer about the row before")
    }

    // MARK: The directory's floors (#154)

    private func row(_ name: String, floors: [Double], metresNorth: Double = 0, terminal: String? = "Terminal 4", guess: Bool = false,
                     category: IndoorPOI.Category = .gate) -> IndoorPOI {
        var poi = IndoorPOI(id: name, name: name, category: category, level: floors.first,
                            coordinate: .init(latitude: 40.6420 + metresNorth / 111_000, longitude: -73.7815),
                            additionalLevels: Array(floors.dropFirst()))
        poi.terminal = terminal
        poi.floorIsGuess = guess
        return poi
    }

    @MainActor
    private func titles(_ rows: [IndoorPOI], labels: [(name: String, floor: String, north: Double)]) -> [String: String] {
        let model = MapboxIndoorViewModel()
        model.update(floors: t4Floors, structures: [t4], center: t4.center)
        model.labelsRead(labels.map { .init(name: $0.name, floorID: $0.floor, structureID: nil, coordinate: match($0.floor, metresNorth: $0.north).coordinate) })
        return model.floorTitles(for: rows) { IndoorDirectoryView.floorLabel(for: $0, countsFromZero: true) }
    }

    /// Terminal 4's upstairs gates are level 1 in OpenStreetMap, "Level 2" counted from the street, and
    /// on floor 3 of the map: Browse, the floor button and the card say one floor.
    @MainActor
    func testBrowseSaysTheMapsFloor() {
        let gates = [row("Gate A3 · Terminal 4", floors: [1]), row("A4", floors: [1], metresNorth: 200), row("A5", floors: [1], metresNorth: 400)]
        let found = [("A3", "f3", 5.0), ("A4", "f3", 210), ("A5", "f3", 390)].map { (name: $0.0, floor: $0.1, north: $0.2) }
        let rest = [row("Restroom", floors: [1], category: .restroom), row("Two floors", floors: [0, 1], category: .shop),
                    row("Arrivals", floors: [0], category: .shop), row("No floor", floors: [], category: .shop),
                    row("Guessed", floors: [1], guess: true, category: .shop), row("Next door", floors: [1], terminal: "Terminal 5", category: .shop)]
        let titles = titles(gates + rest, labels: found)
        for gate in gates { XCTAssertEqual(titles[gate.id], "Level 3", gate.name) }
        XCTAssertEqual(titles["Restroom"], "Level 3", "not on the map by name: goes by the gates of its floor")
        XCTAssertEqual(titles["Arrivals"], "", "the map counts this terminal another way, and nothing says how for this floor")
        XCTAssertEqual(titles["Two floors"], "")
        for name in ["No floor", "Guessed", "Next door"] { XCTAssertNil(titles[name], name) }
    }

    @MainActor
    func testBrowseKeepsItsFloorWhereTheMapDoesntSettleIt() {
        XCTAssertEqual(titles([row("A3", floors: [1])], labels: []), [:], "no tiles yet")
        XCTAssertEqual(titles([row("A3", floors: [1])], labels: [("A3", "f3", 90)]), [:], "another A3")
        XCTAssertEqual(titles([row("Hudson", floors: [1], category: .shop)], labels: [("Hudson", "f3", 1), ("Hudson", "f2", 4)]), [:], "one over the other")
        // One gate found is that gate's floor alone.
        XCTAssertEqual(titles([row("A3", floors: [1]), row("Restroom", floors: [1])], labels: [("A3", "f3", 1)]), ["A3": "Level 3"])
        // A row of no known floor gains the one the map draws it on.
        XCTAssertEqual(titles([row("Hudson", floors: [], category: .shop)], labels: [("Hudson", "f2", 1)]), ["Hudson": "Level 2"])
    }

    /// Opening Browse asks for the labels at once; the floors and buildings can come after, with the same
    /// labels. The open directory must then say Level 3, not keep the Level 2 it began with.
    @MainActor
    func testAnOpenDirectoryTakesTheMapsFloorsWhenTheyArriveAfterTheLabels() async throws {
        let model = MapboxIndoorViewModel()
        let labels = [MapboxIndoorLabel(name: "A3", floorID: "f3", structureID: nil, coordinate: match("f3", metresNorth: 5).coordinate)]
        model.labelsRead(labels)
        let window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first))
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: IndoorDirectoryView(
            venueName: "JFK", pois: [row("A3", floors: [1])], countsFromZeroSettled: true, mapPlan: model, onSelect: { _ in }))
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await waitToRead("Level 2", in: window)
        // The next idle: the plan, then the same labels again.
        model.update(floors: t4Floors, structures: [t4], center: t4.center)
        model.labelsRead(labels)
        try await waitToRead("Level 3", in: window)
    }

    /// Waits until the window shows `text`, read off its picture: SwiftUI gives a test no other way in to a row.
    @MainActor
    private func waitToRead(_ text: String, in window: UIWindow, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(10)
        var seen: [String] = [], last: UIImage?
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            let picture = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
            let request = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: XCTUnwrap(picture.cgImage)).perform([request])
            seen = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            last = picture
            if seen.contains(where: { $0.contains(text) }) { return }
        } while Date() < deadline
        if let last {
            let shot = XCTAttachment(image: last)
            shot.lifetime = .keepAlways
            add(shot)
        }
        XCTFail("\(text) isn't in \(seen)", line: line)
    }

    @MainActor
    func testThePlanRevisionFollowsWhatALabelsFloorDependsOn() {
        let model = MapboxIndoorViewModel()
        model.update(floors: t4Floors, structures: [t4], center: t4.center)
        let first = model.planRevision
        model.update(floors: t4Floors, structures: [t4], center: t4.center)
        XCTAssertEqual(model.planRevision, first, "nothing new: the directory isn't worked out again")
        let renamed = MapboxIndoorStructure(id: t4.id, name: "Another name", center: t4.center)
        model.update(floors: t4Floors, structures: [renamed], center: t4.center)
        XCTAssertGreaterThan(model.planRevision, first, "the same id, read more fully")
    }

    // MARK: A floor two terminals share

    private func shared(_ id: String, _ name: String, _ buildings: [String], z: Int, opens: Bool = false, purpose: String = "",
                        conflicted: [String] = []) -> MapboxIndoorFloor {
        MapboxIndoorFloor(id: id, name: name, description: purpose, structureIDs: buildings, zIndex: z, isDefault: opens,
                          connectedFloorIDs: [], conflictedFloorIDs: conflicted)
    }
    /// Terminals A and B open on D; floor 3 is A's alone.
    private var topology: [MapboxIndoorFloor] {
        [shared("D", "1", ["a", "b"], z: 0, opens: true, conflicted: ["A3"]), shared("A2", "2", ["a"], z: 1, conflicted: ["D", "A3"]),
         shared("A3", "3", ["a"], z: 2, conflicted: ["D", "A2"])]
    }
    /// Two buildings side by side, 200 m each, their walls known.
    private func terminal(_ id: String, _ name: String, west: Double, walls: Bool = true) -> MapboxIndoorStructure {
        let ring = [(40.640, west), (40.642, west), (40.642, west + 0.002), (40.640, west + 0.002), (40.640, west)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        return MapboxIndoorStructure(id: id, name: name, center: .init(latitude: 40.641, longitude: west + 0.001), outline: walls ? [[ring]] : [])
    }
    private var a: MapboxIndoorStructure { terminal("a", "Terminal A", west: -73.790) }
    private var b: MapboxIndoorStructure { terminal("b", "Terminal B", west: -73.787) }

    func testAFloorOfOneTerminalLeavesTheOneItSharesADefaultWith() {
        XCTAssertEqual(MapboxIndoor.visibleFloorIDs(floors: topology, selected: nil), ["D"])
        XCTAssertEqual(MapboxIndoor.visibleFloorIDs(floors: topology, selected: "A3"), ["A3", "D"], "B has only D")
        XCTAssertEqual(MapboxIndoor.visibleFloorIDs(floors: topology, selected: "D"), ["D"])
        // B opens on a floor of its own: D isn't needed.
        let own = topology + [shared("B2", "2", ["b"], z: 1, opens: true)]
        XCTAssertEqual(MapboxIndoor.visibleFloorIDs(floors: own, selected: "A3"), ["A3", "B2"])
        // Connected to a floor of B's, that one is B's.
        let joined = MapboxIndoorFloor(id: "A4", name: "4", description: "", structureIDs: ["a"], zIndex: 3, isDefault: false,
                                       connectedFloorIDs: ["B4"], conflictedFloorIDs: ["D"])
        XCTAssertEqual(MapboxIndoor.visibleFloorIDs(floors: topology + [joined, shared("B4", "4", ["b"], z: 3)], selected: "A4"), ["A4", "B4"])
    }

    @MainActor
    func testPickingAFloorDoesntBlankTheNextTerminal() {
        for byHand in [true, false] {
            let model = MapboxIndoorViewModel()
            model.update(floors: topology, structures: [a, b], center: a.center)
            XCTAssertEqual(model.selectedLevel, 1)
            for level in [3.0, 2] {
                if byHand { model.pickedLevel = level } else { model.selectedLevel = level }
                XCTAssertEqual(model.visibleFloorIDs, ["A\(Int(level))", "D"])
                XCTAssertEqual(model.selectedLevel, level, "the button reads the floor chosen, not the one drawn for B")
            }
            // Over B its own floor shows, and A keeps the choice.
            model.update(floors: topology, structures: [a, b], center: b.center)
            XCTAssertEqual([model.structure?.id, model.visibleFloorIDs.joined()], ["b", "D"])
            model.update(floors: topology, structures: [a, b], center: a.center)
            XCTAssertEqual(model.selectedLevel, 2)
        }
        // A directory row's floor, chosen for it.
        let model = MapboxIndoorViewModel()
        model.update(floors: topology, structures: [a, b], center: a.center)
        model.focus(at: a.center, floors: [3])
        XCTAssertEqual(model.visibleFloorIDs, ["A3", "D"])
        XCTAssertEqual(model.selectedLevel, 3)
    }

    private func feature(_ id: String, _ points: [(Double, Double)], floor: String = "D") -> MapboxIndoorSharedFeature {
        MapboxIndoorSharedFeature(id: id, floorID: floor, points: points.map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) })
    }
    /// D's in both terminals: a shop's label, a room against the wall and a gate out by its jet bridge.
    private var onD: [MapboxIndoorSharedFeature] {
        [feature("a-shop", [(40.641, -73.789)]), feature("b-shop", [(40.641, -73.786)]),
         feature("a-room", [(40.6405, -73.7885), (40.6405, -73.788), (40.641, -73.788), (40.641, -73.7885)]),
         feature("b-room", [(40.6405, -73.787), (40.6405, -73.7865), (40.641, -73.7865), (40.641, -73.787)]),
         feature("a-gate", [(40.6421, -73.7885)]), feature("b-gate", [(40.6421, -73.7865)]), feature("a-upstairs", [(40.641, -73.789)], floor: "A3")]
    }

    func testAFloorKeptForTheNextTerminalIsOnlyDrawnThere() {
        XCTAssertEqual(MapboxIndoor.drawnBuildings(floors: topology, selected: nil), ["D": ["a", "b"]])
        XCTAssertEqual(MapboxIndoor.drawnBuildings(floors: topology, selected: "A3"), ["A3": ["a"], "D": ["b"]])
        XCTAssertEqual(MapboxIndoor.drawnBuildings(floors: topology, selected: "D"), ["D": ["a", "b"]])
        // A opening on a floor of its own, with nothing chosen.
        let opened = [shared("D", "1", ["a", "b"], z: 0, opens: true), shared("A3", "3", ["a"], z: 2, opens: true)]
        for floors in [opened, opened.reversed()] {
            XCTAssertEqual(MapboxIndoor.drawnBuildings(floors: floors, selected: nil), ["A3": ["a"], "D": ["b"]])
        }
    }

    @MainActor
    func testOnlyTheNextTerminalsPlacesAreLeftOfASharedFloor() throws {
        for order in [[a, b], [b, a]] {
            for walls in [true, false] {
                // Without walls, by the nearer middle.
                let bare = order.map { building in var building = building; if !walls { building.outline = [] }; return building }
                let structures = MapboxIndoor.sharing(onD, among: bare, floors: topology)
                XCTAssertEqual(structures.first { $0.id == "a" }?.sharedFeatureIDs, ["a-shop", "a-room", "a-gate"])
                XCTAssertEqual(structures.first { $0.id == "b" }?.sharedFeatureIDs, ["b-shop", "b-room", "b-gate"])
                let model = MapboxIndoorViewModel()
                model.update(floors: topology, structures: structures, center: a.center)
                XCTAssertEqual(model.phase.parts, [:], "both on D: all of it")
                model.pickedLevel = 3
                XCTAssertEqual(model.phase.current, ["A3", "D"])
                XCTAssertEqual(model.phase.parts, ["D": MapboxIndoorFloorPart(structureIDs: ["b"], featureIDs: ["b-gate", "b-room", "b-shop"])])
                XCTAssertFalse(model.phase.front, "A's floor cross-fades")
                XCTAssertEqual(model.phase.previous, ["D"])
                XCTAssertEqual(model.phase.previousParts, [:], "the floor left fades out whole")
                model.pickedLevel = 2
                XCTAssertEqual(model.phase.parts["D"]?.structureIDs, ["b"])
                model.pickedLevel = 1
                XCTAssertEqual(model.phase.parts, [:])
                XCTAssertEqual(model.phase.current, ["D"])
            }
        }
        // More of B arriving with its tiles joins the set showing.
        let model = MapboxIndoorViewModel()
        model.update(floors: topology, structures: MapboxIndoor.sharing([onD[0]], among: [a, b], floors: topology), center: a.center)
        model.pickedLevel = 3
        let front = model.phase.front
        XCTAssertEqual(model.phase.parts["D"]?.featureIDs, [])
        model.update(floors: topology, structures: MapboxIndoor.sharing(onD, among: [a, b], floors: topology), center: a.center)
        XCTAssertEqual(model.phase.parts["D"]?.featureIDs, ["b-gate", "b-room", "b-shop"])
        XCTAssertEqual(model.phase.front, front)
        // Outside the one terminal loaded, a place may be the other's.
        XCTAssertEqual(MapboxIndoor.sharing(onD, among: [a], floors: topology).first?.sharedFeatureIDs, ["a-shop", "a-room"])
    }

    /// Opening A on its gates takes the shared default from A, not from B.
    @MainActor
    func testOpeningOneTerminalAtItsGatesLeavesTheOtherItsDefault() {
        let floors = [shared("D", "1", ["a", "b"], z: 0, opens: true, purpose: "Baggage Claim"), shared("A3", "3", ["a"], z: 2, purpose: "Gates Level")]
        XCTAssertEqual(MapboxIndoor.openingAtGates(floors).filter(\.isDefault).map(\.id), ["D", "A3"])
        let model = MapboxIndoorViewModel()
        model.update(floors: floors, structures: [a, b], center: a.center)
        XCTAssertEqual(model.visibleFloorIDs, ["A3", "D"])
        XCTAssertEqual(model.selectedLevel, 3)
        XCTAssertEqual(model.selectedFloorDescription, "Gates Level")
        model.update(floors: floors, structures: [a, b], center: b.center)
        XCTAssertEqual(model.selectedLevel, 1)
    }

    @MainActor
    func testAPlaceOnASharedFloorIsInTheTerminalItStandsIn() throws {
        for order in [[a, b], [b, a]] {
            let model = MapboxIndoorViewModel()
            model.update(floors: topology, structures: order, center: nil)
            XCTAssertEqual(model.whereabouts(ofFloor: "D", at: a.center), "Terminal A, Level 1")
            XCTAssertEqual(model.whereabouts(ofFloor: "D", at: b.center), "Terminal B, Level 1")
            XCTAssertEqual(model.whereabouts(ofFloor: "D", structureID: "b", at: a.center), "Terminal B, Level 1", "the feature says")
            let between = CLLocationCoordinate2D(latitude: 40.641, longitude: -73.7875)
            XCTAssertEqual(model.whereabouts(ofFloor: "D", at: between), "Level 1", "in neither")
            XCTAssertEqual(model.whereabouts(ofFloor: "D"), "Level 1")
            XCTAssertEqual(model.whereabouts(ofFloor: "A3"), "Terminal A, Level 3", "one building's floor needs no more")
            // The label found for a directory row, likewise.
            model.update(floors: topology, structures: order, center: b.center)
            model.focus(at: b.center, floors: [], name: "Gate 5")
            model.placeFound(try XCTUnwrap(model.placeQuery), matches: [.init(floorID: "D", coordinate: b.center)])
            XCTAssertEqual(model.structure?.id, "b")
        }
        // Walls that weren't read, that overlap, or a second terminal not loaded: no guess at the terminal.
        let bare = [terminal("a", "Terminal A", west: -73.790, walls: false), terminal("b", "Terminal B", west: -73.787, walls: false)]
        let over = [a, terminal("b", "Terminal B", west: -73.790)]
        for structures in [bare, bare.reversed(), over, over.reversed()] {
            let model = MapboxIndoorViewModel()
            model.update(floors: topology, structures: structures, center: nil)
            XCTAssertEqual(model.whereabouts(ofFloor: "D", at: a.center), "Level 1")
        }
        let model = MapboxIndoorViewModel()
        model.update(floors: topology, structures: [bare[0]], center: nil)
        XCTAssertNil(model.whereabouts(ofFloor: "D", at: b.center))
    }

    func testWallsWithAHole() {
        func ring(_ half: Double) -> [CLLocationCoordinate2D] {
            [(-1.0, -1.0), (-1, 1), (1, 1), (1, -1), (-1, -1)].map { .init(latitude: 40 + $0.0 * half, longitude: -73 + $0.1 * half) }
        }
        let yard = MapboxIndoorStructure(id: "y", name: "", center: .init(latitude: 40, longitude: -73), outline: [[ring(0.002), ring(0.001)]])
        XCTAssertFalse(yard.holds(yard.center))
        XCTAssertTrue(yard.holds(.init(latitude: 40.0015, longitude: -73)))
    }
}
