import CoreLocation
import XCTest
@testable import Waypoint

/// Floors by the building's signs: `level:ref` "3A" on `level=3.5` reads "3A" wherever a floor is
/// named (the floor button, its banner, the directory).
final class IndoorFloorNamesTests: XCTestCase {
    private func feature(_ id: Int64, _ tags: [String: String]) -> IndoorFeature {
        IndoorFeature(id: id, kind: .room, name: nil, levels: IndoorMapParsing.floors(from: tags),
                      coordinates: [.init(latitude: 40.772, longitude: -73.87)], isArea: true,
                      floorRefs: IndoorFloorNames.refs(from: tags))
    }

    /// `level` and `level:ref` pairs, as "3.5/3A".
    private func names(_ pairs: String...) -> [Double: String] {
        let features = pairs.enumerated().map { index, pair in
            let parts = pair.components(separatedBy: "/")
            return feature(Int64(index), parts.count > 1 ? ["level": parts[0], "level:ref": parts[1]] : ["level": parts[0]])
        }
        return IndoorFloorNames.names(in: features, floors: IndoorViewModel.floorValues(in: features))
    }

    func testASignIsReadBesideItsLevel() {
        func refs(_ level: String?, _ ref: String?) -> [Double: String] {
            var tags: [String: String] = [:]
            tags["level"] = level
            tags["level:ref"] = ref
            return IndoorFloorNames.refs(from: tags)
        }
        XCTAssertEqual(refs("3.5", "3A"), [3.5: "3A"])
        XCTAssertEqual(refs("3.5", " Level 3A "), [3.5: "3A"], "the banner says Level itself")
        XCTAssertEqual(refs("1;2.5", "1;M"), [1: "1", 2.5: "M"])
        XCTAssertEqual(refs("1;2;3", "1;3A"), [:], "they don't pair up")
        XCTAssertEqual(refs("1-3", "M"), [:], "one sign for three floors")
        XCTAssertEqual(refs("3.5", ""), [:])
        XCTAssertEqual(refs("3.5", "Ticketing and Check-In"), [:], "a description, not a sign")
        XCTAssertEqual(refs(nil, "3A"), [:])
        XCTAssertEqual(refs("1e20", "3A"), [:])
    }

    func testAFloorIsNamedByItsSign() {
        XCTAssertEqual(names("1", "2", "3", "3.5/3A", "3.5", "4"), [1: "1", 2: "2", 3: "3", 3.5: "3A", 4: "4"])
        XCTAssertEqual(names("1", "2.5/M", "3"), [2.5: "M"])
        XCTAssertEqual(names("1", "3.5/3A", "3.5/3A", "3.5/3B"), [1: "1", 3.5: "3A"], "what most say")
        XCTAssertEqual(names("1/L1", "2/L2"), [1: "L1", 2: "L2"])
        XCTAssertEqual(names("2/2", "-1/-1"), [2: "2", -1: "B1"], "as the button reads")
    }

    func testSignsThatCountDifferentlyAreUsedOnlyWhenEveryFloorHasOne() {
        XCTAssertEqual(names("0/1", "1/2"), [0: "1", 1: "2"])
        XCTAssertEqual(names("0/1", "1", "2"), [:], "or it would read 1, 1, 2")
        XCTAssertEqual(names("0/1", "1/2", "2", "-1"), [0: "1", 1: "2", 2: "3", -1: "B1"], "two that count alike settle the rest")
        XCTAssertEqual(names("-2/1", "0/3", "1/4", "-1", "2"), [-2: "1", -1: "2", 0: "3", 1: "4", 2: "5"], "Hong Kong's")
        XCTAssertEqual(names("0/1", "1/3", "2"), [:], "they don't count alike")
        XCTAssertEqual(names("0/1F", "1", "2"), [:], "or it would read 1F, 1, 2")
        XCTAssertEqual(names("0/G", "1/1", "2/2"), [0: "G", 1: "1", 2: "2"])
        XCTAssertEqual(names("0", "1/1", "2"), [0: "0", 1: "1", 2: "2"], "the signs count from 0 too")
        XCTAssertEqual(StatedFloor.label(for: [1], countsFromZero: true, names: names("0/G", "1/1", "2/2")), "Level 1",
                       "the sign says 1, as the button does")
        XCTAssertEqual(names("3", "3.5/3"), [:], "two floors called 3")
    }

    @MainActor
    func testTheFloorIsNamedInTheButtonBannerAndDirectory() throws {
        let level = IndoorLevel(value: 3.5, name: names("3", "3.5/3A")[3.5])
        XCTAssertEqual(level.label, "3A")
        XCTAssertEqual(IndoorFloorBanner.title(for: level), "Level 3A")
        XCTAssertEqual(StatedFloor.label(for: [3, 3.5], countsFromZero: false, names: [3.5: "3A"]), "Level 3, 3A")
        XCTAssertEqual(StatedFloor.label(for: [0, 3.5], countsFromZero: true, names: [3.5: "3A"]), "Level 1, 3A",
                       "a sign is never counted up")
    }

    /// Apple's names for two gate floors, where neither map has the sign.
    func testAGateFloorWithoutASignGoesByApplesName() {
        XCTAssertEqual(AirportFloorSigns.sign(building: "LGA Terminal B", floor: "2"), "AL")
        XCTAssertEqual(AirportFloorSigns.sign(building: "EWR Terminal C", floor: "M"), "L2")
        XCTAssertNil(AirportFloorSigns.sign(building: "EWR Terminal B", floor: "M"))
        XCTAssertNil(AirportFloorSigns.sign(building: "JFK Terminal 4", floor: "3"), "already Apple's")

        let laGuardia = CLLocationCoordinate2D(latitude: 40.7735, longitude: -73.871), newark = CLLocationCoordinate2D(latitude: 40.696, longitude: -74.177)
        func added(_ names: [Double: String], _ terminal: String, _ place: CLLocationCoordinate2D, _ floors: [Double]) -> [Double: String] {
            AirportFloorSigns.adding(to: names, terminal: terminal, at: place, floors: floors)
        }
        XCTAssertEqual(added([:], "Terminal B", laGuardia, [1, 2, 3.5]), [2: "AL"])
        XCTAssertEqual(added([1: "1", 2: "2", 3.5: "3A"], "Terminal B", laGuardia, [1, 2, 3.5]), [1: "1", 2: "AL", 3.5: "3A"], "beside a real sign")
        XCTAssertEqual(added([2: "G"], "Terminal B", laGuardia, [1, 2]), [2: "G"], "the building's own sign wins")
        XCTAssertEqual(added([:], "Terminal C", newark, [2, 2.5, 3]), [2.5: "L2"])
        XCTAssertEqual(added([:], "Terminal B", newark, [1, 2]), [:], "another airport's Terminal B")
        XCTAssertEqual(added([:], "Terminal B", laGuardia, [1, 3]), [:], "no such floor")
    }

    /// The floor button, banner and card of Mapbox's plan, which picks floors by value all the same.
    func testMapboxFloorsGoByApplesNameInTheirOwnBuildingOnly() {
        func floor(_ name: String, _ index: Int) -> MapboxIndoorFloor {
            MapboxIndoorFloor(id: name, name: name, description: "", structureIDs: ["s"], zIndex: index, isDefault: index == 0,
                              connectedFloorIDs: [], conflictedFloorIDs: [])
        }
        func shown(_ names: [String], _ building: String?) -> ([String], [Double]) {
            let levels = MapboxIndoor.levels(of: names.enumerated().map { floor($1, $0) }, building: building).map(\.level)
            return (levels.map(\.label), levels.map(\.value))
        }
        let laGuardia = shown(["1", "2", "3", "3A", "4"], "LGA Terminal B"), newark = shown(["1", "2", "M", "3", "4"], "EWR Terminal C")
        XCTAssertEqual(laGuardia.0, ["1", "AL", "3", "3A", "4"])
        XCTAssertEqual(newark.0, ["1", "2", "L2", "3", "4"])
        XCTAssertEqual(laGuardia.1, shown(["1", "2", "3", "3A", "4"], nil).1)
        XCTAssertEqual(newark.1, shown(["1", "2", "M", "3", "4"], nil).1)
        XCTAssertEqual(shown(["1", "2", "M", "3"], "EWR Terminal B").0, ["1", "2", "M", "3"])
        XCTAssertEqual(shown(["1", "2", "3", "4"], "JFK Terminal 4").0, ["1", "2", "3", "4"])
    }

    /// A Floor Plan Studio cell: LaGuardia's Terminal B with its mezzanine. Only one room carries the
    /// sign; everything on that floor is named by it, in every outline of the terminal.
    func testAnAuthoredCellsFloorIsNamedThroughout() throws {
        func ring(_ west: Double) -> String {
            [(40.771, west), (40.771, west + 0.002), (40.773, west + 0.002), (40.773, west), (40.771, west)]
                .map { #"{"lat":\#($0.0),"lon":\#($0.1)}"# }.joined(separator: ",")
        }
        func shop(_ id: Int, _ name: String, _ level: String, _ lon: Double, ref: String? = nil) -> String {
            let sign = ref.map { #","level:ref":"\#($0)""# } ?? ""
            return #"{"type":"node","id":\#(id),"lat":40.772,"lon":\#(lon),"tags":{"shop":"gift","name":"\#(name)","level":"\#(level)"\#(sign)}}"#
        }
        var elements = [#"{"type":"way","id":1,"tags":{"aeroway":"terminal","name":"Terminal B"},"geometry":[\#(ring(-73.872))]}"#,
                        shop(100, "Orpheus", "3.5", -73.871, ref: "3A"), shop(101, "Apollo", "3.5", -73.8711)]
        for index in 0..<8 { elements.append(shop(200 + index, "Shop \(index)", index < 4 ? "3" : "4", -73.8715 + Double(index) * 0.00005)) }
        let response = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(#"{"elements":[\#(elements.joined(separator: ","))]}"#.utf8))
        let hood = IndoorViewModel.makeNeighbourhood(from: response.features, revision: 0)
        XCTAssertEqual(hood.floorNames, [1: [3: "3", 3.5: "3A", 4: "4"]])
        let apollo = try XCTUnwrap(hood.places.first { $0.name == "Apollo" })
        XCTAssertEqual(StatedFloor.label(for: apollo.floors, countsFromZero: false, names: apollo.floorNames), "Level 3A")
    }

    /// Chinook Centre's vacant units are rooms named "Empty": drawn, but no store in Browse.
    func testAVacantUnitHasNoName() {
        typealias Element = OverpassIndoorResponse.Element
        XCTAssertTrue(Element.isVacant(["indoor": "room", "name": "Empty", "level": "1"]))
        XCTAssertTrue(Element.isVacant(["shop": "vacant", "name": "McDonald's"]), "the last tenant's name")
        XCTAssertFalse(Element.isVacant(["shop": "clothes", "name": "Closed"]), "a clothes brand")
        XCTAssertFalse(Element.isVacant(["indoor": "room", "name": "Empty Bottle"]))
        XCTAssertFalse(Element.isVacant(nil))
    }

    /// Tokyo's cells carry English names beside the Japanese ones; a phone reading Latin letters shows those.
    func testAnotherScriptsNameIsReadInEnglish() throws {
        typealias Element = OverpassIndoorResponse.Element
        for language in ["en-US", "es-419", "de", nil] { XCTAssertTrue(Element.readsLatinScript(language), language ?? "none") }
        for language in ["ja-JP", "ko", "zh-Hant-TW", "ar", "el", "ru"] { XCTAssertFalse(Element.readsLatinScript(language), language) }
        for name in ["東京駅", "ГУМ", "GINZA 三越"] { XCTAssertTrue(Element.isInAnotherScript(name), name) }
        for name in ["Köln Hbf", "Złote Tarasy", "Gate 12", "", nil] { XCTAssertFalse(Element.isInAnotherScript(name), name ?? "none") }
        let json = #"{"type":"node","id":1,"lat":35.68,"lon":139.76,"tags":{"shop":"bakery","level":"0","name":"東京","name:en":"Tokyo"}}"#
        let element = try JSONDecoder().decode(Element.self, from: Data(json.utf8))
        XCTAssertEqual(element.tags?["name"], Element.readsLatinScript(Locale.preferredLanguages.first) ? "Tokyo" : "東京")
    }

    /// The card a tap on our airport plan opens says the floor the place's row in Browse says.
    func testACardAndItsDirectoryRowSayOneFloor() {
        func place(_ id: String, _ floor: Double, names: [Double: String] = [:]) -> IndoorPOI {
            var poi = IndoorPOI(id: id, name: id, category: .shop, level: floor, coordinate: .init(latitude: 33.64, longitude: -84.43))
            poi.floorNames = names
            poi.terminal = "Terminal 4"
            return poi
        }
        func said(_ directory: [IndoorPOI], settled: Bool?) -> (card: [String?], browse: [String?]) {
            let counts = IndoorDirectoryView.countsFromZero(in: directory, settled: settled)
            return (directory.map { AirportSpot(place: $0, airport: "JFK", directory: directory, countsFromZeroSettled: settled).whereabouts },
                    directory.map { place in IndoorDirectoryView.floorLabel(for: place, countsFromZero: counts).map { "JFK Terminal 4, \($0)" } })
        }
        // No signs, and nothing has settled how the venue counts: its floor 0 does.
        let unsigned = said([place("a", 0), place("b", 1)], settled: nil)
        XCTAssertEqual(unsigned.card, ["JFK Terminal 4, Level 1", "JFK Terminal 4, Level 2"])
        XCTAssertEqual(unsigned.card, unsigned.browse)
        // Settled either way, that wins.
        for (settled, floors) in [(true, ["1", "2"]), (false, ["0", "1"])] {
            let got = said([place("a", 0), place("b", 1)], settled: settled)
            XCTAssertEqual(got.card, floors.map { "JFK Terminal 4, Level \($0)" })
            XCTAssertEqual(got.card, got.browse)
        }
        // Signed floors read as signed, however the rest are counted.
        let names: [Double: String] = [0: "G", 1: "1", 3.5: "3A"]
        for settled in [nil, true, false] {
            let got = said([place("a", 0, names: names), place("b", 1, names: names), place("c", 3.5, names: names)], settled: settled)
            XCTAssertEqual(got.card, ["JFK Terminal 4, Level G", "JFK Terminal 4, Level 1", "JFK Terminal 4, Level 3A"])
            XCTAssertEqual(got.card, got.browse)
        }
        // One only guessed says no floor, and doesn't settle the count.
        var guess = place("d", 0)
        guess.floorIsGuess = true
        let guessed = said([guess, place("b", 1)], settled: nil)
        XCTAssertEqual(guessed.card, ["JFK Terminal 4", "JFK Terminal 4, Level 1"])
        XCTAssertEqual(guessed.browse, [nil, "JFK Terminal 4, Level 1"])
    }
}

/// A Hong Kong mall whose floors -2 to 2 are signed 1 to 5, with a store only Apple lists.
@MainActor
final class OffsetFloorSignTests: XCTestCase {
    private var cacheFolder: URL!

    override func setUp() {
        super.setUp()
        cacheFolder = FileManager.default.temporaryDirectory.appendingPathComponent("IndoorTests-\(UUID().uuidString)")
        IndoorMapService.cacheDirectoryOverride = cacheFolder
        IndoorMapService.usesManifest = false
    }

    override func tearDown() {
        IndoorMapService.cacheDirectoryOverride = nil
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: cacheFolder)
        super.tearDown()
    }

    /// Apple lists some of a public building's rooms too. Merged with a plain service, a lab keeps its icon and
    /// label; where Apple knows better (a café), that wins.
    func testAHallsRoomKeepsItsIconWhenAppleListsItToo() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let cell = try String(contentsOf: root.appendingPathComponent("IndoorCells/indoor_6768_-12563.json"), encoding: .utf8)
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in cell }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        model.cameraChanged(center: CLLocationCoordinate2D(latitude: 40.60959, longitude: -75.37655), distance: 250)
        let deadline = Date().addingTimeInterval(8)
        while !model.pois.contains(where: { $0.name == "Lab L132" }), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let lab = try XCTUnwrap(model.pois.first { $0.name == "Lab L132" }), office = try XCTUnwrap(model.pois.first { $0.name == "Office L128" })
        XCTAssertEqual(IndoorPOIStyle.symbol(for: lab), "flask.fill")

        model.show(applePlaces: [IndoorPOI(id: "apple:lab", name: lab.name, category: .other, level: nil, coordinate: lab.coordinate),
                                 IndoorPOI(id: "apple:office", name: office.name, category: .food, level: nil, coordinate: office.coordinate)])
        let merged = try XCTUnwrap(model.pois.first { $0.id == "apple:lab" })
        XCTAssertNotNil(merged.mappedID, "matched with the mapped room")
        XCTAssertEqual(merged.category, .service)
        XCTAssertEqual(IndoorPOIStyle.symbol(for: merged), "flask.fill")
        XCTAssertTrue(merged.isProminent, "it keeps its label")
        XCTAssertEqual(model.pois.first { $0.id == "apple:office" }?.category, .food)

        let atm = IndoorPOI(id: "apple:lab", name: lab.name, category: .service, level: nil, coordinate: lab.coordinate, hint: "MKPOICategoryATM")
        model.show(applePlaces: [atm])
        XCTAssertEqual(IndoorPOIStyle.symbol(for: try XCTUnwrap(model.pois.first { $0.id == "apple:lab" })), "dollarsign", "Apple says what it is")
        model.cameraChanged(center: lab.coordinate, distance: 5_000)
    }

    /// Apple pins Seabrook Commons' Yankee Candle and Service Credit Union at the shopping center's street address, on
    /// the Walmart. Each shows once, where OpenStreetMap maps it (#218).
    func testAStoreApplePinsAtTheMallsAddressShowsOnceWhereItIsMapped() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let cell = try String(contentsOf: root.appendingPathComponent("IndoorCells/indoor_7148_-11812.json"), encoding: .utf8)
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in cell }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        model.cameraChanged(center: CLLocationCoordinate2D(latitude: 42.8935, longitude: -70.8685), distance: 500)
        let deadline = Date().addingTimeInterval(8)
        while !model.pois.contains(where: { $0.name == "Yankee Candle" }), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let mapped = try XCTUnwrap(model.pois.first { $0.name == "Yankee Candle" })

        let address = CLLocationCoordinate2D(latitude: 42.894813, longitude: -70.866851)
        func apple(_ id: String, _ name: String, at place: CLLocationCoordinate2D) -> IndoorPOI {
            IndoorPOI(id: "apple:\(id)", name: name, category: .shop, level: nil, coordinate: place)
        }
        model.show(applePlaces: [apple("yankee", "Yankee Candle", at: address), apple("lancome", "Lancôme", at: address)])
        let candles = model.pois.filter { $0.name == "Yankee Candle" }
        XCTAssertEqual(candles.map(\.id), ["apple:yankee"], "Apple's details, once")
        XCTAssertEqual(candles.first?.mappedID, mapped.id)
        XCTAssertEqual(candles.first?.coordinate.latitude, mapped.coordinate.latitude)
        XCTAssertEqual(candles.first?.coordinate.longitude, mapped.coordinate.longitude)
        XCTAssertEqual(candles.first?.floors, mapped.floors)
        // OpenStreetMap has no Lancôme there: it goes in the one store that sells it, not on the Walmart (#227).
        let outlines = Dictionary(model.features.filter { $0.isArea && $0.kind == .shop }.map { ($0.name ?? "", $0.coordinates) }, uniquingKeysWith: { a, _ in a })
        let lancome = try XCTUnwrap(model.pois.first { $0.name == "Lancôme" })
        XCTAssertTrue(IndoorViewModel.contains(try XCTUnwrap(outlines["Ulta Beauty"]), lancome.coordinate))
        XCTAssertFalse(IndoorViewModel.contains(try XCTUnwrap(outlines["Walmart Supercenter"]), lancome.coordinate))
        let ulta = try XCTUnwrap(model.pois.first { $0.name == "Ulta Beauty" })
        XCTAssertGreaterThan(IndoorViewModel.metres(from: ulta.coordinate, to: lancome.coordinate), 5, "clear of Ulta's own label")
        XCTAssertEqual(lancome.floors, ulta.floors)
        model.cameraChanged(center: mapped.coordinate, distance: 5_000)
    }

    func testTwoStoresOfOneNameStayTwo() {
        func poi(_ id: String, _ name: String, _ latitude: Double) -> IndoorPOI {
            IndoorPOI(id: id, name: name, category: .food, level: 0,
                      coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -70.8685), additionalLevels: [0])
        }
        func misplaced(_ listed: [IndoorPOI], _ mapped: [IndoorPOI]) -> [Int: String] {
            let byName = IndoorViewModel.twinsByName(mapped)
            let near = listed.map { IndoorViewModel.mappedTwin(of: $0, among: mapped) }
            return IndoorViewModel.misplacedTwins(of: listed, matched: near, addressPins: Set(listed.indices), among: byName).mapValues(\.id)
        }
        let mapped = [poi("osm:1", "Starbucks", 42.8930)]
        XCTAssertEqual(misplaced([poi("a", "Starbucks", 42.8950)], mapped), [0: "osm:1"])
        XCTAssertEqual(misplaced([poi("a", "Starbucks", 42.8930)], mapped), [:], "already matched")
        XCTAssertEqual(misplaced([poi("a", "Starbucks", 42.8950), poi("b", "Starbucks", 42.8930)], mapped), [:], "Apple lists two")
        XCTAssertEqual(misplaced([poi("a", "Starbucks", 42.8950)], mapped + [poi("osm:2", "Starbucks", 42.8910)]), [:], "two are mapped")
        XCTAssertEqual(misplaced([poi("a", "Restroom", 42.8950)], [poi("osm:3", "Restroom", 42.8930)]), [:], "many of a kind")
        XCTAssertEqual(misplaced([poi("a", "Lancôme", 42.8950)], mapped), [:])
    }

    private func listing(_ id: String, _ name: String, _ latitude: Double, _ longitude: Double, address: String? = nil,
                         category: IndoorPOI.Category = .food, statedFloor: Int? = nil) -> IndoorPOI {
        IndoorPOI(id: "apple:\(id)", name: name, category: category, level: nil,
                  coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude), statedFloor: statedFloor, address: ListedAddress(address))
    }

    /// A pin of a store's own may be a second branch OpenStreetMap doesn't have; so may one on another floor.
    func testOnlyAnAddressPinIsMoved() {
        let walmart = IndoorFeature(id: 9, kind: .shop, name: "Walmart", levels: [0],
                                    coordinates: [(42.8940, -70.8680), (42.8940, -70.8670), (42.8946, -70.8670), (42.8946, -70.8680), (42.8940, -70.8680)]
                                        .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }, isArea: true)
        let candle = listing("candle", "Yankee Candle", 42.8950, -70.8660)
        XCTAssertEqual(IndoorViewModel.addressPins(of: [candle, listing("other", "GNC", 42.8952, -70.8660)], stores: [walmart]), [])
        XCTAssertEqual(IndoorViewModel.addressPins(of: [candle, listing("other", "GNC", 42.8950, -70.8660)], stores: []), [0, 1], "one spot, two names")
        XCTAssertEqual(IndoorViewModel.addressPins(of: [candle, listing("atm", "Yankee Candle", 42.8950, -70.8660)], stores: []), [])
        XCTAssertEqual(IndoorViewModel.addressPins(of: [listing("in", "Yankee Candle", 42.8943, -70.8675)], stores: [walmart]), [0], "on the Walmart")
        XCTAssertEqual(IndoorViewModel.addressPins(of: [listing("own", "Walmart", 42.8943, -70.8675)], stores: [walmart]), [])

        let mapped = [IndoorPOI(id: "osm:1", name: "Yankee Candle", category: .shop, level: 0,
                                coordinate: CLLocationCoordinate2D(latitude: 42.8930, longitude: -70.8685), additionalLevels: [0])]
        func moved(_ place: IndoorPOI, pins: Set<Int>) -> Bool {
            !IndoorViewModel.misplacedTwins(of: [place], matched: [nil], addressPins: pins, among: IndoorViewModel.twinsByName(mapped)).isEmpty
        }
        XCTAssertTrue(moved(candle, pins: [0]))
        XCTAssertFalse(moved(candle, pins: []), "Apple's own spot for it")
        XCTAssertFalse(moved(listing("up", "Yankee Candle", 42.8950, -70.8660, statedFloor: 3), pins: [0]), "Level 3 isn't the ground floor")
        XCTAssertFalse(moved(listing("up", "Yankee Candle", 42.8950, -70.8660, statedFloor: 2), pins: [0]), "nor is Level 2")
        XCTAssertTrue(moved(listing("street", "Yankee Candle", 42.8950, -70.8660, statedFloor: 1), pins: [0]))
        func movedTo(_ level: Double, stated: Int) -> Bool {
            let up = [IndoorPOI(id: "osm:1", name: "Yankee Candle", category: .shop, level: level, coordinate: mapped[0].coordinate, additionalLevels: [level])]
            return !IndoorViewModel.misplacedTwins(of: [listing("a", "Yankee Candle", 42.8950, -70.8660, statedFloor: stated)], matched: [nil],
                                                   addressPins: [0], among: IndoorViewModel.twinsByName(up)).isEmpty
        }
        XCTAssertFalse(movedTo(2, stated: 1), "Level 1 is 0 or 1 on the map, not 2")
        XCTAssertTrue(movedTo(1, stated: 1))
        XCTAssertTrue(movedTo(1, stated: 2))
        XCTAssertFalse(movedTo(-1, stated: 0))
    }

    /// The only Starbucks Apple lists may be the one in the Target, and the only one mapped another.
    func testABranchInsideABigStoreStaysThere() {
        func store(_ name: String, _ shop: String?) -> IndoorFeature {
            IndoorFeature(id: 9, kind: .shop, name: name, levels: [0],
                          coordinates: [(42.8940, -70.8680), (42.8940, -70.8670), (42.8946, -70.8670), (42.8946, -70.8680), (42.8940, -70.8680)]
                              .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }, isArea: true, subtype: shop)
        }
        func isInside(_ name: String, _ category: IndoorPOI.Category, _ host: IndoorFeature, latitude: Double = 42.8943) -> Bool {
            !IndoorViewModel.branchesInside(of: [listing("a", name, latitude, -70.8675, category: category)], stores: [host]).isEmpty
        }
        let target = store("Target", "department_store")
        XCTAssertTrue(isInside("Starbucks", .food, target))
        XCTAssertTrue(isInside("Ulta Beauty", .shop, target))
        XCTAssertFalse(isInside("Yankee Candle", .shop, target))
        XCTAssertFalse(isInside("Target", .shop, target))
        XCTAssertFalse(isInside("Starbucks", .food, target, latitude: 42.8950), "outside it")
        XCTAssertFalse(isInside("Starbucks", .food, store("GNC", "nutrition_supplements")), "no room for one")

        let place = listing("a", "Starbucks", 42.8943, -70.8675)
        let mapped = [IndoorPOI(id: "osm:1", name: "Starbucks", category: .food, level: 0, coordinate: CLLocationCoordinate2D(latitude: 42.8930, longitude: -70.8685))]
        XCTAssertTrue(IndoorViewModel.misplacedTwins(of: [place], matched: [nil], addressPins: [0], branchesInside: [0],
                                                     among: IndoorViewModel.twinsByName(mapped)).isEmpty)
    }

    /// Magnolia Shopping Center: Apple lists the Ralphs' Starbucks at its own address and at the liquor store's (#228).
    func testAStoreAppleListsTwiceShowsOnce() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let cell = try String(contentsOf: root.appendingPathComponent("IndoorCells/indoor_5739_-19968.json"), encoding: .utf8)
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in cell }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let middle = CLLocationCoordinate2D(latitude: 34.43603, longitude: -119.80347)
        model.cameraChanged(center: middle, distance: 500)
        let deadline = Date().addingTimeInterval(8)
        while !model.pois.contains(where: { $0.name == "Ralphs" }), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        let listed = [
            listing("wrong", "Starbucks Coffee Company", 34.435938, -119.804020, address: "5110 Hollister Ave, Santa Barbara, CA  93111, United States"),
            listing("right", "Starbucks Coffee Company", 34.435771, -119.803991, address: "5170 Hollister Ave, Santa Barbara, CA  93111, United States"),
            listing("ralphs", "Ralphs", 34.435809, -119.803946, address: "5170 Hollister Ave, Santa Barbara, CA  93111, United States", category: .shop),
            listing("liquor", "Magnolia Liquors", 34.435279, -119.802787, address: "5110 Hollister Ave, Santa Barbara, CA  93111, United States", category: .shop)
        ]
        model.show(applePlaces: listed)
        XCTAssertEqual(model.pois.filter { $0.name == "Starbucks Coffee Company" }.map(\.id), ["apple:right"])
        XCTAssertEqual(model.pois.filter { $0.name == "Ralphs" }.count, 1)
        model.show(applePlaces: listed.reversed())
        XCTAssertEqual(model.pois.filter { $0.name == "Starbucks Coffee Company" }.map(\.id), ["apple:right"], "whichever search answers first")
        model.cameraChanged(center: middle, distance: 5_000)
    }

    func testRealBranchesOfAChainStay() {
        func dropped(_ places: [IndoorPOI], mapped: [IndoorPOI] = []) -> Set<String> {
            Set(IndoorViewModel.repeatedListings(in: places, mappedByName: IndoorViewModel.twinsByName(mapped)).map { places[$0].id })
        }
        let one = listing("1", "Starbucks", 34.43590, -119.80400, address: "10 Main St, Goleta, CA")
        XCTAssertEqual(dropped([one, listing("2", "Starbucks", 34.43605, -119.80400, address: "10 Main St, Goleta, CA")]), ["apple:2"])
        XCTAssertEqual(dropped([one, listing("2", "Starbucks", 34.43640, -119.80400, address: "10 Main St, Goleta, CA")]), [], "55 m apart")
        XCTAssertEqual(dropped([listing("1", "Starbucks", 34.43590, -119.80400, address: "10 Main St, Unit 4, Goleta, CA"),
                                listing("2", "Starbucks", 34.43605, -119.80400, address: "10 Main St, Unit 9, Goleta, CA")]), [], "two units")
        XCTAssertEqual(dropped([one, listing("2", "Starbucks", 34.43605, -119.80400, address: "20 Main St, Goleta, CA"),
                                listing("3", "Ralphs", 34.43590, -119.80410, address: "10 Main St, Goleta, CA"),
                                listing("4", "Target", 34.43610, -119.80410, address: "20 Main St, Goleta, CA")]), [], "each in a store of its own")
        XCTAssertEqual(dropped([listing("1", "Starbucks", 34.43590, -119.80400, address: "10 Main St, Level 1, Goleta, CA", statedFloor: 1),
                                listing("2", "Starbucks", 34.43605, -119.80400, address: "10 Main St, Level 2, Goleta, CA", statedFloor: 2)]), [], "two floors")
        let mapped = [34.43590, 34.43605].map {
            IndoorPOI(id: "osm:\($0)", name: "Starbucks", category: .food, level: 0, coordinate: CLLocationCoordinate2D(latitude: $0, longitude: -119.804))
        }
        XCTAssertEqual(dropped([one, listing("2", "Starbucks", 34.43605, -119.80400)], mapped: mapped), [], "OpenStreetMap has both")
        XCTAssertEqual(dropped([listing("a", "Coinstar", 34.4359, -119.804, category: .service), listing("b", "Coinstar", 34.4359, -119.8041, category: .service)]), [])
    }

    func testACounterGoesInTheOnlyStoreThatHasIt() {
        func store(_ name: String) -> IndoorPOI { listing(name, name, 42.8930, -70.8680, category: .shop) }
        func host(_ name: String, _ stores: [String], listed: [String] = []) -> String? {
            IndoorViewModel.counterHost(of: store(name), among: IndoorViewModel.twinsByName(stores.map(store)), listed: listed.map(store))?.name
        }
        XCTAssertNil(host("Lancôme", ["Ulta Beauty", "Walmart"], listed: ["Lancôme", "Ulta Beauty", "Macy's"]), "a Macy's only Apple has")
        XCTAssertEqual(host("Lancôme", ["Ulta Beauty"], listed: ["Lancôme", "Ulta Beauty", "Walmart"]), "Ulta Beauty")
        XCTAssertEqual(host("Lancôme", ["Ulta Beauty", "Walmart"]), "Ulta Beauty")
        XCTAssertNil(host("Lancôme", ["Ulta Beauty", "Macy's"]), "either could have it")
        XCTAssertNil(host("Lancôme", ["Walmart"]))
        XCTAssertNil(host("Coinstar", ["Ulta Beauty"]))
    }

    /// Royal Plaza, Pinecrest Village Plaza, Calvert Village and the Wyndham Grand, and neighbors that only look alike (#235).
    func testNamesAFewWordsApart() {
        for (a, b) in [("Araz International Grocery", "Araz International Grocery Market"), ("Paik's Noodle", "Paik's Noodle Hong Kong Banjeom"),
                       ("Papa Johns Pizza", "Papa John's"), ("CAO Bakery & Cafe", "CAO"), ("Pam's Hallmark Shoppe", "Hallmark"),
                       ("3 Rivers Restaurant And Lounge", "3 Rivers Lounge"), ("Café Rouge Restaurant", "Cafe Rouge")] {
            XCTAssertTrue(IndoorViewModel.isLooselySame(a, b), "\(a) / \(b)")
            XCTAssertTrue(IndoorViewModel.isLooselySame(b, a), "\(b) / \(a)")
        }
        for (a, b) in [("Petco", "Petco Grooming"), ("Safeway", "Safeway Pharmacy"), ("Gap", "Gap Kids"), ("Target", "Target Optical"),
                       ("Banana Republic", "Banana Republic Factory Store"), ("Nick's Pizza", "Nick's Market"), ("Pizza", "Pizza Hut"),
                       ("Green Yunnan Restaurant", "Yunnan Restaurant"), ("Bath", "Bath & Body Works"), ("Trader Joe's", "Trader Joe's Wine Shop"),
                       ("Sushi Restaurant", "Sushi Bar"), ("Ross", "Marshalls")] {
            XCTAssertFalse(IndoorViewModel.isLooselySame(a, b), "\(a) / \(b)")
            XCTAssertFalse(IndoorViewModel.isLooselySame(b, a), "\(b) / \(a)")
        }
        XCTAssertTrue(IndoorViewModel.isLooselySame("Macy's Sunglass Hut", "Sunglass Hut"))
        XCTAssertFalse(IndoorViewModel.isLooselySame("Macy's Sunglass Hut", "Sunglass Hut", others: ["macys"]), "a counter in the Macy's here")
    }

    func testAStoreNamedALittleDifferentlyShowsOnce() {
        func mapped(_ id: String, _ name: String, _ latitude: Double, category: IndoorPOI.Category = .food, level: Double = 0) -> IndoorPOI {
            IndoorPOI(id: "osm:\(id)", name: name, category: category, level: level,
                      coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: -118.5230), additionalLevels: [level])
        }
        func loose(_ listed: [IndoorPOI], _ stores: [IndoorPOI], venue: [String] = ["Royal Plaza"]) -> (twins: [Int: String], covered: Set<Int>) {
            let near = listed.map { IndoorViewModel.mappedTwin(of: $0, among: stores) }
            let result = IndoorViewModel.looseTwins(of: listed, matched: near, among: stores, venueNames: venue)
            return (result.twins.mapValues(\.id), result.covered)
        }
        // 0.0001 degrees of latitude is 11 m.
        let noodle = listing("n", "Paik's Noodle", 34.2640, -118.5230), unit = mapped("1", "Paik's Noodle Hong Kong Banjeom", 34.2642)
        XCTAssertEqual(loose([noodle], [unit]).twins, [0: "osm:1"])
        XCTAssertEqual(loose([listing("n", "Paik's Noodle", 34.2650, -118.5230)], [unit]).twins, [:], "90 m away")
        XCTAssertEqual(loose([listing("n", "Paik's Noodle", 34.2640, -118.5230, category: .shop)], [unit]).twins, [:], "another kind of place")
        var grocery = listing("g", "Araz International Grocery", 34.2640, -118.5230), market = mapped("4", "Araz International Grocery Market", 34.2641, category: .shop)
        (grocery.hint, market.hint) = ("MKPOICategoryFoodMarket", "supermarket")
        XCTAssertEqual(loose([grocery], [market]).twins, [0: "osm:4"], "a grocery is food to Apple and a shop to OpenStreetMap")
        XCTAssertEqual(loose([listing("n", "Paik's Noodle", 34.2640, -118.5230, statedFloor: 3)], [unit]).twins, [:], "another floor")
        XCTAssertEqual(loose([noodle, listing("m", "Paik's Noodle Hong Kong Banjeom", 34.2642, -118.5230)], [unit]).twins, [:], "Apple lists both")
        XCTAssertEqual(loose([noodle], [unit, mapped("2", "Paik's Noodle", 34.2640)]).twins, [:], "both are mapped")
        XCTAssertEqual(loose([noodle, listing("o", "Paik's Noodle House", 34.2643, -118.5230)], [unit]).twins.count, 1, "one listing each")

        // The hotel's name in front, and two places mapped for one listing.
        let both = listing("r", "Wyndham Grand - 3 Rivers Restaurant And Lounge", 34.2640, -118.5230)
        let rivers = loose([both], [mapped("1", "3 Rivers Restaurant", 34.2641), mapped("2", "3 Rivers Lounge", 34.2642)], venue: ["Wyndham Grand Pittsburgh Downtown"])
        XCTAssertEqual(rivers.covered, [0], "the map has the two")
        XCTAssertEqual(rivers.twins, [:])

        // The center itself among its own stores; not when it is the store.
        let itself = listing("p", "Royal Plaza", 34.2640, -118.5230, category: .shop)
        XCTAssertEqual(loose([itself, noodle], [unit]).covered, [0])
        XCTAssertEqual(loose([itself, noodle], [unit, mapped("3", "Royal Plaza", 34.2640, category: .shop)]).covered, [], "a store of that name is mapped")
    }

    func testListedAddress() {
        XCTAssertEqual(ListedAddress("700 Lafayette Rd, Unit 120, Seabrook, NH  03874, United States")?.number, "700")
        XCTAssertEqual(ListedAddress("700 Lafayette Rd, Unit 120, Seabrook, NH  03874, United States")?.unit, "120")
        XCTAssertEqual(ListedAddress("Seabrook Commons, 700 Lafayette Rd, Ste 204, Seabrook, NH")?.number, "700")
        XCTAssertEqual(ListedAddress("5142 Hollister Ave, #250, Santa Barbara, CA")?.unit, "250")
        XCTAssertNil(ListedAddress("5170 Hollister Ave, Santa Barbara, CA")?.unit)
        XCTAssertNil(ListedAddress(nil))
    }

    func testAnAppleOnlyStoreOpensOnTheFloorItsAddressSigns() async throws {
        let middle = CLLocationCoordinate2D(latitude: 22.345, longitude: 114.0205)
        let ring = [(-1.0, -1.0), (-1, 1), (1, 1), (1, -1), (-1, -1)]
            .map { #"{"lat":\#(middle.latitude + $0.0 * 0.001),"lon":\#(middle.longitude + $0.1 * 0.001)}"# }.joined(separator: ",")
        var elements = [#"{"type":"way","id":1,"tags":{"shop":"mall","building":"yes","name":"Harbour Mall"},"geometry":[\#(ring)]}"#]
        for (index, level) in (-2...2).enumerated() {
            for copy in 0..<2 {
                elements.append(#"{"type":"node","id":\#(100 + index * 10 + copy),"lat":\#(middle.latitude - 0.0008),"lon":\#(middle.longitude - 0.0008 + Double(index * 2 + copy) * 0.00005),"tags":{"shop":"gift","name":"Shop \#(index)\#(copy)","level":"\#(level)","level:ref":"\#(index + 1)"}}"#)
            }
        }
        let body = #"{"elements":[\#(elements.joined(separator: ","))]}"#
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in body }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        model.cameraChanged(center: middle, distance: 300)
        let deadline = Date().addingTimeInterval(8)
        while model.levels.count < 5, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.levels.sorted { $0.value < $1.value }.map(\.label), ["1", "2", "3", "4", "5"])

        func apple(_ name: String, _ address: String, at place: CLLocationCoordinate2D) -> IndoorPOI {
            var poi = IndoorPOI(id: "apple:\(name)", name: name, category: .shop, level: nil, coordinate: place)
            poi.statedFloor = StatedFloor.floor(in: address, groundIsOne: VenueFloorSigns.groundIsOne(at: middle))
            return poi
        }
        let corner = CLLocationCoordinate2D(latitude: middle.latitude + 0.0008, longitude: middle.longitude + 0.0008)
        let twinned = CLLocationCoordinate2D(latitude: middle.latitude - 0.0008, longitude: middle.longitude - 0.0008)
        model.show(applePlaces: [apple("Lantern Books", "Shop 512, Level 5, Harbour Mall", at: corner),
                                 apple("Tower Office", "Level 28, Harbour Tower", at: corner),
                                 apple("Shop 00", "Level 5, Harbour Mall", at: twinned)])
        let store = try XCTUnwrap(model.directoryPOIs.first { $0.name == "Lantern Books" }, "not taken for one above the mall")
        XCTAssertEqual(store.floors, [2])
        let counts = IndoorDirectoryView.countsFromZero(in: model.directoryPOIs, settled: model.directoryCountsFromZero)
        XCTAssertEqual(IndoorDirectoryView.floorLabel(for: store, countsFromZero: counts), "Level 5")
        XCTAssertFalse(model.directoryPOIs.contains { $0.name == "Tower Office" })
        // Signed 1 on the map and "Level 5" in the address: two branches, since the signs say which floor is which (#251).
        XCTAssertEqual(model.directoryPOIs.first { $0.id == "apple:Shop 00" }?.floors, [2])
        XCTAssertEqual(model.directoryPOIs.first { $0.id == "osm:100" }?.floors, [-2])

        XCTAssertNotEqual(model.selectedLevel, 2)
        model.focus(on: store)
        XCTAssertEqual(model.selectedLevel, 2)
        XCTAssertEqual(model.currentLevel?.label, "5")
        model.cameraChanged(center: middle, distance: 5_000)
    }

    /// A directory row waits for its place's floor to load, for up to 15 seconds. A floor picked by
    /// hand meanwhile is the newer wish: the row's no longer replaces it when the map gets there.
    func testAFloorPickedByHandOutranksAWaitingDirectoryRow() async throws {
        let middle = CLLocationCoordinate2D(latitude: 10.0045, longitude: 10.0045)
        let ring = [(-1.0, -1.0), (-1.0, 1.0), (1.0, 1.0), (1.0, -1.0), (-1.0, -1.0)]
            .map { #"{"lat":\#(middle.latitude + $0.0 * 0.001),"lon":\#(middle.longitude + $0.1 * 0.001)}"# }.joined(separator: ",")
        var elements = [#"{"type":"way","id":1,"tags":{"shop":"mall","building":"yes","name":"Harbour Mall"},"geometry":[\#(ring)]}"#]
        for level in 0...4 {
            for copy in 0..<2 {
                elements.append(#"{"type":"node","id":\#(100 + level * 10 + copy),"lat":\#(middle.latitude),"lon":\#(middle.longitude + Double(level * 2 + copy) * 0.00005),"tags":{"shop":"gift","name":"Shop \#(level)\#(copy)","level":"\#(level)"}}"#)
            }
        }
        let body = #"{"elements":[\#(elements.joined(separator: ","))]}"#
        for picksByHand in [false, true] {
            StubURLProtocol.reset()
            StubURLProtocol.respond = { _ in body }
            let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
            model.cameraChanged(center: middle, distance: 300)
            var deadline = Date().addingTimeInterval(8)
            while model.levels.count < 5, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(model.levels.count, 5)
            let others = model.levels.map(\.value).filter { $0 != model.selectedLevel }
            let rows = try XCTUnwrap(others.first), byHand = try XCTUnwrap(others.dropFirst().first)
            // Past the 150 m in which a place counts as the mall's: the camera landing on it is what brings its floor.
            let kiosk = IndoorPOI(id: "kiosk", name: "Kiosk", category: .shop, level: rows,
                                  coordinate: .init(latitude: middle.latitude + 0.0026, longitude: middle.longitude))
            model.focus(on: kiosk)
            XCTAssertNotEqual(model.selectedLevel, rows, "waits for the map to get there")
            if picksByHand { model.pickedLevel = byHand }
            model.cameraChanged(center: kiosk.coordinate, distance: 300)
            deadline = Date().addingTimeInterval(picksByHand ? 1 : 8)
            while model.selectedLevel != rows, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
            XCTAssertEqual(model.selectedLevel, picksByHand ? byHand : rows)
            model.cameraChanged(center: middle, distance: 5_000)
        }
    }
}
