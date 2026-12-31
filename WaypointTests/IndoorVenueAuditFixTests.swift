import CoreLocation
import XCTest
@testable import Waypoint

/// The fixes from the indoor venue audit (docs/indoor-audit.md): floors read from the tags as
/// mappers write them, malls as venues, private and duplicate places, guessed floors, search.
final class IndoorVenueAuditFixTests: XCTestCase {
    private func decode(_ json: String) throws -> [IndoorFeature] {
        try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features
    }

    private let square = """
    [{"lat":40.0,"lon":-73.0},{"lat":40.0,"lon":-72.999},{"lat":40.001,"lon":-72.999},{"lat":40.001,"lon":-73.0},{"lat":40.0,"lon":-73.0}]
    """

    private func sparseMall(_ tenants: String) throws -> [IndoorFeature] {
        try decode("""
        {"generator":"Scripts/fetch_indoor_venues.py","elements":[
          {"type":"way","id":1,"tags":{"shop":"mall","name":"Mall"},"geometry":\(square)},
          {"type":"node","id":2,"lat":40.0003,"lon":-72.9995,"tags":{"shop":"electronics","name":"Apple Store","level":"1"}},
          \(tenants)
        ]}
        """)
    }

    func testAMallWithNoBuildingTagIsItsPropertyLine() throws {
        func outline(_ tags: String) throws -> IndoorFeature? {
            try decode("""
            {"elements":[{"type":"way","id":1,"tags":{\(tags)},"geometry":\(square)}]}
            """).first
        }
        XCTAssertEqual(try outline(#""shop":"mall","name":"Oakbrook Center""#)?.isSite, true)
        XCTAssertEqual(try outline(#""shop":"mall","building":"retail""#)?.isSite, false)
        XCTAssertEqual(try outline(#""aeroway":"terminal""#)?.isSite, false)
        let relation = try decode("""
        {"elements":[{"type":"relation","id":7,"tags":{"type":"multipolygon","shop":"mall"},"members":[{"type":"way","role":"outer","geometry":\(square)}]}]}
        """).first
        XCTAssertEqual(relation?.isSite, true, "Woodfield's outer ring")
    }

    /// Arkaden lost 13 of its 29 shops when their outlines became background shapes alone (#184).
    func testANamedIndoorShopWithNoFloorStaysInTheDirectory() throws {
        // Enough floored shops for an ordinary plan: a sparse mall lists only its floored anchors.
        let floored = (10..<30).map {
            #"{"type":"node","id":\#($0),"lat":40.0005,"lon":-72.9995,"tags":{"shop":"gift","name":"Shop \#($0)","level":"2"}}"#
        }.joined(separator: ",")
        let mapped = try sparseMall("""
        {"type":"way","id":3,"tags":{"shop":"clothes","indoor":"room","name":"Mango"},"geometry":\(square)},
        {"type":"way","id":4,"tags":{"shop":"department_store","name":"Plain outline"},"geometry":\(square)},
        {"type":"way","id":5,"tags":{"indoor":"room"},"geometry":\(square)},
        \(floored)
        """)
        // Twice, as overlapping cells hand it over.
        let hood = IndoorViewModel.makeNeighbourhood(from: mapped + mapped, revision: 1)
        let shop = try XCTUnwrap(hood.features.first { $0.id == 3 })
        XCTAssertEqual(shop.name, "Mango")
        XCTAssertFalse(shop.isPlanContext)
        XCTAssertTrue(shop.levels.isEmpty)
        let venue = try XCTUnwrap(hood.venues.first)
        XCTAssertEqual(IndoorViewModel.floorValues(in: venue.contents), [1, 2], "it adds no floor")
        let places = IndoorViewModel.mappedPlaces(in: venue.contents, isAirport: false, isMall: true)
        XCTAssertFalse(places.contains { $0.name == "Plain outline" })
        XCTAssertNil(try XCTUnwrap(places.first { $0.name == "Mango" }).level)
        // Every outline is still drawn, once, as a nameless background.
        XCTAssertEqual(hood.planContext.map(\.id), [3, 4, 5])
        XCTAssertTrue(hood.planContext.allSatisfy { $0.name == nil && $0.isPlanContext })
        XCTAssertFalse(hood.features.contains { [4, 5].contains($0.id) })
    }

    func testArkadensDirectoryKeepsItsShopsWithNoFloor() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let mapped = try ["9617_1994", "9617_1995"].flatMap { cell in
            try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(
                contentsOf: root.appendingPathComponent("IndoorCells/indoor_\(cell).json"))).features
        }
        let hood = IndoorViewModel.makeNeighbourhood(from: mapped, revision: 1)
        let arkaden = try XCTUnwrap(hood.venues.first { $0.footprint.id == 83_732_856 })
        let places = IndoorViewModel.mappedPlaces(in: arkaden.contents, isAirport: false, isMall: true)
        XCTAssertEqual(places.count, 29)
        XCTAssertTrue(Set(places.map(\.name)).isSuperset(of: ["Mango", "Tommy Hilfiger", "Peak Performance"]))
    }

    func testRidgedaleDepartmentStoreSuppliesOnlyUpperFloorEvidence() throws {
        let mapped = try sparseMall("""
        {"type":"node","id":3,"lat":40.0005,"lon":-72.9995,"tags":{"shop":"department_store","name":"JCPenney","level":"1-2"}}
        """)
        let plan = try XCTUnwrap(IndoorViewModel.venueOutlines(in: mapped).first)
        XCTAssertEqual(IndoorViewModel.floorValues(in: plan.contents), [1, 2])
        XCTAssertNil(IndoorViewModel.sparseMallAnchors(in: mapped.filter { $0.id == 3 }))
    }

    @MainActor func testBartonCreekFoodFloorSurvivesOverlappingRawCell() throws {
        let published = try sparseMall("""
        {"type":"node","id":3,"lat":40.0005,"lon":-72.9995,"tags":{"amenity":"fast_food","name":"Chick-fil-A","level":"2"}},
        {"type":"node","id":4,"lat":40.0006,"lon":-72.9995,"tags":{"amenity":"restaurant","name":"California Pizza Kitchen","level":"2"}}
        """)
        let raw = published.map { var copy = $0; copy.fromVenueCell = false; return copy }
        for cells in [raw + published, published + raw] {
            let hood = IndoorViewModel.makeNeighbourhood(from: cells, revision: 1)
            let plan = try XCTUnwrap(hood.venues.first)
            let floors = IndoorViewModel.floorValues(in: plan.contents)
            XCTAssertEqual(floors, [1, 2])
            XCTAssertEqual(plan.contents.count, 3)
            XCTAssertTrue(IndoorFloorButton.canShow(levels: floors.map(IndoorLevel.init(value:)), selected: 1))
        }
    }

    // MARK: Floors

    func testCommaListsInsideSemicolonListsAreFloorsNotDecimals() {
        // O'Hare lifts: "0,1;0;1" made a phantom floor 0.1, "-1,1" a floor B1.1.
        XCTAssertEqual(IndoorMapParsing.levels(from: "0,1;0;1"), [0, 1])
        XCTAssertEqual(IndoorMapParsing.levels(from: "1;-1;-1,1"), [-1, 1])
        XCTAssertEqual(IndoorMapParsing.levels(from: "0,5;1"), [0.5, 1], "a half floor stays a half floor")
        XCTAssertEqual(IndoorMapParsing.levels(from: "0,1,2"), [0, 1, 2])
    }

    func testRangesWrittenHighToLowAreRead() {
        // O'Hare's stairs under the terminal: "-1--2".
        XCTAssertEqual(IndoorMapParsing.levels(from: "-1--2"), [-2, -1])
        XCTAssertEqual(IndoorMapParsing.levels(from: "3-1"), [1, 2, 3])
        XCTAssertEqual(IndoorMapParsing.levels(from: "-3--2"), [-3, -2])
    }

    func testTheFloorButtonListsOnlyFloorsSomethingIsOn() {
        let at = CLLocationCoordinate2D(latitude: 41.98, longitude: -87.90)
        func feature(_ id: Int64, _ kind: IndoorFeature.Kind, _ levels: [Double], subtype: String? = nil) -> IndoorFeature {
            IndoorFeature(id: id, kind: kind, name: nil, levels: levels, coordinates: [at], isArea: false, subtype: subtype)
        }
        let plan = [
            feature(1, .shop, [1]), feature(2, .amenity, [2]), feature(3, .gate, [1]),
            feature(4, .stairs, [1, 2, 3]),                               // the stairs reach a floor nothing is on
            feature(5, .amenity, [0, 1, 2, 3, 4, 5], subtype: "elevator"),
            feature(6, .room, Array(stride(from: -1.0, through: 11, by: 1))),   // a shaft, "-1-11"
        ]
        XCTAssertEqual(IndoorViewModel.floorValues(in: plan), [1, 2])
        XCTAssertEqual(IndoorViewModel.floorValues(in: [feature(4, .stairs, [1, 2])]), [1, 2],
                       "with nothing else on any floor, the stairs' floors are all there is")
        XCTAssertEqual(IndoorViewModel.floorValues(in: [feature(7, .shop, [0, 1, 2, 3])]), [0, 1, 2, 3],
                       "a four-storey department store is on each of its floors")
    }

    @MainActor
    func testTheDefaultFloorIsOneTheButtonLists() {
        let at = CLLocationCoordinate2D(latitude: 41.98, longitude: -87.90)
        // Stairs crowd floor 3, where nothing else is.
        let stairs = (0..<6).map { IndoorFeature(id: Int64(10 + $0), kind: .stairs, name: nil, levels: [3], coordinates: [at, at], isArea: false) }
        let shop = IndoorFeature(id: 1, kind: .shop, name: "Shop", levels: [1], coordinates: [at], isArea: false)
        XCTAssertEqual(IndoorViewModel.defaultLevel(in: stairs + [shop]), 1)
        // A car park mapped space by space, under the shops.
        let spaces = (0..<9).map { IndoorFeature(id: Int64(30 + $0), kind: .amenity, name: nil, levels: [-3], coordinates: [at, at, at, at], isArea: true, subtype: "parking_space") }
        XCTAssertEqual(IndoorViewModel.defaultLevel(in: spaces + [shop]), 1)
    }

    /// Where a mall has a little more mapped upstairs, it still opens on the street floor, as Apple's do.
    @MainActor
    func testAMallOpensOnItsStreetFloor() {
        let at = CLLocationCoordinate2D(latitude: 43.59, longitude: -79.64)
        func shops(_ count: Int, on level: Double) -> [IndoorFeature] {
            (0..<count).map { IndoorFeature(id: Int64(1_000 * (level + 5)) + Int64($0), kind: .shop, name: "Shop", levels: [level], coordinates: [at], isArea: false) }
        }
        func opens(_ features: [IndoorFeature], isMall: Bool = true) -> Double? { IndoorViewModel.openingLevel(in: features, isMall: isMall) }
        let upstairs = shops(8, on: 0) + shops(12, on: 1) + shops(3, on: 2)
        XCTAssertEqual(opens(upstairs), 0)
        XCTAssertEqual(opens(upstairs, isMall: false), 1, "a station's main hall can be upstairs")
        XCTAssertEqual(opens(shops(8, on: 1) + shops(12, on: 2)), 1, "with no floor 0, the lowest above it")
        XCTAssertEqual(opens(shops(2, on: 0) + shops(12, on: 1)), 1, "a street floor with next to nothing on it")
        XCTAssertEqual(opens(shops(12, on: -1) + shops(8, on: 0)), -1, "a mall that is mostly underground")
        XCTAssertNil(opens([]))
        XCTAssertEqual(IndoorViewModel.openingLevel(in: shops(12, on: -1) + shops(8, on: 0), isMall: true, isHall: true), 0,
                       "a courthouse's jury rooms are in its basement, its door isn't")
        XCTAssertEqual(IndoorViewModel.openingLevel(in: shops(12, on: -1) + shops(6, on: 0), isMall: true, isHall: true), -1)
        XCTAssertEqual(IndoorViewModel.openingLevel(in: shops(2, on: 0) + shops(12, on: 3), isMall: true, isHall: true), 0, "a hall never opens upstairs")
        XCTAssertEqual(IndoorViewModel.openingLevel(in: shops(2, on: 1) + shops(12, on: 3), isMall: true, isHall: true), 3, "no floor 0 to go by")
        let box = IndoorFeature(id: 900, kind: .amenity, name: "Little Free Library", levels: [0],
                                coordinates: [CLLocationCoordinate2D(latitude: 32.63, longitude: -97.07)], isArea: false, subtype: "public_bookcase")
        XCTAssertEqual(IndoorViewModel.openingLevel(in: [box] + shops(12, on: 1), isMall: true, isHall: true), 1, "a book box is no room")
        XCTAssertEqual(IndoorViewModel.openingLevel(in: [box] + shops(1, on: 0) + shops(12, on: 1), isMall: true, isHall: true), 0)
    }

    /// The Tarrant County College building with SE06's study rooms has a book box on floor 0 and its rooms upstairs.
    @MainActor
    func testTarrantsStudyRoomsOpenOnTheirOwnFloor() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let cell = try String(contentsOf: root.appendingPathComponent("IndoorCells/indoor_5439_-16179.json"), encoding: .utf8)
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in cell }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let middle = CLLocationCoordinate2D(latitude: 32.63887, longitude: -97.07049)
        model.cameraChanged(center: middle, distance: 150)
        let deadline = Date().addingTimeInterval(8)
        while model.selectedLevel == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(model.pois.contains { $0.name.hasPrefix("SE06.2303A") })
        XCTAssertEqual(model.selectedLevel, 1)
        model.cameraChanged(center: middle, distance: 5_000)
    }

    /// Bowling Green's Psychology Building has most of its rooms mapped on the top floor (#229).
    @MainActor
    func testThePsychologyBuildingOpensOnItsGroundFloor() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let cell = try String(contentsOf: root.appendingPathComponent("IndoorCells/indoor_6896_-13940.json"), encoding: .utf8)
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in cell }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let middle = CLLocationCoordinate2D(latitude: 41.3805, longitude: -83.6398)
        model.cameraChanged(center: middle, distance: 300)
        let deadline = Date().addingTimeInterval(8)
        while model.selectedLevel == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.levels.map(\.value), [0, 1, 2, 3])
        XCTAssertEqual(model.selectedLevel, 0)
        model.cameraChanged(center: middle, distance: 5_000)
    }

    // MARK: Malls

    func testAMallOutlineIsAVenueOutline() throws {
        let features = try decode("""
        {"elements":[
          {"type":"way","id":1,"tags":{"shop":"mall","name":"Roosevelt Field"},"geometry":\(square)},
          {"type":"node","id":2,"lat":40.0005,"lon":-72.9995,"tags":{"shop":"mall","name":"A mall as a point","level":"0"}},
          {"type":"relation","id":3,"tags":{"shop":"mall","name":"Mall relation","type":"multipolygon"},
           "members":[{"role":"outer","geometry":\(square)}]}
        ]}
        """)
        XCTAssertEqual(features.map(\.id), [1, 300], "a mall drawn as a point is neither a store nor an outline")
        XCTAssertEqual(features.map(\.kind), [.footprint, .footprint])
        XCTAssertEqual(features.map(\.subtype), ["mall", "mall"])
        XCTAssertEqual(features.first?.name, "Roosevelt Field")
    }

    @MainActor
    func testAMallWithItsStoresMappedIsAVenueWithFloors() throws {
        let stores = (0..<9).map { index in
            """
            {"type":"node","id":\(100 + index),"lat":\(40.0002 + Double(index) * 0.00007),"lon":-72.9995,
             "tags":{"shop":"clothes","name":"Store \(index)","level":"\(index % 2)"}}
            """
        }.joined(separator: ",")
        let features = try decode("""
        {"elements":[{"type":"way","id":1,"tags":{"shop":"mall","name":"Roosevelt Field"},"geometry":\(square)},\(stores)]}
        """)
        let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: features, around: CLLocationCoordinate2D(latitude: 40.0005, longitude: -72.9995), radius: 220))
        XCTAssertEqual(venue.footprint.subtype, "mall")
        XCTAssertEqual(IndoorViewModel.floorValues(in: venue.contents), [0, 1])
        XCTAssertTrue(IndoorViewModel.airportGateRows(in: features).isEmpty)
        XCTAssertTrue(IndoorViewModel.groundPlaces(in: features).isEmpty, "a mall isn't a terminal: no ground places")
    }

    @MainActor
    func testAStationKeepsItsPlaceUnderAMallWithoutTenants() throws {
        // Atlantic Terminal: the listed centre is in a courtyard of the subway station's outline
        // ("Atlantic Avenue–Barclays Center"; inner rings aren't cut out) and inside the mall's
        // outline, which holds stairs, lifts, two food stands and the subway's and LIRR's station
        // nodes (not tenants). Fulton Center: Westfield WTC's relation repeats the station's outline.
        for (file, latitude, longitude, name) in [
            ("indoor_6780_-12330", 40.6843, -73.9772, "Atlantic Terminal"),
            ("indoor_6785_-12335", 40.7104, -74.0089, "Fulton Center"),
        ] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: file, withExtension: "json"))
            let features = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features
            let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: features, around: .init(latitude: latitude, longitude: longitude),
                                                                  radius: 220), name)
            XCTAssertEqual(venue.footprint.subtype, "station", name)
        }
    }

    func testAMallMappedAsARelationCountsItsFloorsFromItsStores() {
        // A relation outline is given level 0; International Plaza's stores are on 1 and 2, as its
        // signs are, so Apple's "Level 2" is floor 2, not 1.
        let at = CLLocationCoordinate2D(latitude: 27.964, longitude: -82.52)
        let outline = IndoorFeature(id: 100, kind: .footprint, name: "International Plaza", levels: [0],
                                    coordinates: [at, at, at, at], isArea: true, subtype: "mall")
        let stores = [1.0, 2].map { IndoorFeature(id: Int64($0), kind: .shop, name: "S", levels: [$0], coordinates: [at], isArea: false) }
        let levels = IndoorViewModel.floorValues(in: [outline] + stores)
        XCTAssertEqual(levels, [1, 2])
        XCTAssertEqual(StatedFloor.level(forStatedFloor: 2, venueLevels: levels), 2)
        XCTAssertEqual(IndoorViewModel.floorValues(in: [outline]), [], "an outline alone has no floors")
    }

    func testAVenuesOwnPlacesSettleHowItNumbersItsFloors() {
        // O'Hare: a floor 0 is mapped, yet places whose address says "Level 1" are on level 1.
        XCTAssertEqual(StatedFloor.calibratedOffset([(1, [1]), (1, [1]), (2, [2])]), 0)
        XCTAssertEqual(StatedFloor.calibratedOffset([(2, [1]), (1, [0])]), -1)
        XCTAssertNil(StatedFloor.calibratedOffset([(2, [2])]), "one place doesn't settle it")
        XCTAssertNil(StatedFloor.calibratedOffset([(2, [2]), (2, [1])]), "a tie doesn't")
        XCTAssertNil(StatedFloor.calibratedOffset([(1, [1]), (1, [1]), (1, [1]), (1, [0]), (1, [0])]), "three to two isn't clear")
        XCTAssertNil(StatedFloor.calibratedOffset([(2, [1, 2]), (2, [1, 2])]), "a store on both floors says nothing")
        XCTAssertEqual(StatedFloor.level(forStatedFloor: 1, venueLevels: [-1, 0, 1, 2], offset: 0), 1)
        XCTAssertEqual(StatedFloor.level(forStatedFloor: 1, venueLevels: [-1, 0, 1, 2]), 0, "without evidence, the old rule")
    }

    // MARK: Places

    @MainActor
    func testAHallsLabsAndOfficesAreNotShops() {
        let ring = IndoorViewModel.square(around: CLLocationCoordinate2D(latitude: 40.6096, longitude: -75.3766), halfSide: 5)
        let names = ["Dry Lab L150", "Office L138", "SE04.1501 Classroom", "SE04.1500E-X Rejuvenation Space", "Bookstore", "SE04 Stairwell", "Roberson Theater Stage", "Theater and Drama"]
        let rooms = names.enumerated().map { IndoorFeature(id: Int64($0.offset + 1), kind: .room, name: $0.element, levels: [0], coordinates: ring, isArea: true) }
        let hall = IndoorViewModel.mappedPlaces(in: rooms, isAirport: false, isMall: true, isHall: true)
        XCTAssertEqual(hall.map(\.category), [.service, .service, .service, .service, .shop, .service, .service, .service])
        XCTAssertTrue(hall.allSatisfy(\.isProminent), "they keep their labels")
        XCTAssertEqual(hall.map(IndoorPOIStyle.symbol(for:)),
                       ["flask.fill", "briefcase.fill", "graduationcap.fill", "door.left.hand.closed", "book.fill", "stairs", "theatermasks.fill", "theatermasks.fill"])
        let mall = IndoorViewModel.mappedPlaces(in: rooms, isAirport: false, isMall: true)
        XCTAssertEqual(mall.map(\.category), Array(repeating: .shop, count: names.count), "in a mall a room is a store")
    }

    @MainActor
    func testAHallsRoomKindsAreNotShops() {
        let ring = IndoorViewModel.square(around: CLLocationCoordinate2D(latitude: 34.0455, longitude: -118.5648), halfSide: 5)
        let kinds = [("Athenian Vases", "gallery"), ("Vestibule", "entrance"), ("Museum Store", "shop"), ("Sweet Kiosk", nil), ("Colton Recital Hall", nil)]
        let rooms = kinds.enumerated().map {
            IndoorFeature(id: Int64($0.offset + 1), kind: .room, name: $0.element.0, levels: [0], coordinates: ring, isArea: true, subtype: $0.element.1)
        }
        let hall = IndoorViewModel.mappedPlaces(in: rooms, isAirport: false, isMall: true, isHall: true)
        XCTAssertEqual(hall.map(\.category), [.service, .service, .shop, .shop, .service])
        XCTAssertTrue(hall.allSatisfy(\.isProminent), "they keep their labels")
        XCTAssertEqual(hall.prefix(2).map(IndoorPOIStyle.symbol(for:)), ["photo.artframe", "door.left.hand.closed"])
        XCTAssertEqual(IndoorViewModel.mappedPlaces(in: rooms, isAirport: false, isMall: true).map(\.category), Array(repeating: .shop, count: 5))
    }

    /// Bare named rooms of a building whose tags say university, library, church or museum are rooms (#233).
    @MainActor
    func testAPublicBuildingsBareRoomsAreRooms() {
        let ring = IndoorViewModel.square(around: CLLocationCoordinate2D(latitude: 42.7888, longitude: -96.9233), halfSide: 5)
        let kinds = [("Printmaking", nil), ("Scene Shop", nil), ("Coat Check Desk", nil), ("Teaching Kitchen", nil), ("Cafe Noliz", "yes"),
                     ("Bookstore", "retail"), ("Campus Store", nil), ("Restroom", nil), ("Nook", "shop")]
        let rooms = kinds.enumerated().map {
            IndoorFeature(id: Int64($0.offset + 1), kind: .room, name: $0.element.0, levels: [0], coordinates: ring, isArea: true, subtype: $0.element.1)
        }
        let places = IndoorViewModel.mappedPlaces(in: rooms, isAirport: false, isMall: true, isHall: true, isPublicBuilding: true)
        XCTAssertEqual(places.map(\.category), [.service, .service, .service, .service, .food, .shop, .shop, .restroom, .shop])
        XCTAssertTrue(places.filter { $0.category == .service }.allSatisfy(\.isProminent), "they keep their labels")
        let resort = IndoorViewModel.mappedPlaces(in: rooms, isAirport: false, isMall: true, isHall: true)
        XCTAssertEqual(resort.first?.category, .shop, "a casino's bare room may be a store")
    }

    func testPublicBuildingsByTheirTags() {
        for tags in [["building": "university"], ["building": "yes", "amenity": "place_of_worship"], ["building": "public", "amenity": "library"],
                     ["building": "civic", "amenity": "conference_centre"]] {
            XCTAssertTrue(IndoorMapParsing.isPublicBuilding(tags), "\(tags)")
        }
        for tags in [["building": "hotel"], ["building": "yes", "amenity": "casino"], ["building": "retail"], ["building": "yes", "leisure": "stadium"]] {
            XCTAssertFalse(IndoorMapParsing.isPublicBuilding(tags), "\(tags)")
        }
        XCTAssertTrue(KnownVenue.publicBuildings.isSubset(of: KnownVenue.hallNames))
    }

    /// The Shedd Aquarium's exhibits are open areas (`indoor=area`), and had no labels.
    @MainActor
    func testAHallsNamedOpenAreasAreRooms() {
        let ring = IndoorViewModel.square(around: CLLocationCoordinate2D(latitude: 41.8676, longitude: -87.6141), halfSide: 5)
        let names = ["Caribbean Reef", "Gift Store", "Phelps Auditorium", "North Lobby", "12", "SE05 Stairwell", "Exit Lane", "Ramp"]
        let areas = names.enumerated().map { IndoorFeature(id: Int64($0.offset + 1), kind: .area, name: $0.element, levels: [0], coordinates: ring, isArea: true) }
        let hall = IndoorViewModel.mappedPlaces(in: areas, isAirport: false, isMall: true, isHall: true)
        XCTAssertEqual(hall.map(\.name), ["Caribbean Reef", "Gift Store", "Phelps Auditorium", "North Lobby"], "a passage is nowhere to go")
        XCTAssertEqual(hall.map(\.category), [.service, .shop, .service, .service])
        XCTAssertTrue(IndoorViewModel.mappedPlaces(in: areas, isAirport: false, isMall: true).isEmpty, "a mall's areas are its halls")
    }

    /// The Washington convention center's meeting rooms, a college's classrooms and a hotel's rooms had no labels.
    @MainActor
    func testAHallsNumberedRoomsAreLabeled() {
        let ring = IndoorViewModel.square(around: CLLocationCoordinate2D(latitude: 33.7955, longitude: -117.7655), halfSide: 5)
        let names = ["207", "2117A", "150A", "3", "12b", "203/204", "Room 221"]
        let rooms = names.enumerated().map { IndoorFeature(id: Int64($0.offset + 1), kind: .room, name: $0.element, levels: [0], coordinates: ring, isArea: true) }
        let hall = IndoorViewModel.mappedPlaces(in: rooms, isAirport: false, isMall: true, isHall: true)
        XCTAssertEqual(hall.map(\.name), ["207", "2117A", "150A", "203/204", "Room 221"])
        XCTAssertEqual(Set(hall.map(\.category)), [.service], "none of them is a shop")
        XCTAssertEqual(IndoorViewModel.mappedPlaces(in: rooms, isAirport: false, isMall: true).map(\.name), ["Room 221"], "a mall's 207 is a unit")
    }

    /// Santiago Canyon College's science building has numbered classrooms and no named room, so it had no plan at all.
    @MainActor
    func testAHallOfNumberedRoomsHasAPlan() {
        let center = CLLocationCoordinate2D(latitude: 33.7955, longitude: -117.7655)
        func plan(_ name: String) -> Int {
            let outline = IndoorFeature(id: 1, kind: .footprint, name: name, levels: [], coordinates: IndoorViewModel.square(around: center, halfSide: 50), isArea: true, subtype: "mall")
            let rooms = (0..<10).map { IndoorFeature(id: Int64($0 + 2), kind: .room, name: "\(100 + $0)", levels: [0], coordinates: IndoorViewModel.square(around: center, halfSide: 5), isArea: true) }
            return IndoorViewModel.venueOutlines(in: [outline] + rooms).count
        }
        XCTAssertEqual(plan("Santiago Canyon College Science"), 1)
        XCTAssertEqual(plan("Some Shopping Center"), 0, "unit numbers don't make a mall")
    }

    /// San Jose's convention center numbers its open areas, and the numbers showed as labels.
    @MainActor
    func testAHallsOpenAreaNumbersArentLabels() {
        let ring = IndoorViewModel.square(around: CLLocationCoordinate2D(latitude: 37.329, longitude: -121.889), halfSide: 5)
        func places(_ kind: IndoorFeature.Kind, _ names: [String], refs: Bool = true) -> [String] {
            let shapes = names.enumerated().map { IndoorFeature(id: Int64($0.offset + 1), kind: kind, name: $0.element, levels: [0], coordinates: ring, isArea: true, nameIsRef: refs) }
            return IndoorViewModel.mappedPlaces(in: shapes, isAirport: false, isMall: true, isHall: true).map(\.name)
        }
        XCTAssertEqual(places(.area, ["1.1.04", "1.2.01", "LL22.6", "B-12", "3"]), [])
        XCTAssertEqual(places(.area, ["Hall 2", "Lobby 1.1", "TV", "O2", "35MM", "12"], refs: false), ["Hall 2", "Lobby 1.1", "TV", "O2", "35MM"], "a name is a name")
        XCTAssertEqual(places(.area, ["1.375", "2.202", "208"]), ["1.375", "2.202", "208"], "UT Dallas and Santiago Canyon number these as they do rooms")
        XCTAssertEqual(places(.room, ["LL22.6", "SE05.1706"]), ["LL22.6", "SE05.1706"], "a numbered room keeps its label")
    }

    /// Gateway's IMET Center showed "Fab Lab;Industrial Design Fab Lab", and a mall showed its unit "203;204".
    @MainActor
    func testTwoNamesOfOnePlaceReadAsTwo() throws {
        XCTAssertEqual(IndoorMapParsing.placeName(for: ["name": "Fab Lab;Industrial Design Fab Lab"]), "Fab Lab / Industrial Design Fab Lab")
        XCTAssertEqual(IndoorMapParsing.placeName(for: ["name": "Thrifty; Dollar;Thrifty"]), "Thrifty / Dollar")
        XCTAssertEqual(IndoorMapParsing.placeName(for: ["ref": "203;204"]), "203/204")
        XCTAssertEqual(IndoorMapParsing.placeName(for: ["name": "Aerie"]), "Aerie")
        XCTAssertFalse(IndoorViewModel.isTenantName("203/204"))
        let area = #"{"elements":[{"type":"way","id":1,"tags":{"indoor":"area","level":"1","ref":"2.202"},"geometry":[{"lat":0,"lon":0},{"lat":0,"lon":0.001},{"lat":0.001,"lon":0.001},{"lat":0,"lon":0}]}]}"#
        let parsed = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(area.utf8)).features
        XCTAssertEqual(parsed.map(\.nameIsRef), [true])
    }

    @MainActor
    func testAMallsNamedRoomsAreItsTenants() {
        let ring = IndoorViewModel.square(around: CLLocationCoordinate2D(latitude: 25.957, longitude: -80.143), halfSide: 20)
        func room(_ id: Int64, _ name: String, kind: IndoorFeature.Kind = .room) -> IndoorFeature {
            IndoorFeature(id: id, kind: kind, name: name, levels: [1], coordinates: ring, isArea: true)
        }
        let rooms = [room(1, "Bloomingdales"), room(2, "3"), room(3, "Food Court", kind: .area), room(4, "Restroom")]
        let inMall = IndoorViewModel.mappedPlaces(in: rooms, isAirport: false, isMall: true)
        XCTAssertEqual(inMall.map(\.name), ["Bloomingdales", "Restroom"], "an anchor mapped as a bare room; not a unit number or a hall")
        XCTAssertEqual(inMall.map(\.category), [.shop, .restroom], "a room named for what it is keeps that kind")
        XCTAssertEqual(inMall.first?.floors, [1])
        XCTAssertEqual(inMall.map(\.categoryIsGuess), [true, false],
                       "a bare room's shop is a guess: an Apple twin's \"Restaurant\" wins over it")
        let more = [room(5, "Gate 3"), room(6, "Toilets"), room(7, "Information Desk"), room(8, "Cheesecake Factory")]
        XCTAssertEqual(IndoorViewModel.mappedPlaces(in: more, isAirport: false, isMall: true).map(\.category),
                       [.other, .restroom, .info, .shop], "a mall's Gate 3 is an entrance: not a gate, not a shop")
        XCTAssertFalse(IndoorViewModel.isMallTenant(room(11, "Gate 3")))
        XCTAssertEqual(IndoorViewModel.tenantCategory(named: "Toiletries Plus"), .shop)
        XCTAssertFalse(IndoorViewModel.isMallTenant(room(9, "Restroom")), "a restroom doesn't make an outline a mall")
        XCTAssertTrue(IndoorViewModel.isMallTenant(room(10, "Cheesecake Factory")))
        XCTAssertTrue(IndoorViewModel.mappedPlaces(in: rooms, isAirport: true).isEmpty,
                      "at an airport a named room is a vestibule or a meeting room")
    }

    func testPrivatePlacesAreNotInTheVenue() throws {
        let features = try decode("""
        {"elements":[
          {"type":"node","id":1,"lat":40.0,"lon":-73.0,"tags":{"amenity":"cafe","level":"64","access":"private","name":"Well& by Durst (1WTC)"}},
          {"type":"way","id":2,"tags":{"shop":"clothes","level":"1","access":"no","name":"Staff store"},"geometry":\(square)},
          {"type":"node","id":3,"lat":40.0,"lon":-73.0,"tags":{"amenity":"toilets","level":"0","access":"customers"}},
          {"type":"way","id":4,"tags":{"indoor":"room","level":"1","access":"private","amenity":"office"},"geometry":\(square)}
        ]}
        """)
        XCTAssertEqual(features.map(\.id), [3, 4], "a private room still has walls to draw; a private café isn't a place")
    }

    func testOnePlaceMappedTwiceIsListedOnce() {
        let at = CLLocationCoordinate2D(latitude: 32.9, longitude: -97.04)
        let near = CLLocationCoordinate2D(latitude: 32.90003, longitude: -97.04)   // ~3 m
        let far = CLLocationCoordinate2D(latitude: 32.9003, longitude: -97.04)     // ~33 m
        func poi(_ id: String, _ name: String, _ at: CLLocationCoordinate2D, _ level: Double = 1) -> IndoorPOI {
            IndoorPOI(id: id, name: name, category: .food, level: level, coordinate: at)
        }
        let places = [poi("a", "Texas Rodeo Bar", at), poi("b", "Texas Rodeo Bar", near), poi("c", "Texas Rodeo Bar", far),
                      poi("d", "Texas Rodeo Bar", near, 2)]
        XCTAssertEqual(IndoorViewModel.deduplicated(places).map(\.id), ["a", "c", "d"],
                       "the twin 3 m away goes; a branch 33 m away, or upstairs, stays")
    }

    func testAnOfficeInTheTowerAboveIsNotInTheMall() {
        let at = CLLocationCoordinate2D(latitude: 40.7114, longitude: -74.0112)
        var office = IndoorPOI(id: "apple:o", name: "An office", category: .service, level: nil, coordinate: at)
        office.statedFloor = 28
        XCTAssertTrue(IndoorViewModel.isAboveVenue(office, venueLevels: [-2, -1, 0, 3]))
        var store = office
        store.statedFloor = 2
        XCTAssertFalse(IndoorViewModel.isAboveVenue(store, venueLevels: [-2, -1, 0, 3]))
        XCTAssertFalse(IndoorViewModel.isAboveVenue(office, venueLevels: [0]), "a one-floor venue says nothing about a tower")
        var street = office
        street.statedFloor = 1
        XCTAssertFalse(IndoorViewModel.isAboveVenue(street, venueLevels: [-2, -1]), "platforms underground say nothing about upstairs")
    }

    // MARK: Search

    func testDirectorySearchFindsByKindAndGateSign() {
        let at = CLLocationCoordinate2D(latitude: 40.64, longitude: -73.78)
        let cafe = IndoorPOI(id: "1", name: "Blue Bottle", category: .food, level: 1, coordinate: at, hint: "MKPOICategoryCafe")
        let gate = IndoorPOI(id: "2", name: "B22", category: .gate, level: 1, coordinate: at)
        let toilets = IndoorPOI(id: "3", name: "Restroom", category: .restroom, level: 1, coordinate: at, hint: "toilets")
        XCTAssertTrue(cafe.matches(query: "blue"))
        XCTAssertTrue(cafe.matches(query: "coffee"))
        XCTAssertTrue(cafe.matches(query: ""))
        XCTAssertTrue(gate.matches(query: "gate b22"))
        XCTAssertTrue(gate.matches(query: "B22"))
        XCTAssertFalse(gate.matches(query: "gate b23"))
        XCTAssertTrue(toilets.matches(query: "bathroom"))
        XCTAssertFalse(cafe.matches(query: "bathroom"))
    }

    // MARK: Reports

    func testAPlaceReportSaysWhatWasShownAndNothingAboutThePerson() {
        var place = IndoorPOI(id: "apple:store|1|2", name: "A store", category: .shop, level: -1,
                              coordinate: CLLocationCoordinate2D(latitude: 40.711412345, longitude: -74.011234567))
        place.floorIsGuess = true
        let report = IndoorPlaceReport.report(issue: .wrongFloor, venue: "Westfield World Trade Center", place: place,
                                              floorLabel: nil, diagnostics: nil)
        XCTAssertEqual(report.kind, .mapData)
        XCTAssertNil(report.contact)
        XCTAssertEqual(report.message, """
        [indoor] Wrong floor · Westfield World Trade Center
        place: A store
        category: shop
        floor shown: none (guessed)
        source: apple:store|1|2
        at: 40.71141,-74.01123
        """)
        XCTAssertEqual(IndoorPlaceReport.message(issue: .missing, venue: "JFK", place: nil, floorLabel: nil, missingName: " Shake Shack "),
                       "[indoor] Missing place · JFK\nmissing: Shake Shack")
        XCTAssertEqual(IndoorPlaceReport.message(issue: .missing, venue: "JFK", place: nil, floorLabel: nil, missingName: "A\nplace: B"),
                       "[indoor] Missing place · JFK\nmissing: A place: B", "a pasted line break can't forge a field")
        XCTAssertLessThanOrEqual(report.message.count, FeedbackDraft.maxMessageLength)
        let point = IndoorPOI(id: "osm:-123", name: "PIQ", category: .shop, level: 2,
                              coordinate: CLLocationCoordinate2D(latitude: 40.7535, longitude: -74.0013))
        XCTAssertTrue(IndoorPlaceReport.message(issue: .closed, venue: "Hudson Yards", place: point, floorLabel: "Level 2")
            .contains("source: osm:-123 (Overture store point)"))
    }

    // MARK: Apple's places

    func testAFullAnswerIsSearchedAgainInQuarters() {
        let point = (coordinate: CLLocationCoordinate2D(latitude: 40.7114, longitude: -74.0112), radius: 140.0)
        XCTAssertTrue(AppleIndoorPlacesService.refinedCentres(for: point, answered: 20).isEmpty)
        let quarters = AppleIndoorPlacesService.refinedCentres(for: point, answered: 50)
        XCTAssertEqual(quarters.count, 4)
        XCTAssertTrue(quarters.allSatisfy { $0.radius == 105 })
        // Together the quarters reach every edge of the circle they replace.
        for bearing in stride(from: 0.0, to: 360, by: 45) {
            let edge = CLLocationCoordinate2D(
                latitude: point.coordinate.latitude + 139 * cos(bearing * .pi / 180) / 111_320,
                longitude: point.coordinate.longitude + 139 * sin(bearing * .pi / 180) / (111_320 * cos(point.coordinate.latitude * .pi / 180)))
            XCTAssertTrue(quarters.contains {
                CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)
                    .distance(from: CLLocation(latitude: edge.latitude, longitude: edge.longitude)) <= $0.radius
            }, "bearing \(bearing)")
        }
        XCTAssertTrue(AppleIndoorPlacesService.refinedCentres(for: (point.coordinate, 50), answered: 50).isEmpty,
                      "a circle already small isn't split again")
    }
}
