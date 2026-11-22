import CoreLocation
import XCTest
@testable import Waypoint

/// Airport tagging in OpenStreetMap: gates, floors, `repeat_on`, multipolygon terminals and the
/// landside (garages, AirTrain, pick-up curbs) around them.
final class AirportIndoorParsingTests: XCTestCase {
    private func features(_ elements: String) throws -> [IndoorFeature] {
        try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data("{\"elements\":[\(elements)]}".utf8)).features
    }

    func testGateLabelsReadLikeTheSign() {
        XCTAssertEqual(IndoorMapParsing.gateLabel(for: ["name": "Gate B22"]), "B22")
        XCTAssertEqual(IndoorMapParsing.gateLabel(for: ["ref": "A1"]), "A1")
        XCTAssertEqual(IndoorMapParsing.gateLabel(for: ["name": "C 30"]), "C 30")
        XCTAssertEqual(IndoorMapParsing.gateLabel(for: ["ref": "7"]), "Gate 7", "a bare number keeps the word")
        XCTAssertEqual(IndoorMapParsing.gateLabel(for: ["name": "Gate 21A (International Arrivals)", "ref": "21A"]), "21A")
        XCTAssertEqual(IndoorMapParsing.gateLabel(for: ["ref": "A33;A34"]), "A33/A34")
        XCTAssertNil(IndoorMapParsing.gateLabel(for: ["name": "  "]))
    }

    func testGatesKeepTheirFloorOrNone() throws {
        let gates = try features("""
        {"type":"node","id":1,"lat":40.64,"lon":-73.78,"tags":{"aeroway":"gate","ref":"B22","level":"2"}},
        {"type":"node","id":2,"lat":40.64,"lon":-73.78,"tags":{"aeroway":"gate","name":"Gate A4"}},
        {"type":"node","id":3,"lat":40.64,"lon":-73.78,"tags":{"aeroway":"gate","ref":"C1","level":"1","repeat_on":"2"}}
        """)
        XCTAssertEqual(gates.map(\.name), ["B22", "A4", "C1"])
        XCTAssertEqual(gates.map(\.levels), [[2], [], [1, 2]], "no floor is invented for gate A4")
        XCTAssertTrue(gates.allSatisfy { $0.kind == .gate })
    }

    func testRepeatOnPutsAPointOnEveryFloor() throws {
        let points = try features("""
        {"type":"node","id":1,"lat":40,"lon":-74,"tags":{"amenity":"toilets","repeat_on":"1;2;3"}},
        {"type":"node","id":2,"lat":40,"lon":-74,"tags":{"shop":"newsagent","name":"Hudson","level":"0","repeat_on":"1-2"}},
        {"type":"node","id":3,"lat":40,"lon":-74,"tags":{"shop":"gift","name":"No floor"}}
        """)
        XCTAssertEqual(points.map(\.id), [1, 2], "a shop with no floor could be on any of them, so it's left out")
        XCTAssertEqual(points[0].levels, [1, 2, 3])
        XCTAssertEqual(points[1].levels, [0, 1, 2])
    }

    func testMultipolygonTerminalWithBlankRolesAndAHole() throws {
        let terminals = try features("""
        {"type":"relation","id":9,"tags":{"type":"multipolygon","aeroway":"terminal","name":"Terminal B"},
         "members":[
          {"type":"way","role":"","geometry":[{"lat":0,"lon":0},{"lat":0,"lon":2},{"lat":2,"lon":2}]},
          {"type":"way","role":"outer","geometry":[{"lat":2,"lon":2},{"lat":2,"lon":0},{"lat":0,"lon":0}]},
          {"type":"way","role":"inner","geometry":[{"lat":0.5,"lon":0.5},{"lat":0.5,"lon":1},{"lat":1,"lon":1},{"lat":0.5,"lon":0.5}]}]}
        """)
        XCTAssertEqual(terminals.count, 1, "the courtyard is not a second building")
        XCTAssertEqual(terminals.first?.kind, .footprint)
        XCTAssertEqual(terminals.first?.name, "Terminal B")
        XCTAssertEqual(terminals.first?.coordinates.count, 5)
    }

    func testTwoBuildingTerminalGivesTwoOutlines() throws {
        let terminals = try features("""
        {"type":"relation","id":4,"tags":{"type":"multipolygon","aeroway":"terminal","name":"Terminal 4"},
         "members":[
          {"type":"way","role":"outer","geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]},
          {"type":"way","role":"outer","geometry":[{"lat":5,"lon":5},{"lat":5,"lon":6},{"lat":6,"lon":6},{"lat":5,"lon":5}]}]}
        """)
        XCTAssertEqual(terminals.map(\.id), [400, 401])
        XCTAssertTrue(terminals.allSatisfy { $0.kind == .footprint })
    }

    func testLandsideIsOutsideAndHasNoFloor() throws {
        let ground = try features("""
        {"type":"relation","id":5,"tags":{"type":"multipolygon","amenity":"parking","parking":"multi-storey","name":"Red Parking Garage"},
         "members":[{"type":"way","role":"outer","geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]}]},
        {"type":"node","id":6,"lat":40,"lon":-74,"tags":{"amenity":"taxi","name":"Terminal 4 Pick-Up A"}},
        {"type":"node","id":7,"lat":40,"lon":-74,"tags":{"aeroway":"passenger_pickup","name":"Terminal 8 Pick-Up B"}},
        {"type":"node","id":8,"lat":40,"lon":-74,"tags":{"railway":"station","public_transport":"station","name":"Terminal 4","operator":"Alstom"}},
        {"type":"node","id":9,"lat":40,"lon":-74,"tags":{"amenity":"car_rental"}},
        {"type":"way","id":10,"tags":{"amenity":"parking","parking":"surface","name":"Long Term Lot"},
         "geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]}
        """)
        XCTAssertTrue(ground.allSatisfy { $0.kind == .landside && $0.levels.isEmpty })
        XCTAssertEqual(ground.map(\.subtype), ["parking_garage", "taxi", "pickup", "rail_station", "car_rental", "parking"])
        XCTAssertEqual(ground.map { IndoorPOI.category(osmKind: $0.kind, subtype: $0.subtype) },
                       [.parking, .ground, .ground, .transit, .ground, .parking])
    }

    func testCountersAndStopsOnAMappedFloorStayInside() throws {
        let inside = try features("""
        {"type":"node","id":1,"lat":40,"lon":-74,"tags":{"amenity":"car_rental","name":"Hertz","level":"0"}},
        {"type":"node","id":2,"lat":40,"lon":-74,"tags":{"railway":"station","public_transport":"station","name":"2","level":"2"}},
        {"type":"node","id":3,"lat":40,"lon":-74,"tags":{"amenity":"parking","parking":"multi-storey","name":"Garage","level":"0-5"}}
        """)
        XCTAssertEqual(inside.map(\.kind), [.amenity, .amenity, .landside], "a garage's decks are still outside")
        XCTAssertEqual(inside[0].levels, [0])
        XCTAssertEqual(inside[1].name, "Station 2", "MIA's Skytrain stops are named by number")
        XCTAssertEqual(inside[1].levels, [2])
        XCTAssertEqual(IndoorPOI.category(osmKind: inside[1].kind, subtype: inside[1].subtype), .transit)
        XCTAssertEqual(IndoorPOI.category(osmKind: inside[0].kind, subtype: inside[0].subtype, isAirport: true), .ground)
        XCTAssertEqual(IndoorPOI.category(osmKind: inside[0].kind, subtype: inside[0].subtype), .service,
                       "a rental desk in a mall is just a service")
    }

    func testUnnamedRestroomsAndLiftsGetANameButRoomsStayRooms() throws {
        let points = try features("""
        {"type":"node","id":1,"lat":40,"lon":-74,"tags":{"amenity":"toilets","level":"1"}},
        {"type":"node","id":2,"lat":40,"lon":-74,"tags":{"highway":"elevator","level":"1;2"}},
        {"type":"way","id":3,"tags":{"indoor":"room","amenity":"smoking_area","level":"1"},
         "geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]},
        {"type":"way","id":4,"tags":{"indoor":"room","room":"toilets","level":"2"},
         "geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]}
        """)
        XCTAssertEqual(points.map(\.name), ["Restroom", "Elevator", nil, "Restroom"])
        XCTAssertEqual(points[2].kind, .room, "a smoking room's walls still draw")
        XCTAssertEqual(IndoorPOI.category(osmKind: .room, subtype: points[3].subtype), .restroom)
    }

    func testStationBuildingIsAnOutlineAndAStop() throws {
        let station = try features("""
        {"type":"way","id":7,"tags":{"building":"train_station","railway":"station","name":"TBIT, Terminals 3 & 4"},
         "geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]}
        """)
        XCTAssertEqual(station.map(\.kind), [.footprint, .landside])
        XCTAssertEqual(station.map(\.id), [7, -7])
        XCTAssertEqual(station[1].subtype, "rail_station")
    }

    func testShopMappedAsAMultipolygonKeepsItsFloors() throws {
        let shop = try features("""
        {"type":"relation","id":3,"tags":{"type":"multipolygon","amenity":"cafe","name":"Blue Bottle","level":"1","repeat_on":"2"},
         "members":[{"type":"way","role":"outer","geometry":[{"lat":0,"lon":0},{"lat":0,"lon":1},{"lat":1,"lon":1},{"lat":0,"lon":0}]}]}
        """)
        XCTAssertEqual(shop.first?.kind, .amenity)
        XCTAssertEqual(shop.first?.levels, [1, 2])
        XCTAssertEqual(shop.first?.name, "Blue Bottle")
    }

    func testCurbMappedAsALineIsKept() throws {
        let curb = try features("""
        {"type":"way","id":8,"tags":{"aeroway":"passenger_pickup","name":"Terminal B Arrivals Pick-Up"},
         "geometry":[{"lat":40,"lon":-74},{"lat":40,"lon":-73.999},{"lat":40,"lon":-73.998}]}
        """)
        XCTAssertEqual(curb.first?.kind, .landside)
        XCTAssertEqual(curb.first?.isArea, false)
    }

    func testAirportCategoriesStayAtAirports() {
        XCTAssertEqual(IndoorPOI.category(appleRawCategory: "MKPOICategoryParking", name: "Icon Parking"), .service)
        XCTAssertEqual(IndoorPOI.category(appleRawCategory: "MKPOICategoryParking", name: "Icon Parking", isAirport: true), .parking)
        XCTAssertEqual(IndoorPOI.category(appleRawCategory: "MKPOICategoryCarRental", name: "Hertz", isAirport: true), .ground)
        XCTAssertEqual(IndoorPOI.category(appleRawCategory: nil, name: "Social Security Administration"), .service)
        XCTAssertEqual(IndoorPOI.category(appleRawCategory: nil, name: "Check Into Cash"), .service)
        XCTAssertEqual(IndoorPOI.category(appleRawCategory: nil, name: "TSA Checkpoint", isAirport: true), .security)
        XCTAssertEqual(IndoorPOI.category(osmKind: .amenity, subtype: "bar", name: "Blue Note Lounge"), .food, "a mall bar")
        XCTAssertEqual(IndoorPOI.category(osmKind: .room, subtype: nil, name: "NJ Transit Ticketing"), .service, "Penn Station")
    }

    func testClutterIsDroppedButLiftsStay() throws {
        let points = try features("""
        {"type":"node","id":1,"lat":40,"lon":-74,"tags":{"amenity":"waste_basket","level":"1"}},
        {"type":"node","id":2,"lat":40,"lon":-74,"tags":{"amenity":"recycling","level":"1"}},
        {"type":"node","id":3,"lat":40,"lon":-74,"tags":{"highway":"elevator","level":"0;1;2"}}
        """)
        XCTAssertEqual(points.map(\.id), [3])
        XCTAssertEqual(points.first?.subtype, "elevator")
        XCTAssertEqual(points.first?.levels, [0, 1, 2])
    }

    func testTravellerCategoriesFromTagsAndNames() {
        XCTAssertEqual(IndoorPOI.category(osmKind: .amenity, subtype: "lounge", name: "primeclass Lounge"), .lounge)
        XCTAssertEqual(IndoorPOI.category(osmKind: .amenity, subtype: "restaurant", name: "Air France Lounge", isAirport: true), .lounge)
        XCTAssertEqual(IndoorPOI.category(osmKind: .amenity, subtype: "restaurant", name: "Shake Shack", isAirport: true), .food)
        XCTAssertEqual(IndoorPOI.category(osmKind: .room, subtype: nil, name: "TSA Checkpoint 2", isAirport: true), .security)
        XCTAssertEqual(IndoorPOI.category(osmKind: .room, subtype: nil, name: "Baggage Claim 5", isAirport: true), .baggage)
        XCTAssertEqual(IndoorPOI.category(osmKind: .room, subtype: nil, name: "Delta Check-in", isAirport: true), .checkIn)
        XCTAssertEqual(IndoorPOI.category(osmKind: .room, subtype: "security_check"), .security)
        XCTAssertEqual(IndoorPOI.category(osmKind: .amenity, subtype: "toilets"), .restroom)
        XCTAssertEqual(IndoorPOI.category(osmKind: .amenity, subtype: "atm", name: "Chase ATM", isAirport: true), .service)
        XCTAssertNil(IndoorPOI.airportService(named: "Carousel of Progress"))
    }

    func testDirectoryListsGatesFirst() {
        XCTAssertEqual(IndoorPOI.Category.allCases.first, .gate)
        XCTAssertTrue(IndoorPOI.Category.allCases.contains(.security))
    }
}

@MainActor
final class AirportGroundPlaceTests: XCTestCase {
    private func point(_ id: Int64, _ name: String?, _ subtype: IndoorMapParsing.Landside, lat: Double = 40.64, lon: Double = -73.78) -> IndoorFeature {
        IndoorFeature(id: id, kind: .landside, name: name, levels: [],
                      coordinates: [CLLocationCoordinate2D(latitude: lat, longitude: lon)], isArea: false, subtype: subtype.rawValue)
    }

    func testOnePlacePerNameNearby() {
        let places = IndoorViewModel.groundPlaces(in: [
            point(1, "Terminal 4", .railStation),
            point(2, "Terminal 4", .railStation, lat: 40.6401),          // the same stop, mapped twice
            point(3, "Terminal 4", .railStation, lat: 40.66),            // another airport's, far away
            point(4, nil, .taxi),
            point(5, nil, .parking),                                      // nothing to call it
        ])
        XCTAssertEqual(places.map(\.name), ["Terminal 4", "Terminal 4", "Taxi"])
        XCTAssertEqual(places.map(\.category), [.transit, .transit, .ground])
        XCTAssertTrue(places.allSatisfy { $0.floors.isEmpty })
    }

    func testStaffAndImpoundLotsAreLeftOff() throws {
        let places = IndoorViewModel.groundPlaces(in: [
            point(1, "NYC Police Department Impound Parking", .parking),
            point(2, "Uber Limo Livery Hold Lot", .parking),
            point(3, "Terminal B Parking Garage", .garage),
        ])
        XCTAssertEqual(places.map(\.name), ["Terminal B Parking Garage"])
        let json = #"{"elements":[{"type":"node","id":1,"lat":40,"lon":-74,"tags":{"amenity":"parking","access":"private","name":"Staff"}}]}"#
        XCTAssertTrue(try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features.isEmpty)
    }

    /// The bundled JFK cells, rebuilt with `out body geom`: Terminal 4 has its outline, its gates
    /// and its AirTrain stop, garages and pick-up curbs around it.
    func testBundledJFKTerminal4() throws {
        var features: [IndoorFeature] = []
        for row in 6773...6774 {
            for column in -12299 ... -12297 {
                let url = try XCTUnwrap(Bundle.main.url(forResource: "indoor_\(row)_\(column)", withExtension: "json"))
                features += try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features
            }
        }
        var seen = Set<Int64>()
        features = features.filter { seen.insert($0.id).inserted }
        let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: features,
            around: .init(latitude: 40.6442, longitude: -73.7826), radius: 220))
        XCTAssertEqual(venue.footprint.name, "Terminal 4")
        let gates = Set(features.filter { $0.kind == .gate }.compactMap(\.name))
        XCTAssertTrue(gates.isSuperset(of: ["B30", "B42"]), "T4's B gates are labelled by their ref")
        let ground = IndoorViewModel.groundPlaces(in: features)
        XCTAssertTrue(ground.contains { $0.name == "Terminal 4" && $0.category == .transit }, "the AirTrain stop")
        XCTAssertTrue(ground.contains { $0.name == "Terminal 4 Pick-Up A" && $0.category == .ground })
        XCTAssertTrue(ground.contains { $0.category == .parking && $0.name.hasSuffix("Garage") })
        XCTAssertFalse(ground.contains { $0.name.contains("Impound") })
    }

    func testSameNameDifferentKindBothStay() {
        let places = IndoorViewModel.groundPlaces(in: [
            point(1, "Garage A", .garage),
            point(2, "Garage A", .railStation, lat: 40.6402),   // SFO's AirTrain stop beside it
            point(4, "Contractor Lot J", .parking, lat: 40.66),
            point(5, "Kiss and Fly O'Hare Airport (Closed)", .parking, lat: 40.67),
        ])
        XCTAssertEqual(places.map(\.name), ["Garage A", "Garage A"])
        XCTAssertEqual(places.map(\.category), [.parking, .transit])
    }

    func testUnnamedGarageIsOnlyTheAirportsBesideATerminal() {
        let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: 33.94 + $0.0 * 0.002, longitude: -118.41 + $0.1 * 0.002) }
        let terminal = IndoorFeature(id: 1, kind: .footprint, name: "Terminal 4", levels: [0], coordinates: ring, isArea: true,
                                     subtype: "terminal")
        let places = IndoorViewModel.groundPlaces(in: [
            terminal,
            point(2, nil, .garage, lat: 33.9425, lon: -118.4090),   // ~60 m from the terminal
            point(3, nil, .garage, lat: 33.9520, lon: -118.4090),   // ~1 km out: a hotel's, as likely
        ])
        XCTAssertEqual(places.map(\.id), ["ground:2"])
        XCTAssertEqual(places.first?.name, "Parking Garage")
    }

    func testGroundPlacesReachPastTheTerminals() {
        let ewr = KnownVenue.bundled.first { $0.shortName == "EWR" }!
        // EWR's rail station, 1.9 km from the centre: outside the venue, inside its surroundings.
        let station = CLLocationCoordinate2D(latitude: 40.7045, longitude: -74.1905)
        XCTAssertNil(KnownVenue.at(station, in: [ewr]))
        XCTAssertEqual(KnownVenue.airport(near: station, reach: IndoorViewModel.groundReach, in: KnownVenue.bundled)?.shortName, "EWR")
        XCTAssertNil(KnownVenue.airport(near: .init(latitude: 40.75, longitude: -73.99), reach: IndoorViewModel.groundReach,
                                        in: KnownVenue.bundled), "midtown is near no airport")
    }

    func testTrainStationsArePlacedByWhereTheyAre() {
        let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: 41.97 + $0.0 * 0.002, longitude: -87.90 + $0.1 * 0.002) }
        let terminal = IndoorFeature(id: 1, kind: .footprint, name: "Terminal 2", levels: [0], coordinates: ring, isArea: true,
                                     subtype: "terminal")
        // The Blue Line: a floor tag, but outside every terminal. A people mover stop: inside one.
        let blueLine = IndoorFeature(id: 2, kind: .amenity, name: "O'Hare", levels: [-2],
                                     coordinates: [.init(latitude: 41.975, longitude: -87.899)], isArea: false, subtype: "rail_station")
        let mover = IndoorFeature(id: 3, kind: .amenity, name: "Terminal 2", levels: [2],
                                  coordinates: [.init(latitude: 41.971, longitude: -87.899)], isArea: false, subtype: "rail_station")
        let places = IndoorViewModel.groundPlaces(in: [terminal, blueLine, mover])
        XCTAssertEqual(places.map(\.name), ["O'Hare"])
        XCTAssertEqual(places.first?.category, .transit)
    }

    func testAnOlderTableRowCannotShrinkAnAirport() {
        let shrunk = KnownVenue(name: "LaGuardia Airport", shortName: "LGA",
                                center: .init(latitude: 40.7741, longitude: -73.8721), radius: 1_300, kind: .airport)
        let merged = VenueDirectory.merged([shrunk])
        let lga = merged.first { $0.shortName == "LGA" }
        XCTAssertEqual(lga?.radius, 1_500)
        let grown = KnownVenue(name: "LaGuardia Airport", shortName: "LGA",
                               center: .init(latitude: 40.7741, longitude: -73.8721), radius: 2_000, kind: .airport)
        XCTAssertEqual(VenueDirectory.merged([grown]).first { $0.shortName == "LGA" }?.radius, 2_000)
        XCTAssertNotNil(merged.first { $0.shortName == "JFK" }, "bundled venues the table doesn't list stay")
    }

    /// BOS's "Airport Station" is mapped as an `indoor=yes` way with floors, outside the
    /// terminals: it's the Blue Line stop, a way in, whatever it's drawn as.
    func testStationMappedAsARoomIsStillAStation() throws {
        let json = """
        {"elements":[
          {"type":"way","id":1,"tags":{"aeroway":"terminal","name":"Terminal E"},
           "geometry":[{"lat":42.360,"lon":-71.020},{"lat":42.360,"lon":-71.018},{"lat":42.362,"lon":-71.018},{"lat":42.360,"lon":-71.020}]},
          {"type":"way","id":95034418,"tags":{"indoor":"yes","level":"0;1","railway":"station","name":"Airport Station"},
           "geometry":[{"lat":42.3740,"lon":-71.0300},{"lat":42.3740,"lon":-71.0295},{"lat":42.3745,"lon":-71.0295},{"lat":42.3740,"lon":-71.0300}]}
        ]}
        """
        let features = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(json.utf8)).features
        let station = try XCTUnwrap(features.first { $0.id == 95034418 })
        XCTAssertEqual(station.kind, .room)
        XCTAssertEqual(station.subtype, "rail_station")
        let places = IndoorViewModel.groundPlaces(in: features)
        XCTAssertEqual(places.map(\.name), ["Airport Station"])
        XCTAssertEqual(places.first?.category, .transit)
    }

    func testGatesWithTheSameNumberInTwoTerminalsBothStay() {
        func box(_ id: Int64, _ name: String, lon: Double) -> IndoorFeature {
            let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)]
                .map { CLLocationCoordinate2D(latitude: 40.64 + $0.0 * 0.002, longitude: lon + $0.1 * 0.002) }
            return IndoorFeature(id: id, kind: .footprint, name: name, levels: [0], coordinates: ring, isArea: true, subtype: "terminal")
        }
        func gate(_ id: Int64, lon: Double) -> IndoorFeature {
            IndoorFeature(id: id, kind: .gate, name: "Gate 1", levels: [], coordinates: [.init(latitude: 40.641, longitude: lon)], isArea: false)
        }
        let gates = IndoorViewModel.airportGates(in: [
            box(1, "Terminal 7", lon: -73.790), box(2, "Terminal 8", lon: -73.779),
            gate(10, lon: -73.789), gate(11, lon: -73.7891),   // one gate mapped twice
            gate(12, lon: -73.778),                             // Terminal 8's, ~940 m away
        ])
        XCTAssertEqual(gates.map(\.name), ["Gate 1 · Terminal 7", "Gate 1 · Terminal 8"])
        XCTAssertEqual(gates.map(\.id), ["gate:10", "gate:12"])
    }

    /// O'Hare's people mover stops at Terminals 1 and 2 stand inside their own station halls,
    /// not inside a terminal: they're how you get between terminals, so they're labelled.
    func testStopInsideAStationHallIsStillLabelled() {
        let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: 41.977 + $0.0 * 0.0005, longitude: -87.905 + $0.1 * 0.0005) }
        let hall = IndoorFeature(id: 163500140, kind: .footprint, name: nil, levels: [0], coordinates: ring, isArea: true, subtype: "station")
        let stop = IndoorFeature(id: 5750470911, kind: .amenity, name: "Terminal 1", levels: [2],
                                 coordinates: [.init(latitude: 41.97725, longitude: -87.90475)], isArea: false, subtype: "rail_station")
        XCTAssertEqual(IndoorViewModel.groundPlaces(in: [hall, stop]).map(\.name), ["Terminal 1"])
    }

    /// "Browse JFK" at Terminal 7: its own Gate 1 (from OSM, and Apple's twin of it) gives way to
    /// the terminal-qualified row, and Terminal 8's Gate 1 is listed too.
    func testDirectoryHasOneRowPerGate() {
        let t7 = CLLocationCoordinate2D(latitude: 40.641, longitude: -73.789)
        let t8 = CLLocationCoordinate2D(latitude: 40.641, longitude: -73.778)
        let pois = [
            IndoorPOI(id: "osm:10", name: "Gate 1", category: .gate, level: 1, coordinate: t7),
            IndoorPOI(id: "apple:x", name: "Gate 1", category: .gate, level: 1, coordinate: t7),
            IndoorPOI(id: "apple:y", name: "Gate 99", category: .gate, level: nil, coordinate: t7),
            IndoorPOI(id: "osm:20", name: "Shake Shack", category: .food, level: 1, coordinate: t7),
        ]
        let gates = [
            IndoorPOI(id: "gate:10", name: "Gate 1 · Terminal 7", category: .gate, level: 1, coordinate: t7),
            IndoorPOI(id: "gate:12", name: "Gate 1 · Terminal 8", category: .gate, level: nil, coordinate: t8),
        ]
        let ground = [IndoorPOI(id: "ground:1", name: "Taxi", category: .ground, level: nil, coordinate: t7),
                      IndoorPOI(id: "ground:2", name: "Taxi", category: .ground, level: nil, coordinate: t8)]
        let rows = IndoorViewModel.directoryRows(pois: pois, gates: gates, ground: ground)
        XCTAssertEqual(rows.filter { $0.category == .gate }.map(\.name), ["Gate 1 · Terminal 7", "Gate 1 · Terminal 8", "Gate 99"],
                       "an Apple-only gate stays")
        XCTAssertEqual(rows.filter { $0.category == .ground }.count, 1)
        XCTAssertTrue(rows.contains { $0.name == "Shake Shack" })
    }

    /// BOS E12 is mapped twice, 11 m apart, at level 3 and at 3;1: one gate, both floors. A
    /// same-named gate a few metres away but in the next terminal is a different gate.
    func testTwinGatesMergeTheirFloorsButNotAcrossTerminals() {
        func box(_ id: Int64, _ name: String, lon: Double) -> IndoorFeature {
            let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)]
                .map { CLLocationCoordinate2D(latitude: 42.36 + $0.0 * 0.001, longitude: lon + $0.1 * 0.001) }
            return IndoorFeature(id: id, kind: .footprint, name: name, levels: [0], coordinates: ring, isArea: true, subtype: "terminal")
        }
        func gate(_ id: Int64, _ name: String, levels: [Double], lon: Double) -> IndoorFeature {
            IndoorFeature(id: id, kind: .gate, name: name, levels: levels, coordinates: [.init(latitude: 42.3605, longitude: lon)], isArea: false)
        }
        let gates = IndoorViewModel.airportGates(in: [
            box(1, "Terminal E", lon: -71.020), box(2, "Terminal C", lon: -71.019),
            gate(5046894194, "E12", levels: [3], lon: -71.0195),
            gate(10100829936, "E12", levels: [1, 3], lon: -71.01937),
            gate(7, "C1", levels: [2], lon: -71.01902),            // Terminal C, 20 m from...
            gate(8, "C1", levels: [2], lon: -71.01898),            // ...Terminal E's own "C1"
        ])
        XCTAssertEqual(gates.first { $0.name == "E12" }?.floors, [1, 3])
        XCTAssertEqual(gates.filter { $0.name.hasPrefix("C1") }.count, 2)
    }

    func testNothingAirportShowsAwayFromAnAirport() {
        let model = IndoorViewModel()
        XCTAssertFalse(model.isAtAirport)
        XCTAssertTrue(model.groundPlaceLabels.badges.isEmpty)
        XCTAssertTrue(model.directoryPOIs.isEmpty)
    }

    func testGateOnTheTerminalWallBelongsToTheTerminal() throws {
        // A square terminal with eight shops inside and a gate exactly on its east wall.
        let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: 42.36 + $0.0 * 0.001, longitude: -71.02 + $0.1 * 0.001) }
        let terminal = IndoorFeature(id: 1, kind: .footprint, name: "Terminal A", levels: [0], coordinates: ring, isArea: true)
        let shops = (0..<8).map { IndoorFeature(id: Int64(10 + $0), kind: .shop, name: "S\($0)", levels: [2],
                                                coordinates: [.init(latitude: 42.3605, longitude: -71.0195)], isArea: false) }
        let gate = IndoorFeature(id: 99, kind: .gate, name: "A13", levels: [2],
                                 coordinates: [.init(latitude: 42.3605, longitude: -71.019)], isArea: false)
        let venue = try XCTUnwrap(IndoorViewModel.selectVenue(in: [terminal, gate] + shops,
                                                              around: ring[0], radius: 300))
        XCTAssertTrue(venue.contents.contains { $0.id == 99 })
    }

    func testMapboxOnlyReplacesOurPlanForTheSameBuilding() {
        let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: 37.61 + $0.0 * 0.003, longitude: -122.39 + $0.1 * 0.003) }
        let centre = CLLocationCoordinate2D(latitude: 37.6115, longitude: -122.3885)
        XCTAssertTrue(IndoorViewModel.mapboxCovers(structureCenter: centre, boundary: ring),
                      "Mapbox maps this terminal: ours steps aside")
        // Just outside our wall (Mapbox cut the building differently): still ours to step aside for.
        XCTAssertTrue(IndoorViewModel.mapboxCovers(structureCenter: .init(latitude: 37.6097, longitude: -122.3885),
                                                   boundary: ring))
        // A Mapbox terminal next door, 300 m off: ours still draws.
        XCTAssertFalse(IndoorViewModel.mapboxCovers(structureCenter: .init(latitude: 37.6073, longitude: -122.3885),
                                                    boundary: ring))
        // A Mapbox terminal a kilometre away, in another loaded tile: ours still draws.
        XCTAssertFalse(IndoorViewModel.mapboxCovers(structureCenter: .init(latitude: 37.62, longitude: -122.38),
                                                    boundary: ring))
        XCTAssertFalse(IndoorViewModel.mapboxCovers(structureCenter: centre, boundary: []))
        let model = IndoorViewModel()
        model.mapboxStructureCenters = [centre]
        XCTAssertFalse(model.mapboxDrawsPlan, "no venue selected: nothing of ours to replace")
    }

    func testOutlineLabelSitsInsideAnLShapedGarage() {
        // An L: the vertex average falls in the notch, outside the building.
        let ring = [(0.0, 0.0), (0.0, 3.0), (1.0, 3.0), (1.0, 1.0), (3.0, 1.0), (3.0, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: 40 + $0.0 * 0.001, longitude: -74 + $0.1 * 0.001) }
        let label = IndoorViewModel.labelPoint(of: ring)
        let mean = CLLocationCoordinate2D(latitude: 40 + (0 + 0 + 1 + 1 + 3 + 3) / 6 * 0.001, longitude: -74 + (0 + 3 + 3 + 1 + 1 + 0) / 6 * 0.001)
        XCTAssertFalse(IndoorViewModel.contains(ring, mean))
        XCTAssertTrue(ring.contains { $0.latitude == label.latitude && $0.longitude == label.longitude },
                      "falls back to the nearest corner rather than the road")
    }
}

/// The rebuilt bundle: every airport's cells ship, decode, and sit inside the airport as listed.
@MainActor
final class BundledAirportCoverageTests: XCTestCase {
    /// The terminal areas in Scripts/fetch_indoor_venues.py (`AIRPORTS`).
    private let boxes: [String: (Double, Double, Double, Double)] = [
        "JFK": (40.636, -73.797, 40.652, -73.771), "LGA": (40.767, -73.889, 40.779, -73.858),
        "EWR": (40.684, -74.188, 40.700, -74.172), "MCO": (28.410, -81.326, 28.442, -81.294),
        "ATL": (33.634, -84.449, 33.646, -84.416), "LAX": (33.938, -118.414, 33.949, -118.393),
        "ORD": (41.970, -87.913, 41.987, -87.886), "SFO": (37.609, -122.396, 37.622, -122.380),
        "MIA": (25.790, -80.295, 25.801, -80.271), "DFW": (32.888, -97.048, 32.914, -97.030),
        "BOS": (42.358, -71.033, 42.372, -71.013),
    ]

    private func features(_ code: String) throws -> [IndoorFeature] {
        let (s, w, n, e) = try XCTUnwrap(boxes[code])
        let first = IndoorMapService.Cell(.init(latitude: s, longitude: w)), last = IndoorMapService.Cell(.init(latitude: n, longitude: e))
        var all: [IndoorFeature] = [], seen = Set<Int64>()
        for row in first.row...last.row {
            for column in first.column...last.column {
                let url = try XCTUnwrap(Bundle.main.url(forResource: "indoor_\(row)_\(column)", withExtension: "json"),
                                        "\(code) cell \(row),\(column) isn't in the app bundle (run xcodegen)")
                all += try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).features
            }
        }
        return all.filter { seen.insert($0.id).inserted && s...n ~= $0.centroid.latitude && w...e ~= $0.centroid.longitude }
    }

    func testEveryAirportHasGatesGroundPlacesAndFitsItsRadius() throws {
        for (code, _) in boxes {
            let venue = try XCTUnwrap(KnownVenue.bundled.first { $0.shortName == code }, code)
            let all = try features(code)
            XCTAssertGreaterThan(all.filter { $0.kind == .gate }.count, 50, code)
            let ground = IndoorViewModel.groundPlaces(in: all)
            XCTAssertFalse(ground.isEmpty, code)
            for place in ground {
                let distance = CLLocation(latitude: place.coordinate.latitude, longitude: place.coordinate.longitude)
                    .distance(from: CLLocation(latitude: venue.center.latitude, longitude: venue.center.longitude))
                XCTAssertLessThanOrEqual(distance, venue.radius + IndoorViewModel.groundReach,
                                         "\(code): \(place.name) would never be labelled")
            }
            let centre = CLLocation(latitude: venue.center.latitude, longitude: venue.center.longitude)
            for feature in all where feature.kind == .gate || feature.kind == .footprint && feature.name?.contains("Terminal") == true {
                for point in feature.coordinates {
                    XCTAssertLessThanOrEqual(CLLocation(latitude: point.latitude, longitude: point.longitude).distance(from: centre),
                                             venue.radius, "\(code): \(feature.name ?? "?") lies outside the venue")
                }
            }
        }
    }

    /// SFO and BOS have a plan of ours ready (floors and gates per terminal) for any building
    /// Mapbox's tiles don't cover; where Mapbox's do, ours stands aside (`mapboxDrawsPlan`).
    func testSFOAndBOSHaveAFallbackPlan() throws {
        for code in ["SFO", "BOS"] {
            let all = try features(code)
            // Each terminal building, selected from its own centre.
            let venues = all.filter { $0.kind == .footprint }.compactMap {
                IndoorViewModel.selectVenue(in: all, around: $0.centroid, radius: 30)
            }
            let withGates = venues.filter { venue in
                venue.contents.contains { $0.kind == .gate } && Set(venue.contents.flatMap(\.levels)).count > 1
            }
            XCTAssertGreaterThanOrEqual(Set(withGates.map(\.footprint.id)).count, 2,
                                        "\(code): terminals with gates and more than one floor")
        }
    }

    /// The live query and the script that builds the bundle ask for the same things.
    func testOverpassQueryMatchesTheBundleScript() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Scripts/fetch_indoor_venues.py")
        let source = try String(contentsOf: script, encoding: .utf8).replacingOccurrences(of: "\\", with: "")
        let query = IndoorMapService.overpassQuery(box: "{b}")
        XCTAssertFalse(query.contains("\n"))
        let clauses = query.components(separatedBy: ";").filter { $0.contains("({b})") }
        XCTAssertGreaterThanOrEqual(clauses.count, 18)
        for clause in clauses {
            XCTAssertTrue(source.contains(clause.hasPrefix("(") ? String(clause.dropFirst()) : clause), clause)
        }
        XCTAssertFalse(IndoorMapService.overpassQuery(box: "{b}", includesLandside: false).contains("car_rental"))
    }
}

/// How the service decides a cell is complete for an airport, and upgrades one that isn't.
final class IndoorLandsideLoadingTests: XCTestCase {
    /// A rebuilt JFK cell with gates and terminal walls but no garage or station in it: it
    /// answers the airport query all the same, so nothing is asked of Overpass.
    func testBundledCellWithoutGroundPlacesIsComplete() async {
        StubURLProtocol.reset()
        let service = IndoorMapService(session: StubURLProtocol.session())
        let cell = IndoorMapService.Cell(row: 6772, column: -12297)
        await service.loadStoredOnly(cell)
        let complete = await service.hasLoaded(cell, includesLandside: true)
        XCTAssertTrue(complete)
        XCTAssertTrue(StubURLProtocol.requests.isEmpty)
    }

    /// An unbundled cell at an airport: the CDN copy (from the older query, no landside) is
    /// used at once, then upgraded from Overpass once, merged, and never asked for again.
    func testCDNCopyShowsAtOnceAndIsUpgradedOnce() async throws {
        let cell = IndoorMapService.Cell(row: 1, column: 1)
        func clear() {
            for flag in [true, false] {
                if let url = IndoorMapService.cacheURL(for: cell, answersLandside: flag) { try? FileManager.default.removeItem(at: url) }
            }
        }
        clear()
        defer { clear() }
        StubURLProtocol.reset()
        StubURLProtocol.respond = { request in
            if request.url?.host == "kovamaps.com" {
                return #"{"elements":[{"type":"node","id":5,"lat":0.007,"lon":0.007,"tags":{"shop":"gift","name":"Hudson","level":"1"}}]}"#
            }
            return #"{"elements":[{"type":"node","id":6,"lat":0.008,"lon":0.008,"tags":{"amenity":"taxi","name":"Taxi"}}]}"#
        }
        let service = IndoorMapService(session: StubURLProtocol.session())
        let first = await service.load(cell, includesLandside: true)
        XCTAssertFalse(first, "the CDN copy predates the landside query")
        let shown = await service.hasLoaded(cell)
        XCTAssertTrue(shown, "but it is on hand to draw meanwhile")
        let second = await service.load(cell, includesLandside: true)
        XCTAssertTrue(second)
        let features = await service.cachedFeatures(in: [cell])
        XCTAssertEqual(Set(features.map(\.id)), [5, 6], "the upgrade adds to the indoor copy")
        let asked = StubURLProtocol.requests.count
        let third = await service.load(cell, includesLandside: true)
        XCTAssertTrue(third)
        XCTAssertEqual(StubURLProtocol.requests.count, asked, "complete now: nothing more is fetched")
        XCTAssertEqual(IndoorMapService.stored(cell)?.answersLandside, true, "saved as a landside answer for next time")
        // Next launch: a fresh service reads both saved copies, so the CDN-only shop survives.
        let relaunched = IndoorMapService(session: StubURLProtocol.session())
        let before = StubURLProtocol.requests.count
        let reloaded = await relaunched.load(cell, includesLandside: true)
        XCTAssertTrue(reloaded)
        let afterRelaunch = await relaunched.cachedFeatures(in: [cell])
        XCTAssertEqual(Set(afterRelaunch.map(\.id)), [5, 6])
        XCTAssertEqual(StubURLProtocol.requests.count, before, "nothing fetched after relaunch")
    }

    /// A standalone landside download (CDN miss) mustn't bring an expired plain copy back to life.
    func testLandsideDownloadLeavesAnExpiredCopyExpired() async throws {
        let cell = IndoorMapService.Cell(row: 3, column: 3)
        func clear() {
            for flag in [true, false] {
                if let url = IndoorMapService.cacheURL(for: cell, answersLandside: flag) { try? FileManager.default.removeItem(at: url) }
            }
        }
        clear()
        defer { clear() }
        // A plain copy from three weeks ago, with a room that has since gone.
        let plain = try XCTUnwrap(IndoorMapService.cacheURL(for: cell, answersLandside: false))
        try FileManager.default.createDirectory(at: plain.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"elements":[{"type":"node","id":8,"lat":0.019,"lon":0.019,"tags":{"shop":"gift","name":"Gone","level":"1"}}]}"#.utf8)
            .write(to: plain)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-21 * 24 * 3600)], ofItemAtPath: plain.path)
        StubURLProtocol.reset()
        StubURLProtocol.respond = { request in
            request.url?.host == "kovamaps.com" ? nil
                : #"{"elements":[{"type":"node","id":9,"lat":0.02,"lon":0.02,"tags":{"amenity":"taxi","name":"Taxi"}}]}"#
        }
        let service = IndoorMapService(session: StubURLProtocol.session())
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertTrue(loaded)
        XCTAssertEqual(IndoorMapService.stored(cell).map { Set($0.features.map(\.id)) }, [9], "the expired room stays gone")
    }

    func testAGateGainingFloorsUnderTheSameIdIsShownAgain() {
        let before = IndoorPOI(id: "gate:1", name: "E12", category: .gate, level: 3, coordinate: .init(latitude: 42.36, longitude: -71.02))
        var after = before
        after.additionalLevels = [1, 3]
        XCTAssertNotEqual(IndoorViewModel.shownKey(before), IndoorViewModel.shownKey(after))
    }

    /// A CDN answer from the indoor-only query can still hold a floor-tagged parking deck; that
    /// doesn't make it the airport answer.
    func testStrayParkingDeckDoesNotMakeACellComplete() async {
        let cell = IndoorMapService.Cell(row: 2, column: 2)
        func clear() {
            for flag in [true, false] {
                if let url = IndoorMapService.cacheURL(for: cell, answersLandside: flag) { try? FileManager.default.removeItem(at: url) }
            }
        }
        clear()
        defer { clear() }
        StubURLProtocol.reset()
        StubURLProtocol.respond = { request in
            request.url?.host == "kovamaps.com"
                ? #"{"elements":[{"type":"node","id":7,"lat":0.013,"lon":0.013,"tags":{"amenity":"parking","parking":"multi-storey","name":"Deck","level":"2"}}]}"#
                : nil
        }
        let service = IndoorMapService(session: StubURLProtocol.session())
        let loaded = await service.load(cell, includesLandside: true)
        XCTAssertFalse(loaded, "still owed the airport answer")
        let onHand = await service.hasLoaded(cell)
        XCTAssertTrue(onHand)
    }
}

/// Answers every request from `respond`, and records them.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var requests: [URLRequest] = []
    nonisolated(unsafe) static var respond: (URLRequest) -> String? = { _ in nil }

    static func reset() { requests = []; respond = { _ in nil } }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        guard let url = request.url, let body = Self.respond(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// The view model draws what's stored around the camera even when the camera's own cell has
/// nothing and the network is down.
@MainActor
final class IndoorOfflineNeighbourTests: XCTestCase {
    func testBundledTerminalNextDoorShowsWhenTheCameraCellFails() async throws {
        // North of JFK's bundled box, over the Van Wyck ramps: not bundled, nothing saved.
        let cell = IndoorMapService.Cell(row: 6776, column: -12298)
        for flag in [true, false] {
            if let url = IndoorMapService.cacheURL(for: cell, answersLandside: flag) { try? FileManager.default.removeItem(at: url) }
        }
        XCTAssertNil(IndoorMapService.stored(cell))
        StubURLProtocol.reset()   // every request fails
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        model.cameraChanged(center: .init(latitude: 40.6580, longitude: -73.7850), distance: 600)
        let deadline = Date().addingTimeInterval(5)
        while model.groundPlaces.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(model.groundPlaces.contains { $0.name == "Terminal 7 Pick-Up A" }, "the neighbour's ground places")
        XCTAssertFalse(model.nearbyGates.isEmpty, "and its gates")
        // End the load (its retries would otherwise keep calling the shared stub).
        model.cameraChanged(center: .init(latitude: 40.6580, longitude: -73.7850), distance: 5_000)
    }

    /// A directory row in Terminal 5 picked while Terminal 4 shows: once the flight there makes
    /// Terminal 5 the venue, it opens on the row's floor, not its default one.
    func testDirectoryTapInAnotherTerminalOpensOnItsFloor() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in #"{"elements":[]}"# }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let t4 = CLLocationCoordinate2D(latitude: 40.64164, longitude: -73.78087)
        let t5 = CLLocationCoordinate2D(latitude: 40.64646, longitude: -73.77686)
        func wait(until done: @escaping () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        }
        // Learn Terminal 5's floors and its default.
        model.cameraChanged(center: t5, distance: 300)
        try await wait { model.venueName == "Terminal 5" && model.selectedLevel != nil }
        let floors = model.levels.map(\.value)
        let standard = try XCTUnwrap(model.selectedLevel)
        let other = try XCTUnwrap(floors.first { $0 != standard }, "Terminal 5 has more than one floor")
        // Over Terminal 4, pick a Terminal 5 place on the other floor, then fly there.
        model.cameraChanged(center: t4, distance: 300)
        try await wait { model.venueName == "Terminal 4" }
        model.focus(on: IndoorPOI(id: "x", name: "Somewhere", category: .shop, level: other, coordinate: t5))
        model.cameraChanged(center: t5, distance: 300)
        try await wait { model.venueName == "Terminal 5" && model.selectedLevel == other }
        XCTAssertEqual(model.selectedLevel, other)
        model.cameraChanged(center: t5, distance: 5_000)
    }

    /// A gate drawn on a pier 30 m outside Terminal 5's outline (285 of 727 floor-tagged bundled
    /// gates sit outside every outline): tapping it switches floor, whether Terminal 5 is showing
    /// or the tap comes from Terminal 4.
    func testDirectoryTapOnAPierGateSwitchesFloor() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in #"{"elements":[]}"# }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let t4 = CLLocationCoordinate2D(latitude: 40.64164, longitude: -73.78087)
        let t5 = CLLocationCoordinate2D(latitude: 40.64646, longitude: -73.77686)
        let pier = CLLocationCoordinate2D(latitude: 40.648315, longitude: -73.778545)   // north tip + 30 m
        func wait(until done: @escaping () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        }
        model.cameraChanged(center: t5, distance: 300)
        try await wait { model.venueName == "Terminal 5" && model.selectedLevel != nil }
        let standard = try XCTUnwrap(model.selectedLevel)
        let other = try XCTUnwrap(model.levels.map(\.value).first { $0 != standard })
        let gate = IndoorPOI(id: "gate:1", name: "Gate 99", category: .gate, level: other, coordinate: pier)
        // Terminal 5 showing: switches at once.
        model.focus(on: gate)
        XCTAssertEqual(model.selectedLevel, other)
        // From Terminal 4: switches once the camera lands on the gate.
        model.cameraChanged(center: t4, distance: 300)
        try await wait { model.venueName == "Terminal 4" }
        model.focus(on: gate)
        model.cameraChanged(center: pier, distance: 300)
        try await wait { model.venueName == "Terminal 5" && model.selectedLevel == other }
        XCTAssertEqual(model.selectedLevel, other)
        model.cameraChanged(center: pier, distance: 5_000)
    }

    /// Two buildings 60 m apart: a gate inside Concourse B, 80 m from the main terminal's wall,
    /// is Concourse B's. Tapped with the main terminal showing, it leaves that floor alone and
    /// its floor waits for Concourse B.
    func testTapInTheConcourseNextDoorWaitsForTheConcourse() async throws {
        StubURLProtocol.reset()
        let cell = #"{"elements": [{"type": "way", "id": 100, "tags": {"aeroway": "terminal", "name": "Main Terminal"}, "geometry": [{"lat": 0.031, "lon": 0.031}, {"lat": 0.031, "lon": 0.032}, {"lat": 0.032, "lon": 0.032}, {"lat": 0.032, "lon": 0.031}, {"lat": 0.031, "lon": 0.031}]}, {"type": "way", "id": 200, "tags": {"aeroway": "terminal", "name": "Concourse B"}, "geometry": [{"lat": 0.031, "lon": 0.03255}, {"lat": 0.031, "lon": 0.03355}, {"lat": 0.032, "lon": 0.03355}, {"lat": 0.032, "lon": 0.03255}, {"lat": 0.031, "lon": 0.03255}]}, {"type": "node", "id": 1001, "lat": 0.0313, "lon": 0.0315, "tags": {"shop": "gift", "name": "A0", "level": "0"}}, {"type": "node", "id": 1002, "lat": 0.031400000000000004, "lon": 0.0315, "tags": {"shop": "gift", "name": "A1", "level": "0"}}, {"type": "node", "id": 1003, "lat": 0.0315, "lon": 0.0315, "tags": {"shop": "gift", "name": "A2", "level": "0"}}, {"type": "node", "id": 1004, "lat": 0.0316, "lon": 0.0315, "tags": {"shop": "gift", "name": "A3", "level": "0"}}, {"type": "node", "id": 1005, "lat": 0.0317, "lon": 0.0315, "tags": {"shop": "gift", "name": "A4", "level": "0"}}, {"type": "node", "id": 1006, "lat": 0.0318, "lon": 0.0315, "tags": {"shop": "gift", "name": "A5", "level": "0"}}, {"type": "node", "id": 1007, "lat": 0.031900000000000005, "lon": 0.0315, "tags": {"shop": "gift", "name": "A6", "level": "1"}}, {"type": "node", "id": 1008, "lat": 0.032, "lon": 0.0315, "tags": {"shop": "gift", "name": "A7", "level": "1"}}, {"type": "node", "id": 1009, "lat": 0.0313, "lon": 0.033, "tags": {"shop": "gift", "name": "B0", "level": "0"}}, {"type": "node", "id": 1010, "lat": 0.031400000000000004, "lon": 0.033, "tags": {"shop": "gift", "name": "B1", "level": "0"}}, {"type": "node", "id": 1011, "lat": 0.0315, "lon": 0.033, "tags": {"shop": "gift", "name": "B2", "level": "0"}}, {"type": "node", "id": 1012, "lat": 0.0316, "lon": 0.033, "tags": {"shop": "gift", "name": "B3", "level": "0"}}, {"type": "node", "id": 1013, "lat": 0.0317, "lon": 0.033, "tags": {"shop": "gift", "name": "B4", "level": "0"}}, {"type": "node", "id": 1014, "lat": 0.0318, "lon": 0.033, "tags": {"shop": "gift", "name": "B5", "level": "0"}}, {"type": "node", "id": 1015, "lat": 0.031900000000000005, "lon": 0.033, "tags": {"shop": "gift", "name": "B6", "level": "2"}}, {"type": "node", "id": 1016, "lat": 0.032, "lon": 0.033, "tags": {"shop": "gift", "name": "B7", "level": "2"}}]}"#
        StubURLProtocol.respond = { request in request.url?.lastPathComponent == "indoor_5_5.json" ? cell : nil }
        for c in [IndoorMapService.Cell(row: 5, column: 5)] {
            for flag in [true, false] {
                if let url = IndoorMapService.cacheURL(for: c, answersLandside: flag) { try? FileManager.default.removeItem(at: url) }
            }
        }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        func wait(until done: @escaping () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        }
        model.cameraChanged(center: .init(latitude: 0.0315, longitude: 0.0315), distance: 300)
        try await wait { model.venueName == "Main Terminal" && model.selectedLevel != nil }
        XCTAssertEqual(model.selectedLevel, 0)
        let gate = CLLocationCoordinate2D(latitude: 0.0315, longitude: 0.03275)
        model.focus(on: IndoorPOI(id: "gate:9", name: "B3", category: .gate, level: 2, coordinate: gate))
        XCTAssertEqual(model.selectedLevel, 0, "the main terminal's floor is left alone")
        model.cameraChanged(center: .init(latitude: 0.0316, longitude: 0.0315), distance: 300)   // still the main terminal
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(model.selectedLevel, 0, "and the pending floor isn't spent on it")
        model.cameraChanged(center: gate, distance: 300)
        try await wait { model.venueName == "Concourse B" && model.selectedLevel == 2 }
        XCTAssertEqual(model.selectedLevel, 2)
        model.cameraChanged(center: gate, distance: 5_000)
    }

    /// ORD's B22 is drawn 55 m outside Concourse B: it's on Concourse B's plan, and a directory
    /// tap lands on its floor with its tag showing, once.
    func testPierGateIsOnItsTerminalsPlan() async throws {
        StubURLProtocol.reset()
        let cell = #"{"elements": [{"type": "way", "id": 300, "tags": {"aeroway": "terminal", "name": "Concourse B"}, "geometry": [{"lat": 0.037, "lon": 0.037}, {"lat": 0.037, "lon": 0.038}, {"lat": 0.038, "lon": 0.038}, {"lat": 0.038, "lon": 0.037}, {"lat": 0.037, "lon": 0.037}]}, {"type": "node", "id": 3001, "lat": 0.0373, "lon": 0.0375, "tags": {"shop": "gift", "name": "S0", "level": "0"}}, {"type": "node", "id": 3002, "lat": 0.0374, "lon": 0.0375, "tags": {"shop": "gift", "name": "S1", "level": "0"}}, {"type": "node", "id": 3003, "lat": 0.0375, "lon": 0.0375, "tags": {"shop": "gift", "name": "S2", "level": "0"}}, {"type": "node", "id": 3004, "lat": 0.0376, "lon": 0.0375, "tags": {"shop": "gift", "name": "S3", "level": "0"}}, {"type": "node", "id": 3005, "lat": 0.0377, "lon": 0.0375, "tags": {"shop": "gift", "name": "S4", "level": "0"}}, {"type": "node", "id": 3006, "lat": 0.0378, "lon": 0.0375, "tags": {"shop": "gift", "name": "S5", "level": "0"}}, {"type": "node", "id": 3007, "lat": 0.0379, "lon": 0.0375, "tags": {"shop": "gift", "name": "S6", "level": "1"}}, {"type": "node", "id": 3008, "lat": 0.038, "lon": 0.0375, "tags": {"shop": "gift", "name": "S7", "level": "1"}}, {"type": "node", "id": 3999, "lat": 0.03836, "lon": 0.0375, "tags": {"aeroway": "gate", "ref": "B22", "level": "1"}}]}"#
        StubURLProtocol.respond = { request in request.url?.lastPathComponent == "indoor_6_6.json" ? cell : nil }
        for flag in [true, false] {
            if let url = IndoorMapService.cacheURL(for: IndoorMapService.Cell(row: 6, column: 6), answersLandside: flag) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let deadline = Date().addingTimeInterval(5)
        model.cameraChanged(center: .init(latitude: 0.0375, longitude: 0.0375), distance: 150)
        while model.selectedLevel == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.selectedLevel, 0)
        let gate = try XCTUnwrap(model.pois.first { $0.category == .gate && $0.name == "B22" }, "the pier gate is the terminal's")
        model.focus(on: gate)
        XCTAssertEqual(model.selectedLevel, 1)
        XCTAssertEqual(model.visibleLabels.badges.filter { $0.name == "B22" }.count, 1)
        model.cameraChanged(center: .init(latitude: 0.0375, longitude: 0.0375), distance: 5_000)
    }

    func testMergedCellKeepsBothAnswers() throws {
        let new = Data(#"{"generator":"overpass","elements":[{"type":"node","id":6,"lat":0,"lon":0},{"type":"node","id":5,"lat":1,"lon":1}]}"#.utf8)
        let base = Data(#"{"elements":[{"type":"node","id":5,"lat":9,"lon":9},{"type":"way","id":5},{"type":"node","id":7,"lat":0,"lon":0}]}"#.utf8)
        let merged = try XCTUnwrap(IndoorMapService.mergeElements(new: new, base: base))
        let top = try XCTUnwrap(JSONSerialization.jsonObject(with: merged) as? [String: Any])
        let elements = try XCTUnwrap(top["elements"] as? [[String: Any]])
        XCTAssertEqual(elements.map { "\($0["type"]!)/\($0["id"]!)" }, ["node/6", "node/5", "way/5", "node/7"])
        XCTAssertEqual(elements[1]["lat"] as? Int, 1, "the new answer wins")
        XCTAssertEqual(top["generator"] as? String, "overpass")
    }

    func testOwnerIsTheBuildingAPlaceIsIn() {
        func square(_ id: Int64, lon: Double) -> IndoorFeature {
            let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)]
                .map { CLLocationCoordinate2D(latitude: 0.031 + $0.0 * 0.001, longitude: lon + $0.1 * 0.001) }
            return IndoorFeature(id: id, kind: .footprint, name: nil, levels: [0], coordinates: ring, isArea: true)
        }
        let outlines = [square(1, lon: 0.0310), square(2, lon: 0.03255)]
        XCTAssertEqual(IndoorViewModel.owner(of: .init(latitude: 0.0315, longitude: 0.03275), among: outlines), 2,
                       "inside B, 80 m from A's wall")
        XCTAssertEqual(IndoorViewModel.owner(of: .init(latitude: 0.0323, longitude: 0.0315), among: outlines), 1,
                       "a pier 33 m off A")
        XCTAssertNil(IndoorViewModel.owner(of: .init(latitude: 0.0360, longitude: 0.0315), among: outlines))
    }

    func testBelongingToATerminalReachesItsPiers() {
        let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: 40.64 + $0.0 * 0.002, longitude: -73.78 + $0.1 * 0.002) }
        XCTAssertTrue(IndoorViewModel.belongs(.init(latitude: 40.641, longitude: -73.779), to: ring))
        XCTAssertTrue(IndoorViewModel.belongs(.init(latitude: 40.6423, longitude: -73.779), to: ring), "30 m off the wall")
        XCTAssertFalse(IndoorViewModel.belongs(.init(latitude: 40.645, longitude: -73.779), to: ring), "300 m off")
    }

    /// Fling the map off the airport over Jamaica Bay: nothing is near, so the terminal just left
    /// is cleared rather than left drawn.
    func testLeavingForAnEmptyAreaClearsTheTerminal() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in #"{"elements":[]}"# }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        model.cameraChanged(center: .init(latitude: 40.6442, longitude: -73.7826), distance: 600)   // Terminal 4
        var deadline = Date().addingTimeInterval(5)
        while model.nearbyGates.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertFalse(model.nearbyGates.isEmpty)
        // Two cells and more south of every bundled JFK cell, over the bay.
        let bay = CLLocationCoordinate2D(latitude: 40.6150, longitude: -73.8100)
        for flag in [true, false] {
            if let url = IndoorMapService.cacheURL(for: IndoorMapService.Cell(bay), answersLandside: flag) {
                try? FileManager.default.removeItem(at: url)
            }
        }
        model.cameraChanged(center: bay, distance: 600)
        deadline = Date().addingTimeInterval(5)
        while !model.nearbyGates.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(model.nearbyGates.isEmpty)
        XCTAssertTrue(model.groundPlaces.isEmpty)
        XCTAssertTrue(model.levels.isEmpty)
        model.cameraChanged(center: bay, distance: 5_000)
    }
}
