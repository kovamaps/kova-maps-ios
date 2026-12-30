import CoreLocation
import XCTest
@testable import Waypoint

final class IndoorMapTests: XCTestCase {
    func testRawCellKeepsValidNeighboursAndSkipsBrokenGeometry() throws {
        let json = """
        {"elements":[
          {"type":"way","id":1,"tags":{"indoor":"wall"},"geometry":[{"lat":1,"lon":2},null,{"lat":3,"lon":4}]},
          {"type":"node","id":2,"tags":{"aeroway":"gate"},"lat":91,"lon":0},
          {"type":"relation","id":9223372036854775807,"tags":{"shop":"mall"},
            "members":[{"geometry":[{"lat":0,"lon":0},{"lat":1,"lon":1},{"lat":1,"lon":0},{"lat":0,"lon":0}]}]},
          {"type":"node","id":4,"tags":{"shop":"books","level":"1"},"lat":1,"lon":2}
        ]}
        """
        let response = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.features.map(\.id), [4])
        XCTAssertThrowsError(try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(#"{"elements":[null]}"#.utf8)))
    }

    func testMostlyBrokenAnswerIsRefused() throws {
        func answer(good: Int, broken: Int) -> Data {
            let elements = (0..<good).map { #"{"type":"node","id":\#($0),"lat":1,"lon":2,"tags":{"shop":"books","level":"1"}}"# }
                + Array(repeating: "null", count: broken)
            return Data("{\"elements\":[\(elements.joined(separator: ","))]}".utf8)
        }
        XCTAssertThrowsError(try JSONDecoder().decode(OverpassIndoorResponse.self, from: answer(good: 1, broken: 9)))
        XCTAssertThrowsError(try JSONDecoder().decode(OverpassIndoorResponse.self, from: answer(good: 74, broken: 26)))
        XCTAssertEqual(try JSONDecoder().decode(OverpassIndoorResponse.self, from: answer(good: 75, broken: 25)).features.count, 75)
        XCTAssertEqual(try JSONDecoder().decode(OverpassIndoorResponse.self, from: answer(good: 0, broken: 0)).features.count, 0,
                       "an empty answer is still an answer")
    }

    func testRelationWithABrokenMemberKeepsItsOtherOutlines() throws {
        let ring = #"[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]"#
        let json = """
        {"elements":[{"type":"relation","id":7,"tags":{"shop":"mall","name":"Mall"},"members":[
          {"type":"way","role":"outer","geometry":\(ring)},
          {"type":"way","role":"outer","geometry":[{"lat":5,"lon":5},null]},
          {"type":"node","role":"entrance"}]}]}
        """
        let data = Data(json.utf8)
        let response = try JSONDecoder().decode(OverpassIndoorResponse.self, from: data)
        XCTAssertEqual(response.features.count, 1)
        XCTAssertEqual(response.features.first?.coordinates.count, 4)
        XCTAssertEqual(OverpassIndoorResponse.conditions(in: data), [.damaged])
        let whole = Data(json.replacingOccurrences(of: #"[{"lat":5,"lon":5},null]"#, with: ring).utf8)
        XCTAssertEqual(OverpassIndoorResponse.conditions(in: whole), [.intact], "a node member isn't a lost outline")
    }

    func testRawCellAppliesWriterFiltersBeforeDrawing() throws {
        let json = """
        {"elements":[
          {"type":"node","id":1,"lat":1,"lon":2,"tags":{"amenity":"parking"}},
          {"type":"node","id":2,"lat":1,"lon":2,"tags":{"railway":"station"}},
          {"type":"node","id":3,"lat":1,"lon":2,"tags":{"amenity":"parking","parking":"multi-storey"}},
          {"type":"node","id":4,"lat":1,"lon":2,"tags":{"amenity":"taxi"}},
          {"type":"way","id":5,"tags":{"highway":"steps"},"geometry":[{"lat":1,"lon":2},{"lat":1,"lon":3}]}
        ]}
        """
        let response = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8))
        XCTAssertEqual(response.features.map(\.id), [3, 4])
    }

    func testLevelParsing() {
        XCTAssertEqual(IndoorMapParsing.levels(from: "1 - -2; 3"), [-2, -1, 0, 1, 3])
        XCTAssertEqual(IndoorMapParsing.levels(from: "1"), [1])
        XCTAssertEqual(IndoorMapParsing.levels(from: "-1"), [-1])
        XCTAssertEqual(IndoorMapParsing.levels(from: "0;1"), [0, 1])
        XCTAssertEqual(IndoorMapParsing.levels(from: "0,1,2"), [0, 1, 2])   // Saks at Brickell City Centre
        XCTAssertEqual(IndoorMapParsing.levels(from: "0,1"), [0, 1])
        XCTAssertEqual(IndoorMapParsing.levels(from: "0,5"), [0.5])         // still a half floor
        XCTAssertEqual(IndoorMapParsing.levels(from: "1-3"), [1, 2, 3])
        XCTAssertEqual(IndoorMapParsing.levels(from: "-1-1"), [-1, 0, 1])
        XCTAssertEqual(IndoorMapParsing.levels(from: "0.5"), [0.5])
        XCTAssertEqual(IndoorMapParsing.levels(from: nil), [])
        XCTAssertEqual(IndoorMapParsing.levels(from: "garbage"), [])
    }

    func testLevelLabels() {
        XCTAssertEqual(IndoorLevel(value: -2).label, "B2")
        XCTAssertEqual(IndoorLevel(value: 0).label, "0")
        XCTAssertEqual(IndoorLevel(value: 3).label, "3")
    }

    func testOverpassFeaturesAreBuiltAndFiltered() throws {
        let json = """
        {"elements":[
          {"type":"way","id":1,"tags":{"indoor":"room","level":"1","name":"Gate 4"},
           "geometry":[{"lat":40.1,"lon":-73.1},{"lat":40.1,"lon":-73.0},{"lat":40.2,"lon":-73.0},{"lat":40.1,"lon":-73.1}]},
          {"type":"way","id":2,"tags":{"indoor":"wall","level":"1;2"},
           "geometry":[{"lat":40.1,"lon":-73.1},{"lat":40.2,"lon":-73.1}]},
          {"type":"way","id":3,"tags":{"indoor":"room"},
           "geometry":[{"lat":40.1,"lon":-73.1},{"lat":40.1,"lon":-73.0}]},
          {"type":"way","id":4,"tags":{"shop":"clothes","level":"2","name":"Store"},
           "geometry":[{"lat":40.1,"lon":-73.1},{"lat":40.1,"lon":-73.0},{"lat":40.2,"lon":-73.0},{"lat":40.1,"lon":-73.1}]}
        ]}
        """
        let features = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features
        XCTAssertEqual(features.map(\.id), [1, 2, 4], "an open ring tagged as a room can't be filled, so it's dropped")
        XCTAssertEqual(features[0].kind, .room)
        XCTAssertTrue(features[0].isArea)
        XCTAssertEqual(features[1].kind, .wall)
        XCTAssertEqual(features[1].levels, [1, 2])
        XCTAssertFalse(features[1].isArea)
        XCTAssertEqual(features[2].kind, .shop)
        XCTAssertEqual(features[2].name, "Store")
    }

    func testFeatureWithoutALevelRemainsUnassigned() throws {
        let json = """
        {"elements":[{"type":"way","id":9,"tags":{"indoor":"corridor"},
          "geometry":[{"lat":1,"lon":1},{"lat":1,"lon":2},{"lat":2,"lon":2},{"lat":1,"lon":1}]}]}
        """
        let features = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features
        XCTAssertEqual(features.first?.levels, [])
    }
}

final class IndoorFootprintTests: XCTestCase {
    private typealias P = OverpassIndoorResponse.Point

    func testSplitOutlineIsStitchedIntoOneRing() {
        let a = P(lat: 0, lon: 0), b = P(lat: 0, lon: 1), c = P(lat: 1, lon: 1), d = P(lat: 1, lon: 0)
        // Second segment runs backwards, as relation members often do.
        let rings = OverpassIndoorResponse.stitch([[a, b, c], [a, d, c]])
        XCTAssertEqual(rings.count, 1)
        XCTAssertEqual(rings.first?.count, 5)
    }

    func testOpenOutlineIsDropped() {
        let rings = OverpassIndoorResponse.stitch([[P(lat: 0, lon: 0), P(lat: 0, lon: 1)]])
        XCTAssertTrue(rings.isEmpty)
    }

    func testTerminalRelationBecomesAFootprint() throws {
        let json = """
        {"elements":[{"type":"relation","id":7,"tags":{"type":"multipolygon","aeroway":"terminal","name":"Terminal 4"},
          "members":[{"type":"way","role":"outer","geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1}]},
                     {"type":"way","role":"outer","geometry":[{"lat":1,"lon":1},{"lat":1,"lon":0},{"lat":0,"lon":0}]}]}]}
        """
        let features = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features
        XCTAssertEqual(features.count, 1)
        XCTAssertEqual(features.first?.kind, .footprint)
        XCTAssertEqual(features.first?.name, "Terminal 4")
    }
}

@MainActor
final class IndoorAreaTests: XCTestCase {
    func testAreaOfRoughly100mSquare() {
        let lat = 40.7, lon = -74.0
        let dLat = 100 / 111_320.0, dLon = 100 / (111_320.0 * cos(lat * .pi / 180))
        let ring = [CLLocationCoordinate2D(latitude: lat, longitude: lon),
                    CLLocationCoordinate2D(latitude: lat, longitude: lon + dLon),
                    CLLocationCoordinate2D(latitude: lat + dLat, longitude: lon + dLon),
                    CLLocationCoordinate2D(latitude: lat + dLat, longitude: lon)]
        XCTAssertEqual(IndoorViewModel.area(of: ring), 10_000, accuracy: 50)
    }
}

final class IndoorVenueNameTests: XCTestCase {
    func testShortNames() {
        XCTAssertEqual(IndoorBrowseButton.shortName("World Trade Center Transportation Hub - Oculus"), "Oculus")
        XCTAssertEqual(IndoorBrowseButton.shortName("John F. Kennedy International Airport Terminal 4"), "Terminal 4")
        XCTAssertEqual(IndoorBrowseButton.shortName("Grand Central Terminal"), "Grand Central Terminal")
    }
}

@MainActor
final class IndoorVenueSelectionTests: XCTestCase {
    private func building(_ id: Int64, longitude: Double) -> [IndoorFeature] {
        let ring = [CLLocationCoordinate2D(latitude: 40, longitude: longitude),
                    CLLocationCoordinate2D(latitude: 40, longitude: longitude + 0.001),
                    CLLocationCoordinate2D(latitude: 40.001, longitude: longitude + 0.001),
                    CLLocationCoordinate2D(latitude: 40.001, longitude: longitude),
                    CLLocationCoordinate2D(latitude: 40, longitude: longitude)]
        return [IndoorFeature(id: id, kind: .footprint, name: "Building \(id)", levels: [], coordinates: ring, isArea: true)]
            + (1...8).map { offset in
                IndoorFeature(id: id + Int64(offset), kind: .shop, name: "Shop \(offset)", levels: [Double(id)],
                              coordinates: [.init(latitude: 40.0005, longitude: longitude + 0.0005)], isArea: false)
            }
    }

    func testNearbyBuildingsDoNotShareFloorsOrShops() throws {
        let first = building(10, longitude: -74), second = building(30, longitude: -73.998)
        let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: first + second,
            around: .init(latitude: 40.0005, longitude: -73.9995), radius: 600))
        XCTAssertEqual(venue.footprint.id, 10)
        XCTAssertEqual(Set(venue.contents.flatMap(\.levels)), [10])
        XCTAssertEqual(venue.contents.count, 8)
    }

    func testDefaultFloorUsesMappedPlacesWhenThereAreNoRoomPolygons() {
        let features = building(10, longitude: -74)
        XCTAssertEqual(IndoorViewModel.defaultLevel(in: features), 10)
    }

    func testCameraOutsideCoverageDoesNotEnterIndoorMode() {
        XCTAssertNil(IndoorViewModel.selectVenue(in: building(10, longitude: -74),
            around: .init(latitude: 40.01, longitude: -74), radius: 100))
    }

    func testDecimalCommaAndFractionalBasementsKeepTheirIdentity() {
        XCTAssertEqual(IndoorMapParsing.levels(from: "2,5;3"), [2.5, 3])
        XCTAssertEqual(IndoorLevel(value: -0.5).label, "B0.5")
        XCTAssertEqual(IndoorLevel(value: -0.6).label, "B0.6")
        XCTAssertEqual(IndoorMapParsing.levels(from: "nan;inf"), [])
    }

    func testRepeatOnAddsFloorsRatherThanReplacingThem() throws {
        let json = """
        {"elements":[{"type":"way","id":1,"tags":{"indoor":"wall","level":"1","repeat_on":"2;3"},
        "geometry":[{"lat":40,"lon":-74},{"lat":40.001,"lon":-74}]}]}
        """
        let feature = try XCTUnwrap(JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features.first)
        XCTAssertEqual(feature.levels, [1, 2, 3])
    }
}

@MainActor
final class BundledIndoorVenueTests: XCTestCase {
    func testTerminal4AndGrandCentralUseTheirOwnOutlines() throws {
        for (file, latitude, longitude, name) in [
            ("indoor_6774_-12298", 40.6442, -73.7826, "Terminal 4"),
            ("indoor_6792_-12330", 40.7527, -73.9772, "Grand Central Terminal"),
            ("indoor_6785_-12336", 40.7114, -74.0112, "World Trade Center Transportation Hub - Oculus")
        ] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: file, withExtension: "json"))
            let features = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features
            let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: features,
                around: .init(latitude: latitude, longitude: longitude), radius: 220), "Missing venue: \(name)")
            XCTAssertEqual(venue.footprint.name, name)
            XCTAssertTrue(venue.contents.allSatisfy { IndoorViewModel.isInside(venue.footprint.coordinates, $0) })
        }
    }

    /// The bounding-box check only skips work: every answer is what measuring each wall gives,
    /// above all just inside and just outside the 1.5 m allowance.
    func testInsideMatchesMeasuringEveryWall() throws {
        for file in ["indoor_6774_-12298", "indoor_6792_-12330", "indoor_6785_-12336"] {
            let url = try XCTUnwrap(Bundle.main.url(forResource: file, withExtension: "json"))
            let features = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features
            let rings = features.filter { $0.kind == .footprint && $0.coordinates.count >= 4 }.map(\.coordinates)
            let places = features.filter { $0.coordinates.count == 1 }.prefix(300).map(\.centroid)
            var onWallOnly = 0
            for ring in rings {
                let metre: Double = 1 / 111_000
                let east: Double = metre / cos(ring[0].latitude * .pi / 180)
                let edges = [ring.max { $0.latitude < $1.latitude }!, ring.min { $0.latitude < $1.latitude }!,
                             ring.max { $0.longitude < $1.longitude }!, ring.min { $0.longitude < $1.longitude }!]
                var beside: [CLLocationCoordinate2D] = []
                for corner in edges {
                    for away: Double in [0, 1, 1.4, 1.6, 2.1, 2.3, 5] {
                        let north = away * metre, side = away * east
                        beside.append(.init(latitude: corner.latitude + north, longitude: corner.longitude))
                        beside.append(.init(latitude: corner.latitude - north, longitude: corner.longitude))
                        beside.append(.init(latitude: corner.latitude, longitude: corner.longitude + side))
                        beside.append(.init(latitude: corner.latitude, longitude: corner.longitude - side))
                    }
                }
                for point in places + beside {
                    let place = IndoorFeature(id: 1, kind: .shop, name: nil, levels: [0], coordinates: [point], isArea: false)
                    let within = IndoorViewModel.contains(ring, point)
                    let onWall = IndoorViewModel.boundaryDistance(ring, to: point) < 1.5
                    if onWall && !within { onWallOnly += 1 }
                    XCTAssertEqual(IndoorViewModel.isInside(ring, place), within || onWall, "\(file) \(point)")
                }
            }
            XCTAssertGreaterThan(onWallOnly, 0, "No point tested the wall allowance in \(file)")
        }
    }
}

@MainActor
final class IndoorLabelTests: XCTestCase {
    func testLongTerminalGetsMoreThanOneSearch() {
        // ~850m × 170m, about the size of JFK Terminal 4.
        let ring = [(40.6430, -73.7860), (40.6430, -73.7760), (40.6445, -73.7760), (40.6445, -73.7860), (40.6430, -73.7860)]
            .map { CLLocationCoordinate2D(latitude: $0.0, longitude: $0.1) }
        let centres = AppleIndoorPlacesService.searchCentres(covering: ring, around: ring[0])
        XCTAssertGreaterThanOrEqual(centres.count, 5)
        XCTAssertLessThanOrEqual(centres.count, AppleIndoorPlacesService.maxRequests)
    }
}

final class NYCMallTests: XCTestCase {
    private func features(_ cell: String) throws -> [IndoorFeature] {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("IndoorCells/indoor_\(cell).json"))
        return try JSONDecoder().decode(OverpassIndoorResponse.self, from: data).features
    }

    @MainActor func testSparsePublishedMallFloors() throws {
        for (prefix, name, expected) in [
            ("6819_-12346", "Westfield Garden State Plaza", [0.0, 1]),
            ("4956_-15911", "The Galleria", [-1, 0, 1]),
            ("5641_-14061", "Lenox Square", [1, 3]),
            ("7007_-14673", "Woodfield Mall", [0, 1])
        ] {
            let all = try features(prefix)
            let plan = try XCTUnwrap(IndoorViewModel.venueOutlines(in: all).first { $0.footprint.name == name }, name)
            let values = IndoorViewModel.floorValues(in: plan.contents)
            XCTAssertEqual(values, expected, name)
            let initial = IndoorViewModel.openingLevel(in: plan.contents, isMall: true)
            XCTAssertEqual(initial, expected.first { $0 >= 0 }, name)
            XCTAssertTrue(IndoorFloorButton.canShow(levels: values.map(IndoorLevel.init(value:)), selected: initial))
        }
    }

    func testSparseMallRequiresIndependentNamedFloors() throws {
        let features = try features("5641_-14061")
        let anchors = try XCTUnwrap(IndoorViewModel.sparseMallAnchors(in: features))
        XCTAssertNil(IndoorViewModel.sparseMallAnchors(in: anchors.filter { $0.levels == [3] }))
        XCTAssertNil(IndoorViewModel.sparseMallAnchors(in: anchors.map { var f = $0; f.fromVenueCell = false; return f }))
        XCTAssertNil(IndoorViewModel.sparseMallAnchors(in: anchors.map { var f = $0; f.floorIsGuess = true; return f }))
        let raw = features.map { var f = $0; f.fromVenueCell = false; return f }
        XCTAssertTrue(IndoorViewModel.venueOutlines(in: raw).isEmpty)
        let airport = features.map { f in
            var item = f
            if f.kind == .footprint { item.subtype = "terminal" }
            return item
        }
        XCTAssertTrue(IndoorViewModel.venueOutlines(in: airport).isEmpty)
    }

    func testMallFloorsAndDirectory() throws {
        for (cell, outline, ids, levels) in [
            ("6781_-12331", Int64(1144377891), [4979669834, 5233168036, 6680633193, 10094963601,
                10695150094, 12480632406, 12480632407, 12480632408, 12480632409, 12480632410,
                12480632411, 12480632412, 12480632413] as [Int64], [-1, 0, 1, 3] as [Double]),
            ("6789_-12313", 280494570, [2842215272, 2842215275, 9362944096], [-1, 0, 2])
        ] {
            let all = try features(cell)
            XCTAssertTrue(all.contains { $0.id == outline && $0.subtype == "mall" && $0.isArea })
            let tenants = try XCTUnwrap(IndoorViewModel.venueOutlines(in: all).first { $0.footprint.id == outline }).contents
            XCTAssertEqual(Set(tenants.map(\.id)), Set(ids))
            if outline == 280494570 {
                let partial = all.filter { $0.id != 9362944096 }
                XCTAssertFalse(IndoorViewModel.venueOutlines(in: partial).contains { $0.footprint.id == outline })
            }
            XCTAssertEqual(tenants.filter(IndoorViewModel.isMallTenant).count, ids.count)
            XCTAssertEqual(IndoorViewModel.floorValues(in: tenants), levels)
            let rows = IndoorViewModel.mappedPlaces(in: tenants + tenants, isAirport: false, isMall: true)
            XCTAssertEqual(rows.count, ids.count)
            XCTAssertEqual(Set(rows.flatMap(\.floors)), Set(levels))
            XCTAssertTrue(rows.allSatisfy { !$0.floorIsGuess && !$0.floors.isEmpty })
        }
    }

    func testOverlappingCellsAndElevator() throws {
        let both = try features("6763_-12361") + features("6763_-12362")
        let kiosks = both.filter { $0.subtype == "electronics_repair" && $0.kind == .shop }
        let rows = IndoorViewModel.mappedPlaces(in: kiosks, isAirport: false, isMall: true)
        XCTAssertEqual(rows.filter { $0.name == "Shatter Case" }.count, 2)
        XCTAssertTrue(rows.contains { $0.name == "Cellaxs" && $0.floors == [0] })
        let lift = try XCTUnwrap(features("6780_-12330").first { $0.id == 510502320 })
        XCTAssertEqual(lift.levels, [-1, 0])
        XCTAssertEqual(lift.subtype, "elevator")
        XCTAssertEqual(IndoorViewModel.floorValues(in: kiosks + [lift]), [0])
    }

    func testOnlyElectronicsRepairCraftBecomesASubtype() throws {
        func room(_ id: Int, craft: String) -> String {
            #"{"type":"way","id":\#(id),"tags":{"indoor":"room","level":"0","craft":"\#(craft)"},"geometry":"#
                + #"[{"lat":0,"lon":0},{"lat":0,"lon":0.001},{"lat":0.001,"lon":0.001},{"lat":0,"lon":0}]}"#
        }
        let json = #"{"elements":["# + room(1, craft: "electronics_repair") + "," + room(2, craft: "carpenter") + "]}"
        let rooms = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features
        XCTAssertEqual(rooms.first { $0.id == 1 }?.subtype, "electronics_repair")
        let other = try XCTUnwrap(rooms.first { $0.id == 2 })
        XCTAssertNil(other.subtype)
    }
}
