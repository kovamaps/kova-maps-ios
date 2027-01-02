import CoreLocation
import MapboxMaps
import XCTest
@testable import Waypoint

/// What the review of #247 left: #248, #249, #250 and #251.
@MainActor
final class IndoorFollowUpFixTests: XCTestCase {
    private var cacheFolder: URL!

    override func setUp() {
        super.setUp()
        cacheFolder = FileManager.default.temporaryDirectory.appendingPathComponent("IndoorFollowUp-\(UUID().uuidString)")
        IndoorMapService.cacheDirectoryOverride = cacheFolder
        IndoorMapService.usesManifest = false
    }

    override func tearDown() {
        IndoorMapService.cacheDirectoryOverride = nil
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: cacheFolder)
        super.tearDown()
    }

    private func text(_ feature: Feature, _ key: String) -> String? { (feature.properties?[key] ?? nil)?.string }

    // MARK: #248

    /// A mall's plan from the published cells, as the map picks and draws it. By its outline.
    private func plan(ofMall id: Int64, at place: (Double, Double)) throws -> IndoorPlanLayers.Content {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("IndoorCells")
        let center = CLLocationCoordinate2D(latitude: place.0, longitude: place.1)
        let features = try IndoorMapService.cells(around: center, within: 900).flatMap { cell -> [IndoorFeature] in
            guard let data = try? Data(contentsOf: root.appendingPathComponent("indoor_\(cell.row)_\(cell.column).json")) else { return [] }
            return try JSONDecoder().decode(OverpassIndoorResponse.self, from: data).features
        }
        let hood = IndoorViewModel.makeNeighbourhood(from: features, revision: 1)
        let venue = try XCTUnwrap(hood.venues.first { $0.footprint.id == id }, "\(id)")
        let ring = venue.footprint.coordinates
        return IndoorPlanLayers.content(
            features: [venue.footprint] + venue.contents, pois: [], isAirport: false, isDark: false,
            context: hood.planContext.filter { IndoorViewModel.isInside(ring, $0) },
            buildings: hood.buildings.filter { $0.subtype == "mall" && !$0.isSite && IndoorViewModel.isInside(ring, $0) },
            key: "k", prefix: "p")
    }

    private func standsOnAFloor(_ id: Int64, _ place: (Double, Double)) throws -> Bool {
        let content = try plan(ofMall: id, at: place)
        let outline = try XCTUnwrap(content.shapes.first { $0.identifier == .string("\(id)") }, "\(id)")
        let isFloor = text(outline, "fill") == IndoorPlanPalette.light.footprint
        XCTAssertEqual(content.venue.compactMap { text($0, "role") }, isFloor ? ["mask", "slab"] : [], "\(id): the dim goes with the floor")
        return isFloor
    }

    func testAnEnclosedMallKeepsItsFloor() throws {
        for (name, id, place) in [
            ("Redi", 1449865954, (60.18692, 24.97931)), ("Danbury Fair", 30731810, (41.37949, -73.48049)),
            ("Square One", 680646318, (43.59299, -79.64402)), ("Clackamas Town Center", 32206457, (45.43560, -122.57351)),
            ("Governor's Square", 518565737, (30.43660, -84.25375)), ("Mall of the Emirates", 175115425, (25.11754, 55.20039)),
            ("Melbourne Central", 109230466, (-37.81094, 144.96330)), ("SM Megamall", 789037700, (14.58390, 121.05618)),
            // Mapped store by store, and still under 10% of a property that is mostly parking: their stores open onto walkways.
            ("Woodland Hills Mall", 1968624800, (36.06411, -95.88160)), ("Yorktown Center", 221421618, (41.84026, -88.00726))
        ] as [(String, Int64, (Double, Double))] {
            XCTAssertTrue(try standsOnAFloor(id, place), name)
        }
    }

    func testAnOpenAirCenterStillStandsOnItsStreets() throws {
        for (name, id, place) in [
            ("Easton Town Center", 605356422, (40.05375, -82.91320)), ("Outlets at Castle Rock", 222966242, (39.41466, -104.87487)),
            ("Tanger Kansas City", 468387848, (39.12670, -94.82561)), ("Short Pump Town Center", 225757882, (37.65603, -77.61959)),
            ("Mizner Park", 919029300, (26.35464, -80.08599)), ("Mizner Park", 919029301, (26.35458, -80.08459)),
            ("Whalers Village", 647961171, (20.92145, -156.69465)), ("Ala Moana Center", 218572753, (21.29138, -157.84366)),
            ("Liverpool One", 1060162567, (53.40379, -2.98667)), ("Coal Drops Yard", 500008118, (51.53555, -0.12647))
        ] as [(String, Int64, (Double, Double))] {
            XCTAssertFalse(try standsOnAFloor(id, place), name)
        }
    }

    // MARK: #249

    func testSisterStoresStayTwo() {
        for (a, b) in [
            ("Ann Taylor", "Ann Taylor LOFT"), ("Polo Ralph Lauren", "Polo Ralph Lauren Children"), ("Pottery Barn", "Pottery Barn Teen"),
            ("Saks Fifth Avenue", "Saks Fifth Avenue OFF 5TH"), ("Polo Ralph Lauren", "Polo Ralph Lauren Children's Store"),
            ("Pottery Barn", "Pottery Barn Kids"), ("Williams Sonoma", "Williams Sonoma Home"), ("Brooks Brothers", "Brooks Brothers Outlet"),
            ("American Eagle", "American Eagle Aerie"), ("Calvin Klein", "Calvin Klein Underwear"), ("Abercrombie & Fitch", "Abercrombie & Fitch Girls")
        ] {
            XCTAssertFalse(IndoorViewModel.isLooselySame(a, b), "\(a) / \(b)")
            XCTAssertFalse(IndoorViewModel.isLooselySame(b, a), "\(b) / \(a)")
        }
        // The same store under a longer name still shows once.
        for (a, b) in [("Lucky Brand", "Lucky Brand Jeans"), ("Ann Taylor", "Ann Taylor Store"), ("Pottery Barn Teen", "Pottery Barn Teen Shop")] {
            XCTAssertTrue(IndoorViewModel.isLooselySame(a, b), "\(a) / \(b)")
        }
    }

    // MARK: #250

    private func unit(_ id: Int64, west: Double, name: String? = nil, levels: [Double] = [0]) -> IndoorFeature {
        let ring = [(40.0, west), (40.0, west + 0.0002), (40.0002, west + 0.0002), (40.0002, west), (40.0, west)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        return IndoorFeature(id: id, kind: .shop, name: name, levels: levels, coordinates: ring, isArea: true)
    }

    private func listing(_ id: String, _ name: String, _ latitude: Double, _ longitude: Double, mapped: Int64?) -> IndoorPOI {
        var poi = IndoorPOI(id: "apple:\(id)", name: name, category: .shop, level: 0,
                            coordinate: CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
        poi.mappedID = mapped.map { "osm:\($0)" }
        return poi
    }

    private func opened(_ unit: Int64, _ features: [IndoorFeature], _ pois: [IndoorPOI]) -> String? {
        let content = IndoorPlanLayers.content(features: features, pois: pois, isAirport: false, isDark: false, key: "k", prefix: "p")
        return content.shapes.first { $0.identifier == .string("\(unit)") }.flatMap { IndoorPlanLayers.unitPlace(in: $0.properties ?? [:], level: 0) }
    }

    /// The listing's pin is 15 m out of the store's outline, on the walkway or on the store next door.
    func testAMatchedStoresOutlineOpensItWhereverItsPinIs() throws {
        let store = unit(1, west: -73, name: "Hallmark"), nextDoor = unit(2, west: -72.9998)
        let outside = listing("a", "Pam's Hallmark Shoppe", 39.99986, -72.9999, mapped: 1)
        XCTAssertEqual(opened(1, [store], [outside]), "apple:a")
        XCTAssertNil(opened(1, [store], [listing("a", "Pam's Hallmark Shoppe", 39.99986, -72.9999, mapped: nil)]), "no match, no link")
        let onNeighbor = listing("a", "Hallmark", 40.0001, -72.9997, mapped: 1)
        XCTAssertEqual(opened(1, [store, nextDoor], [onNeighbor]), "apple:a")
        XCTAssertNil(opened(2, [store, nextDoor], [onNeighbor]), "the store next door isn't it")
        let gap = listing("b", "Gap", 40.00012, -72.9997, mapped: nil)
        XCTAssertEqual(opened(2, [store, nextDoor], [onNeighbor, gap]), "apple:b")

        // Its label stands in the outline; the place itself, and so its card and directions, keep Apple's spot.
        let content = IndoorPlanLayers.content(features: [store], pois: [outside], isAirport: false, isDark: false, key: "k", prefix: "p")
        guard case .point(let label) = try XCTUnwrap(content.places.first).geometry else { return XCTFail("no label") }
        XCTAssertTrue(IndoorViewModel.contains(store.coordinates, label.coordinates))
    }

    /// The department store's pin is 28 m out of its outline and its café's is inside: the outline is still the store's (#255).
    func testACounterDoesntTakeItsStoresOutline() {
        func anchor(_ name: String, _ kind: IndoorFeature.Kind, _ subtype: String?) -> IndoorFeature {
            IndoorFeature(id: 1, kind: kind, name: name, levels: [0], coordinates: unit(1, west: -73).coordinates, isArea: true, subtype: subtype)
        }
        func inside(_ name: String, _ category: IndoorPOI.Category) -> IndoorPOI {
            IndoorPOI(id: "apple:in", name: name, category: category, level: 0, coordinate: .init(latitude: 40.0001, longitude: -72.9999))
        }
        func outline(of store: IndoorFeature, with other: IndoorPOI) -> String? {
            opened(1, [store], [listing("own", store.name ?? "", 40.00045, -72.9999, mapped: 1), other])
        }
        XCTAssertEqual(outline(of: anchor("Anchor", .shop, "department_store"), with: inside("Corner Cafe", .food)), "apple:own")
        XCTAssertEqual(outline(of: anchor("Macy's", .room, nil), with: inside("Starbucks", .food)), "apple:own", "mapped as a bare room")
        XCTAssertEqual(outline(of: anchor("Macy's", .shop, "department_store"), with: inside("Lancôme", .shop)), "apple:own")
        XCTAssertEqual(outline(of: anchor("Target", .shop, "department_store"), with: inside("CVS Pharmacy", .shop)), "apple:own")
        XCTAssertEqual(outline(of: anchor("Macy's", .shop, "department_store"), with: inside("Primark", .shop)), "apple:in", "a store that replaced it")
        XCTAssertEqual(outline(of: anchor("Express", .shop, "clothes"), with: inside("Corner Cafe", .food)), "apple:in", "no room for a counter")
    }

    /// Easton's Express moved across the street, and Louis Vuitton is in the unit still mapped as Express.
    func testAStoreThatMovedLeavesItsOldUnitToTheNewOne() {
        let old = unit(1, west: -73, name: "Express")
        let moved = listing("express", "Express", 40.00045, -72.9999, mapped: 1), vuitton = listing("lv", "Louis Vuitton", 40.0001, -72.9999, mapped: nil)
        XCTAssertEqual(opened(1, [old], [moved, vuitton]), "apple:lv", "28 m off")
        XCTAssertEqual(opened(1, [old], [moved]), "apple:express", "nobody else is in it")
        XCTAssertEqual(opened(1, [old], [listing("express", "Express", 39.99986, -72.9999, mapped: 1), vuitton]), "apple:express", "15 m off")
    }

    func testOfTwoListingsOfOneStoreTheNearerIsItsOutlines() {
        let store = unit(1, west: -73, name: "Hudson"), nextDoor = unit(2, west: -72.9998)
        let inside = listing("near", "Hudson", 40.0001, -72.9999, mapped: 1), other = listing("far", "Hudson", 40.0001, -72.9997, mapped: 1)
        for pois in [[inside, other], [other, inside]] {
            XCTAssertEqual(opened(1, [store, nextDoor], pois), "apple:near")
            XCTAssertEqual(opened(2, [store, nextDoor], pois), "apple:far", "the other branch keeps the unit it stands in")
        }
    }

    /// A store mapped as a point in a bare unit: the unit opened it before Apple's listing took its place, and still does.
    func testAStoreMappedAsAPointKeepsItsUnit() {
        let room = unit(1, west: -73)
        let point = IndoorFeature(id: 7, kind: .shop, name: "Hallmark", levels: [0],
                                  coordinates: [CLLocationCoordinate2D(latitude: 40.0001, longitude: -72.9999)], isArea: false)
        XCTAssertEqual(opened(1, [room, point], [listing("a", "Hallmark", 39.99986, -72.9999, mapped: 7)]), "apple:a")
        let other = unit(2, west: -72.9998)
        XCTAssertEqual(opened(2, [room, other, point], [listing("a", "Hallmark", 40.0001, -72.9997, mapped: 7)]), "apple:a", "its own pin is in a unit")
    }

    /// From the search answer to the tap, in Royal Plaza: Apple's Paik's Noodle, pinned outside the unit.
    func testALooselyMatchedStoreOpensFromItsOutline() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        var cell = "", middle = CLLocationCoordinate2D()
        let folder = root.appendingPathComponent("IndoorCells")
        for url in try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
            guard let data = try? Data(contentsOf: url), data.range(of: Data("Hong Kong Banjeom".utf8)) != nil,
                  let noodle = try JSONDecoder().decode(OverpassIndoorResponse.self, from: data).features.first(where: { $0.name?.contains("Banjeom") == true }) else { continue }
            (cell, middle) = (String(decoding: data, as: UTF8.self), noodle.centroid)
        }
        let model = try await model(cell, at: middle) { $0.contains { $0.name.contains("Banjeom") } }
        let store = try XCTUnwrap(model.features.first { $0.name?.contains("Banjeom") == true && $0.isArea })
        // A spot in the plaza about 15 m out of its walls.
        let center = store.centroid, plaza = try XCTUnwrap(model.features.first { $0.kind == .footprint }).coordinates
        let pin = try XCTUnwrap(stride(from: -35.0, through: 35, by: 1).flatMap { north in
            stride(from: -35.0, through: 35, by: 1).map { east in
                CLLocationCoordinate2D(latitude: center.latitude + north / 111_320, longitude: center.longitude + east / 92_000)
            }
        }.first {
            !IndoorViewModel.contains(store.coordinates, $0) && IndoorViewModel.contains(plaza, $0)
                && (14...16).contains(IndoorViewModel.boundaryDistance(store.coordinates, to: $0)) && IndoorViewModel.metres(from: $0, to: center) < 35
        })
        model.show(applePlaces: [IndoorPOI(id: "apple:noodle", name: "Paik's Noodle", category: .food, level: nil, coordinate: pin)])
        XCTAssertEqual(model.pois.filter { $0.name.contains("Paik") }.map(\.id), ["apple:noodle"])
        let shape = try XCTUnwrap(model.planContent(isDark: false).shapes.first { $0.identifier == .string("\(store.id)") })
        XCTAssertEqual(IndoorPlanLayers.unitPlace(in: shape.properties ?? [:], level: store.levels.first), "apple:noodle")
        model.cameraChanged(center: middle, distance: 5_000)
    }

    // MARK: #251

    private func model(_ cell: String, at middle: CLLocationCoordinate2D, until ready: ([IndoorPOI]) -> Bool) async throws -> IndoorViewModel {
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in cell }
        try? FileManager.default.removeItem(at: cacheFolder)   // each mall here is at the same place
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        model.cameraChanged(center: middle, distance: 300)
        let deadline = Date().addingTimeInterval(8)
        while !ready(model.pois), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        return model
    }

    /// A mall in Ohio with three floors mapped 0, 1 and 2. `settled`: two stores whose addresses say how those are numbered.
    /// `evidence`: what is listed beside them instead. `base`: the mall's southwest corner.
    private func listed(_ places: [(id: String, name: String, stated: Int)], mapped: [(name: String, level: Int)], settled: Bool,
                        evidence: [(id: String, name: String, stated: Int, north: Double)]? = nil, offset: Double? = nil,
                        base: (latitude: Double, longitude: Double) = (40, -83), spacing: Double = 0) async throws -> [String: IndoorPOI] {
        func node(_ id: Int, _ name: String, _ level: Int, _ latitude: Double) -> String {
            #"{"type":"node","id":\#(id),"lat":\#(base.latitude + latitude - 40),"lon":\#(base.longitude + 0.001),"tags":{"amenity":"cafe","name":"\#(name)","level":"\#(level)"}}"#
        }
        let ring = [(40.0, -83.0), (40.0, -82.998), (40.002, -82.998), (40.002, -83.0), (40.0, -83.0)]
            .map { #"{"lat":\#(base.latitude + $0.0 - 40),"lon":\#(base.longitude + $0.1 + 83)}"# }.joined(separator: ",")
        let nodes = [node(11, "Alpha", 0, 40.0002), node(12, "Bravo", 1, 40.0018), node(13, "Charlie", 2, 40.0004)]
            + mapped.enumerated().map { node(20 + $0.offset, $0.element.name, $0.element.level, 40.0010 + Double($0.offset) * spacing) }
        let cell = #"{"version":0.6,"generator":"Scripts/fetch_indoor_venues.py","landside":true,"elements":[{"type":"way","id":1,"tags":{"shop":"mall","building":"retail","name":"Test Mall"},"geometry":[\#(ring)]},\#(nodes.joined(separator: ","))]}"#
        let middle = CLLocationCoordinate2D(latitude: base.latitude + 0.001, longitude: base.longitude + 0.001)
        let model = try await model(cell, at: middle) { $0.contains { $0.name == "Alpha" } }
        func apple(_ id: String, _ name: String, _ stated: Int, _ latitude: Double) -> IndoorPOI {
            IndoorPOI(id: "apple:\(id)", name: name, category: .food, level: nil,
                      coordinate: CLLocationCoordinate2D(latitude: base.latitude + latitude - 40, longitude: base.longitude + 0.001), statedFloor: stated)
        }
        let evidence = evidence?.map { apple($0.id, $0.name, $0.stated, 40 + $0.north) }
            ?? (settled ? [apple("alpha", "Alpha", 1, 40.0002), apple("bravo", "Bravo", 2, 40.0018)] : [])
        model.show(applePlaces: evidence + places.map { apple($0.id, $0.name, $0.stated, 40.00105) })
        XCTAssertEqual(model.statedFloorOffset, settled ? offset ?? -1 : nil)
        let pois = Dictionary(model.pois.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        model.cameraChanged(center: middle, distance: 5_000)
        return pois
    }

    /// Two branches, one over the other, and only the lower one mapped.
    func testAnExactNameOnAnotherFloorIsAnotherBranch() async throws {
        let found = try await listed([("one", "Starbucks", 1), ("two", "Starbucks", 2)], mapped: [("Starbucks", 0)], settled: true)
        XCTAssertEqual(found["apple:one"]?.floors, [0])
        XCTAssertEqual(found["apple:one"]?.mappedID, "osm:20")
        XCTAssertEqual(found["apple:two"]?.floors, [1], "its own address's floor")
        XCTAssertNil(found["apple:two"]?.mappedID)
        XCTAssertNil(found["osm:20"], "the mapped one still shows once")
    }

    /// The nearest mapped branch isn't the one on the listing's floor.
    func testAListingTakesTheBranchOnItsOwnFloor() async throws {
        let found = try await listed([("two", "Starbucks", 2)], mapped: [("Starbucks", 0), ("Starbucks", 1)], settled: true)
        XCTAssertEqual(found["apple:two"]?.mappedID, "osm:21")
        XCTAssertNotNil(found["osm:20"])
    }

    /// Level 2 is 1 on this map, for certain: a store of nearly the same name on 2 is a floor above it.
    func testALooseNameMustBeOnTheSameFloorWhereThatIsKnown() async throws {
        let wrong = try await listed([("blue", "Blue Lantern Coffee", 2)], mapped: [("Blue Lantern", 2)], settled: true)
        XCTAssertNil(wrong["apple:blue"]?.mappedID)
        XCTAssertEqual(wrong["apple:blue"]?.floors, [1])
        XCTAssertNotNil(wrong["osm:20"])
        let right = try await listed([("blue", "Blue Lantern Coffee", 2)], mapped: [("Blue Lantern", 1)], settled: true)
        XCTAssertEqual(right["apple:blue"]?.mappedID, "osm:20")
    }

    /// With nothing to say how the floors are numbered, a floor either way of counting is accepted, and no other.
    func testAFloorsToleranceStaysWhereTheNumberingIsUnknown() async throws {
        for name in ["Blue Lantern", "Blue Lantern Coffee"] {
            for level in [1, 2] {
                let found = try await listed([("blue", name, 2)], mapped: [("Blue Lantern", level)], settled: false)
                XCTAssertEqual(found["apple:blue"]?.mappedID, "osm:20", "\(name) on \(level)")
            }
            let far = try await listed([("blue", name, 3)], mapped: [("Blue Lantern", 0)], settled: false)
            XCTAssertNil(far["apple:blue"]?.mappedID, name)
        }
    }

    // MARK: #253

    /// Siam Paragon's floor 2 is signed 1F, and its 1 is the mezzanine. Apple's Zara on the "1st Floor" is the one mapped on 2.
    func testAFloorsSignWithALetterIsItsNumber() async throws {
        let cell = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("IndoorCells/indoor_2291_16755.json"), encoding: .utf8)
        let middle = CLLocationCoordinate2D(latitude: 13.74656, longitude: 100.53471)
        let model = try await model(cell, at: middle) { $0.contains { $0.name == "Zara" } }
        let mapped = try XCTUnwrap(model.pois.first { $0.name == "Zara" })
        XCTAssertEqual(mapped.floors, [2])
        let stated = StatedFloor.floor(in: "991 Rama I Rd, 1st Floor, Bangkok", groundIsOne: VenueFloorSigns.groundIsOne(at: middle))
        XCTAssertEqual(stated, 1)
        model.show(applePlaces: [IndoorPOI(id: "apple:zara", name: "Zara", category: .shop, level: nil, coordinate: mapped.coordinate, statedFloor: stated)])
        let zaras = model.pois.filter { $0.name == "Zara" }
        XCTAssertEqual(zaras.map(\.id), ["apple:zara"], "one entry")
        XCTAssertEqual(zaras.first?.floors, [2])
        model.cameraChanged(center: middle, distance: 5_000)
    }

    /// A mall in Germany, where 0 is usually the ground floor, with nothing that says this one counts so.
    func testTheCountrysDefaultAloneDoesntSplitAStore() async throws {
        for name in ["Blue Lantern", "Blue Lantern Coffee"] {
            let found = try await listed([("blue", name, 2)], mapped: [("Blue Lantern", 1)], settled: false, base: (51, 10))
            XCTAssertEqual(found["apple:blue"]?.mappedID, "osm:20", name)
            XCTAssertNil(found["osm:20"], name)
        }
        // Of two branches it is the one the country's way of counting gives, though the other is nearer.
        let found = try await listed([("blue", "Blue Lantern", 2)], mapped: [("Blue Lantern", 1), ("Blue Lantern", 2)], settled: false,
                                     base: (51, 10), spacing: 0.0002)
        XCTAssertEqual(found["apple:blue"]?.mappedID, "osm:21")
    }

    /// Two chains each have a branch on 1 and on 2, pinned by the one on 2. They don't say that Level 2 is 2: the store
    /// mapped once, on 1, would be taken for another.
    func testANameMappedOnBothFloorsDoesntVote() async throws {
        let mapped = [("Solo", 1), ("Delta Cafe", 1), ("Delta Cafe", 2), ("Echo Cafe", 1), ("Echo Cafe", 2)]
        let evidence = [("delta", "Delta Cafe", 2, 0.00124), ("echo", "Echo Cafe", 2, 0.00144)]
        let found = try await listed([("solo", "Solo", 2)], mapped: mapped, settled: false, evidence: evidence, spacing: 0.0001)
        XCTAssertEqual(found["apple:solo"]?.mappedID, "osm:20")
        XCTAssertNil(found["osm:20"])

        // A name mapped on one floor still votes, and outnumbers nothing by itself.
        func poi(_ id: String, _ name: String, _ level: Double?, stated: Int? = nil) -> IndoorPOI {
            IndoorPOI(id: id, name: name, category: .food, level: level, coordinate: .init(latitude: 40, longitude: -83), statedFloor: stated)
        }
        let one = poi("osm:1", "Hilltop Coffee House", 2), other = poi("osm:2", "Hilltop Coffee", 1), plain = poi("osm:3", "Plain", 2)
        let pairs: [(IndoorPOI, IndoorPOI?)] = [(poi("a", "Hilltop Coffee House Cafe", nil, stated: 2), one), (poi("b", "Plain", nil, stated: 2), plain)]
        XCTAssertEqual(IndoorViewModel.calibratedOffset(pairs, mapped: IndoorViewModel.twinsByName([one, plain])), 0)
        XCTAssertNil(IndoorViewModel.calibratedOffset(pairs, mapped: IndoorViewModel.twinsByName([one, other, plain])), "a loose name too")
    }

    /// Level 1 is 0 on this map, for certain, and there is a floor below it: "Lower Level" is that one.
    func testALowerLevelStoreIsTheOneBelowGround() async throws {
        let found = try await listed([("low", "Starbucks", -1)], mapped: [("Starbucks", -1)], settled: true)
        XCTAssertEqual(found["apple:low"]?.mappedID, "osm:20")
        XCTAssertNil(found["osm:20"])
        let both = try await listed([("one", "Starbucks", 1), ("low", "Starbucks", -1)], mapped: [("Starbucks", 0), ("Starbucks", -1)], settled: true)
        XCTAssertEqual(both["apple:one"]?.mappedID, "osm:20")
        XCTAssertEqual(both["apple:low"]?.mappedID, "osm:21")
        let unmapped = try await listed([("low", "Starbucks", -1)], mapped: [("Foxtrot", -1)], settled: true)
        XCTAssertEqual(unmapped["apple:low"]?.floors, [-1])
        // With no floor below the ground it is the ground floor, and says how the floors are counted.
        let ground = try await listed([("low", "Starbucks", -1)], mapped: [("Starbucks", 0)], settled: true,
                                      evidence: [("bravo", "Bravo", 2, 0.0018)])
        XCTAssertEqual(ground["apple:low"]?.mappedID, "osm:20")
    }
}
