import CoreLocation
import XCTest
@testable import Waypoint

/// JFK, LGA and EWR as the December 2026 OpenStreetMap sync left them
/// (`Scripts/nyc_airport_sync.py`): places with no mapped floor are in the directory under their
/// terminal and never on a floor, what OSM removed is gone, and stops say what serves them.
@MainActor
final class NYCAirportDirectoryTests: XCTestCase {
    private func parse(_ elements: String) throws -> [IndoorFeature] {
        try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data("{\"elements\":[\(elements)]}".utf8)).features
    }

    private func poi(_ id: String, _ name: String, _ category: IndoorPOI.Category, terminal: String? = nil, detail: String? = nil,
                     level: Double? = nil, at coordinate: CLLocationCoordinate2D = .init(latitude: 40.64, longitude: -73.78)) -> IndoorPOI {
        var poi = IndoorPOI(id: id, name: name, category: category, level: level, coordinate: coordinate)
        poi.terminal = terminal
        poi.detail = detail
        return poi
    }

    // MARK: Parsing

    func testAPlaceWithNoFloorIsAPointThatClaimsNone() throws {
        let features = try parse("""
        {"type":"node","id":1,"lat":40,"lon":-74,"tags":{"amenity":"cafe","name":"Beans","within:terminal":"Terminal 4"}},
        {"type":"way","id":2,"tags":{"shop":"books","name":"Pages","within:terminal":"Terminal 4"},
         "geometry":[{"lat":40,"lon":-74},{"lat":40,"lon":-73.998},{"lat":40.002,"lon":-73.998},{"lat":40.002,"lon":-74}]},
        {"type":"node","id":3,"lat":40,"lon":-74,"tags":{"amenity":"toilets","within:terminal":"Terminal 4"}},
        {"type":"node","id":4,"lat":40,"lon":-74,"tags":{"amenity":"cafe","within:terminal":"Terminal 4"}},
        {"type":"node","id":5,"lat":40,"lon":-74,"tags":{"shop":"gift","name":"Staff","access":"private","within:terminal":"Terminal 4"}},
        {"type":"node","id":6,"lat":40,"lon":-74,"tags":{"amenity":"cafe","name":"Upstairs","level":"2","within:terminal":"Terminal 4"}}
        """)
        XCTAssertEqual(features.map(\.id), [1, 2, 3, 6], "an unnamed café and a staff shop are left out")
        XCTAssertEqual(features.map(\.unflooredIn), ["Terminal 4", "Terminal 4", "Terminal 4", nil], "one mapped with a floor is an ordinary place")
        XCTAssertEqual(features.map(\.levels), [[], [], [], [2]])
        XCTAssertEqual(features.map(\.kind), [.amenity, .shop, .amenity, .amenity])
        XCTAssertEqual(features[2].name, "Restroom")
        XCTAssertFalse(features[1].isArea)
        XCTAssertEqual(features[1].centroid.latitude, 40.001, accuracy: 1e-9)
    }

    func testStopsSayWhatServesThem() throws {
        let features = try parse("""
        {"type":"node","id":1,"lat":40,"lon":-74,"tags":{"highway":"bus_stop","name":"LGA Terminal B","route_ref":"M60-SBS;Q70 SBS; Q72"}},
        {"type":"node","id":2,"lat":40,"lon":-74,"tags":{"railway":"station","name":"Terminal 4","network":"AirTrain JFK"}},
        {"type":"node","id":3,"lat":40,"lon":-74,"tags":{"highway":"bus_stop","name":"Terminal C Bus Stop"}}
        """)
        XCTAssertEqual(features.map(\.name), ["Terminal B Bus Stop", "Terminal 4", "Terminal C Bus Stop"])
        XCTAssertEqual(features.map(\.detail), ["M60 SBS, Q70 SBS, Q72", "AirTrain JFK", nil])
        let ground = IndoorViewModel.groundPlaces(in: features)
        XCTAssertEqual(ground.first { $0.id == "osm-1" }?.detail ?? ground.first { $0.name == "Terminal B Bus Stop" }?.detail, "M60 SBS, Q70 SBS, Q72")
        XCTAssertTrue(ground.allSatisfy { $0.category == .transit })
    }

    // MARK: The bundled airports

    private struct Airport { let code: String; let box: (Double, Double, Double, Double) }
    private let airports = [
        Airport(code: "JFK", box: (40.630, -73.800, 40.656, -73.770)),
        Airport(code: "LGA", box: (40.764, -73.892, 40.779, -73.856)),
        Airport(code: "EWR", box: (40.681, -74.192, 40.703, -74.166)),
    ]

    /// Every bundled cell over the airport, as the model reads them.
    private func neighbourhood(_ code: String) throws -> IndoorViewModel.Neighbourhood {
        let (s, w, n, e) = try XCTUnwrap(airports.first { $0.code == code }).box
        let first = IndoorMapService.Cell(.init(latitude: s, longitude: w)), last = IndoorMapService.Cell(.init(latitude: n, longitude: e))
        var all: [IndoorFeature] = []
        for row in first.row...last.row {
            for column in first.column...last.column {
                guard let url = IndoorMapService.bundledURL(for: .init(row: row, column: column)) else { continue }
                all += try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features
            }
        }
        return IndoorViewModel.makeNeighbourhood(from: all, revision: 0)
    }

    func testEveryTerminalInUseHasGatesFoodAndRestroomsInTheDirectory() throws {
        let expected = ["JFK": ["Terminal 1", "Terminal 4", "Terminal 5", "Terminal 8"],
                        "LGA": ["Terminal A", "Terminal B", "Terminal C"],
                        "EWR": ["Terminal A", "Terminal B", "Terminal C"]]
        for (code, terminals) in expected {
            let hood = try neighbourhood(code)
            let rows = IndoorViewModel.directoryRows(pois: [], gates: hood.gates.map(\.gate), ground: hood.ground, places: hood.places)
            for terminal in terminals {
                let own = rows.filter { $0.terminal == terminal }
                XCTAssertTrue(own.contains { $0.category == .gate }, "\(code) \(terminal) gates")
                XCTAssertTrue(own.contains { $0.category == .food }, "\(code) \(terminal) food")
            }
            // OpenStreetMap has a checkpoint at JFK alone and a baggage claim at Newark alone. The
            // rest are on Mapbox's plan, and aren't made up here (docs/OPEN_MAP_DATA.md).
            let mapped: [IndoorPOI.Category] = [.food, .shop, .restroom, .transit, .ground] + (code == "JFK" ? [.security] : [])
                + (code == "EWR" ? [.baggage] : [])
            for category in mapped {
                XCTAssertTrue(rows.contains { $0.category == category }, "\(code) \(category)")
            }
            XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "\(code): each row once")
        }
    }

    /// A place with no floor changes nothing about a building: not its floors, its plan or which
    /// one the camera is in.
    func testPlacesWithNoFloorStayOutOfTheBuilding() throws {
        for airport in airports {
            let hood = try neighbourhood(airport.code)
            XCTAssertTrue(hood.features.allSatisfy { $0.unflooredIn == nil }, airport.code)
            let unfloored = hood.places.filter(\.floors.isEmpty)
            XCTAssertGreaterThan(unfloored.count, 50, airport.code)
            XCTAssertTrue(unfloored.allSatisfy { $0.terminal != nil }, "\(airport.code): each says its terminal")
        }
    }

    func testJFKTerminal7IsGone() throws {
        let hood = try neighbourhood("JFK")
        XCTAssertFalse(hood.buildings.contains { $0.name?.contains("Terminal 7") == true })
        XCTAssertFalse(hood.ground.contains { $0.name.contains("Terminal 7") })
        XCTAssertFalse(hood.gates.contains { $0.gate.terminal == "Terminal 7" })
        XCTAssertFalse(hood.places.contains { $0.terminal == "Terminal 7" })
    }

    func testTransitSaysWhatServesIt() throws {
        XCTAssertTrue(try neighbourhood("JFK").ground.contains { $0.category == .transit && $0.detail?.contains("AirTrain") == true })
        XCTAssertTrue(try neighbourhood("LGA").ground.contains { $0.name == "Terminal C Bus Stop" && $0.detail == "M60 SBS, Q70 SBS, Q48, Q72" })
    }

    /// A concourse or bridge that isn't named for its terminal belongs to the one it touches.
    func testPartsTakeTheirTerminalsName() throws {
        let labels = Set(try neighbourhood("LGA").terminalLabels.values)
        XCTAssertTrue(labels.isSuperset(of: ["Terminal B", "Terminal C"]), "\(labels)")
        XCTAssertFalse(labels.contains("Eastern Concourse"), "\(labels)")
        XCTAssertEqual(Set(try neighbourhood("LGA").places.compactMap(\.terminal)), ["Terminal A", "Terminal B", "Terminal C"])
    }

    // MARK: The directory

    func testTheTerminalShowingKeepsItsOwnRowForAPlace() {
        let near = CLLocationCoordinate2D(latitude: 40.6402, longitude: -73.78)   // 22 m
        let far = CLLocationCoordinate2D(latitude: 40.65, longitude: -73.78)
        let rows = IndoorViewModel.directoryRows(
            pois: [poi("apple", "Shake Shack", .food, level: 2), poi("osm:r1", "Restroom", .restroom, level: 1)], gates: [], ground: [],
            places: [poi("osm-1", "Shake Shack", .food, at: near), poi("osm-2", "Shake Shack", .food, terminal: "Terminal 8", at: far),
                     poi("r2", "Restroom", .restroom, at: near)])
        XCTAssertEqual(rows.map(\.id), ["apple", "osm:r1", "osm-2", "r2"], "the next restroom along is another restroom")
    }

    func testTheNextShopOfTheSameNameIsAnotherShop() {
        func at(_ metres: Double) -> CLLocationCoordinate2D { .init(latitude: 40.64 + metres / 111_000, longitude: -73.78) }
        // One Apple Hudson stands for the nearest mapped one, not for both within 60 m.
        let rows = IndoorViewModel.directoryRows(pois: [poi("apple", "Hudson", .shop, level: 2)], gates: [], ground: [],
                                                 places: [poi("osm:1", "Hudson", .shop, at: at(26)), poi("osm:2", "Hudson", .shop, at: at(3))])
        XCTAssertEqual(rows.map(\.id), ["apple", "osm:1"])
        XCTAssertFalse(IndoorViewModel.isMappedTwice(poi("a", "Hudson", .shop), poi("b", "Hudson", .shop, at: at(26))))
        XCTAssertTrue(IndoorViewModel.isMappedTwice(poi("a", "Hudson", .shop), poi("b", "Hudson", .shop, at: at(5))))
    }

    /// From Terminal 8 the camera's own cells stop short of Terminal 5, a kilometre away; from
    /// LaGuardia's Terminal B, of Terminal A. The directory has them all the same.
    func testTheDirectoryCoversTheAirportFromAnyTerminal() async throws {
        let cases = [(CLLocationCoordinate2D(latitude: 40.6466, longitude: -73.7895), ["Terminal 1", "Terminal 4", "Terminal 5", "Terminal 8"]),
                     (CLLocationCoordinate2D(latitude: 40.7738, longitude: -73.8715), ["Terminal A", "Terminal B", "Terminal C"]),
                     (CLLocationCoordinate2D(latitude: 40.6838, longitude: -74.1865), ["Terminal A", "Terminal B", "Terminal C"])]
        for (center, terminals) in cases {
            let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
            StubURLProtocol.reset()   // offline: what's bundled
            model.cameraChanged(center: center, distance: 600)
            let started = Date(), deadline = started.addingTimeInterval(15)
            while IndoorDirectoryListing.terminals(in: model.directoryPOIs) != terminals, Date() < deadline {
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertEqual(IndoorDirectoryListing.terminals(in: model.directoryPOIs), terminals)
            XCTAssertTrue(model.directoryPOIs.filter { $0.category == .gate }.allSatisfy { $0.terminal != nil }, "every gate says its terminal")
            print("AIRPORT ready after", Date().timeIntervalSince(started))
            // A far row's own building is known, so its tap can't change a nearer terminal's floor.
            for terminal in terminals {
                let gate = try XCTUnwrap(model.directoryPOIs.first { $0.category == .gate && $0.terminal == terminal })
                XCTAssertNotNil(model.mapboxBuildingTest(for: gate.coordinate), terminal)
            }
            model.cameraChanged(center: center, distance: 5_000)
            XCTAssertTrue(IndoorDirectoryListing.terminals(in: model.directoryPOIs).isEmpty, "gone with the airport")
        }
    }

    /// From just outside JFK's radius to just inside, in one cell: no new cell loads, and the
    /// directory is still the whole airport's.
    func testPanningIntoTheAirportWithinACellBringsAllOfIt() async throws {
        let jfk = try XCTUnwrap(KnownVenue.bundled.first { $0.shortName == "JFK" })
        let edge = jfk.radius / 111_000
        // Along the meridian through the centre, look for a cell the radius crosses.
        let inside = CLLocationCoordinate2D(latitude: jfk.center.latitude + edge - 0.0006, longitude: jfk.center.longitude)
        let outside = CLLocationCoordinate2D(latitude: jfk.center.latitude + edge + 0.0006, longitude: jfk.center.longitude)
        XCTAssertEqual(IndoorMapService.Cell(inside), IndoorMapService.Cell(outside), "one cell")
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        StubURLProtocol.reset()
        model.cameraChanged(center: outside, distance: 600)
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertFalse(model.isAtAirport)
        model.cameraChanged(center: inside, distance: 600)
        XCTAssertTrue(model.isAtAirport)
        let all = ["Terminal 1", "Terminal 4", "Terminal 5", "Terminal 8"], deadline = Date().addingTimeInterval(10)
        while IndoorDirectoryListing.terminals(in: model.directoryPOIs) != all, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(IndoorDirectoryListing.terminals(in: model.directoryPOIs), all)
        model.cameraChanged(center: inside, distance: 5_000)
    }

    /// Terminal 4 has two Eatalys 20 m apart. An Apple listing at either is that one, in the
    /// terminal's own places and again in the airport's directory: two rows, never three.
    func testAnAppleListingIsTheSameMappedPlaceInBothMerges() async throws {
        let mapped = [CLLocationCoordinate2D(latitude: 40.639208, longitude: -73.78142),
                      CLLocationCoordinate2D(latitude: 40.639387, longitude: -73.781461)]
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        StubURLProtocol.reset()
        let center = CLLocationCoordinate2D(latitude: 40.64164, longitude: -73.78087)
        model.cameraChanged(center: center, distance: 600)
        let deadline = Date().addingTimeInterval(15)
        while !(model.currentTerminal == "Terminal 4" && IndoorDirectoryListing.terminals(in: model.directoryPOIs).count == 4), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        func eatalys() -> [IndoorPOI] { model.directoryPOIs.filter { $0.name == "Eataly" } }
        model.show(applePlaces: [])
        XCTAssertEqual(eatalys().count, 2)
        for (index, coordinate) in mapped.enumerated() {
            model.show(applePlaces: [poi("apple", "Eataly", .food, at: coordinate)])
            let rows = eatalys()
            XCTAssertEqual(rows.count, 2, "\(rows.map(\.id))")
            let other = try XCTUnwrap(rows.first { $0.id != "apple" })
            XCTAssertLessThan(IndoorViewModel.metres(from: other.coordinate, to: mapped[1 - index]), 1, "the other one stays")
            XCTAssertEqual(rows.first { $0.id == "apple" }?.floors, [2])
        }
        model.cameraChanged(center: center, distance: 5_000)
    }

    /// The floor button, its banner and the directory call a floor the same thing, at the New York
    /// hubs from the bundled cells (`VenueFloorSigns`).
    func testTheFloorButtonAndTheDirectoryAgreeAtTheHubs() async throws {
        let hubs: [(name: String, lat: Double, lon: Double, floors: [String: String?])] = [
            ("Grand Central Terminal", 40.7527, -73.9772, ["2": "Balcony", "1": "Main Concourse", "B1": "Dining Concourse"]),
            ("Westfield World Trade Center", 40.7114, -74.0111, ["C1": "Balcony", "C2": "Main Level"]),
            ("Moynihan Train Hall", 40.7518, -73.9958, ["1": nil, "2": nil]),
            ("Brookfield Place", 40.7125, -74.0152, ["2": nil]),
        ]
        for hub in hubs {
            let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
            StubURLProtocol.reset()
            model.cameraChanged(center: .init(latitude: hub.lat, longitude: hub.lon), distance: 500)
            let deadline = Date().addingTimeInterval(8)
            while model.levels.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            model.show(applePlaces: [])
            let labels = model.levels.map(\.label)
            for (label, purpose) in hub.floors {
                let level = model.levels.first { $0.label == label }
                XCTAssertNotNil(level, "\(hub.name) has no \(label): \(labels)")
                XCTAssertEqual(level?.purpose, purpose, "\(hub.name) \(label)")
            }
            XCTAssertEqual(Set(labels).count, labels.count, "\(hub.name): \(labels)")
            for poi in model.pois where !poi.floorIsGuess {
                for floor in poi.floors {
                    guard let level = model.levels.first(where: { $0.value == floor }) else { continue }
                    XCTAssertEqual(StatedFloor.label(for: [floor], countsFromZero: model.directoryCountsFromZero ?? false, names: poi.floorNames),
                                   "Level \(level.label)", "\(hub.name): \(poi.name)")
                }
            }
            model.cameraChanged(center: .init(latitude: hub.lat, longitude: hub.lon), distance: 5_000)
        }
    }

    /// A listing that knows its mapped place claims it before one that doesn't can take it.
    func testAMatchedListingClaimsItsPlaceFirst() {
        func at(_ metres: Double) -> CLLocationCoordinate2D { .init(latitude: 40.64 + metres / 111_000, longitude: -73.78) }
        var matched = poi("b", "Hudson", .shop, at: at(30))
        matched.mappedID = "osm:1"
        let rows = IndoorViewModel.directoryRows(pois: [poi("a", "Hudson", .shop, at: at(8)), matched], gates: [], ground: [],
                                                 places: [poi("osm:1", "Hudson", .shop, at: at(10)), poi("osm:2", "Hudson", .shop, at: at(50))])
        XCTAssertEqual(rows.map(\.id), ["a", "b"])
    }

    func testATerminalsStopsAreListedUnderIt() throws {
        XCTAssertEqual(IndoorViewModel.terminalsServed(by: "Terminal C Bus Stop"), ["Terminal C"])
        XCTAssertEqual(IndoorViewModel.terminalsServed(by: "Terminals 5 6"), ["Terminal 5", "Terminal 6"])
        XCTAssertEqual(IndoorViewModel.terminalsServed(by: "Orange Parking Garage"), [])
        func rows(_ code: String, _ terminal: String, _ query: String = "") throws -> [String] {
            IndoorDirectoryListing.groups(of: try neighbourhood(code).ground, query: query, category: .transit, terminal: terminal)
                .flatMap(\.places).map(\.name)
        }
        for terminal in ["Terminal A", "Terminal B", "Terminal C"] {
            XCTAssertEqual(try rows("LGA", terminal), ["\(terminal) Bus Stop"])
            XCTAssertEqual(Set(try rows("EWR", terminal)), [terminal, "\(terminal) Bus Stop"])
        }
        XCTAssertEqual(try rows("LGA", "Terminal C", "m60"), ["Terminal C Bus Stop"])
        XCTAssertEqual(try rows("LGA", "Terminal A", "q70"), [])
        XCTAssertEqual(try rows("JFK", "Terminal 5"), ["Terminals 5 6"])
    }

    func testAStationOnTwoLinesKeepsBoth() throws {
        let hood = IndoorViewModel.makeNeighbourhood(from: try parse("""
        {"type":"node","id":1,"lat":40.704186,"lon":-74.190089,"tags":{"railway":"station","name":"Newark Liberty Airport","network":"AirTrain Newark"}},
        {"type":"node","id":2,"lat":40.70442,"lon":-74.190735,"tags":{"railway":"station","name":"Newark Liberty Airport","network":"Amtrak;NJ Transit"}}
        """), revision: 0)
        let rows = IndoorViewModel.directoryRows(pois: [], gates: [], ground: hood.ground)
        XCTAssertEqual(rows.map(\.detail), ["AirTrain Newark", "Amtrak, NJ Transit"])
    }

    func testRowsSortAsPeopleCountWithTheTerminalShowingFirst() {
        let gates = [poi("a", "Gate 10", .gate, terminal: "Terminal 4"), poi("b", "Gate 9", .gate, terminal: "Terminal 4"),
                     poi("c", "Gate 2", .gate, terminal: "Terminal 5")]
        XCTAssertEqual(IndoorDirectoryListing.groups(of: gates).flatMap(\.places).map(\.id), ["c", "b", "a"])
        XCTAssertEqual(IndoorDirectoryListing.groups(of: gates, current: "Terminal 4").flatMap(\.places).map(\.id), ["b", "a", "c"])
        XCTAssertEqual(IndoorDirectoryListing.terminals(in: [poi("x", "x", .shop, terminal: "Terminal 10")] + gates),
                       ["Terminal 4", "Terminal 5", "Terminal 10"])
    }

    func testNarrowingByKindTerminalAndSearch() {
        let places = [poi("a", "Beans", .food, terminal: "Terminal 4"), poi("b", "Beans", .food, terminal: "Terminal 8"),
                      poi("c", "Pages", .shop, terminal: "Terminal 4"), poi("d", "Gate 8", .gate, terminal: "Terminal 4"),
                      poi("e", "Terminal B Bus Stop", .transit, detail: "M60 SBS, Q72")]
        func ids(_ query: String = "", _ category: IndoorPOI.Category? = nil, _ terminal: String? = nil) -> [String] {
            IndoorDirectoryListing.groups(of: places, query: query, category: category, terminal: terminal).flatMap(\.places).map(\.id).sorted()
        }
        XCTAssertEqual(ids("", .food), ["a", "b"])
        XCTAssertEqual(ids("", nil, "Terminal 4"), ["a", "c", "d"])
        XCTAssertEqual(ids("beans terminal 8"), ["b"])
        XCTAssertEqual(ids("beans t8"), ["b"])
        XCTAssertEqual(ids("t4"), ["a", "c", "d"])
        XCTAssertEqual(ids("gate 8"), ["d"], "not every row in Terminal 8")
        XCTAssertEqual(ids("m60"), ["e"])
        XCTAssertEqual(IndoorDirectoryListing.categories(in: places, terminal: "Terminal 8"), [.food])
    }

    func testTheSecondLineNeverRepeatsTheName() {
        XCTAssertEqual(IndoorDirectoryListing.subtitle(for: poi("a", "Beans", .food, terminal: "Terminal 4"), showsTerminal: true), "Terminal 4")
        XCTAssertNil(IndoorDirectoryListing.subtitle(for: poi("a", "Beans", .food, terminal: "Terminal 4"), showsTerminal: false))
        XCTAssertNil(IndoorDirectoryListing.subtitle(for: poi("a", "Gate 1 · Terminal 4", .gate, terminal: "Terminal 4"), showsTerminal: true))
        XCTAssertEqual(IndoorDirectoryListing.subtitle(for: poi("a", "Howard Beach", .transit, detail: "AirTrain JFK"), showsTerminal: true), "AirTrain JFK")
    }
}
