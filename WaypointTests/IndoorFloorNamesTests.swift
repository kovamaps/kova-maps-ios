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
}
