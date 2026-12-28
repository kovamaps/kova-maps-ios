import CoreLocation
import MapboxMaps
import XCTest
@testable import Waypoint

/// Airport tagging in OpenStreetMap: gates, floors, `repeat_on`, multipolygon terminals and the
/// landside (garages, AirTrain, pick-up curbs) around them.
final class AirportIndoorParsingTests: XCTestCase {
    private func features(_ elements: String) throws -> [IndoorFeature] {
        try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data("{\"elements\":[\(elements)]}".utf8)).features
    }

    func testAirportServicesAndBridgeLevels() throws {
        let records = try features("""
        {"type":"node","id":1,"lat":40,"lon":-74,"tags":{"indoor":"room","name":"Baggage Claim","level":"0"}},
        {"type":"node","id":2,"lat":40,"lon":-74,"tags":{"aeroway":"baggage_claim","level":"0"}},
        {"type":"way","id":3,"tags":{"indoor":"yes","description":"Airport security checkpoint","level":"2"},
         "geometry":[{"lat":40,"lon":-74},{"lat":40,"lon":-73.999}]},
        {"type":"way","id":4,"tags":{"aeroway":"jet_bridge","access":"private","level":"3"},
         "geometry":[{"lat":40,"lon":-74},{"lat":40,"lon":-73.999}]},
        {"type":"node","id":5,"lat":40,"lon":-74,"tags":{"aeroway":"gate","ref":"7","level":"1"}},
        {"type":"node","id":6,"lat":40,"lon":-74,"tags":{"aeroway":"security_check","ref":"B"}}
        """)
        XCTAssertEqual(records.map(\.levels), [[0], [0], [2], [3], [1], []])
        XCTAssertEqual(IndoorViewModel.floorValues(in: records), [0, 1, 2], "a jet bridge's level is no floor")
        let rows = IndoorViewModel.mappedPlaces(in: records, isAirport: true)
        XCTAssertEqual(rows.map(\.category), [.baggage, .security, .security])
        XCTAssertEqual(rows.map(\.floors), [[0], [2], []])
        XCTAssertEqual(rows.last?.name, "Security Checkpoint B")
    }

    /// Only at JFK, LGA and EWR is an inferred gate floor a guess. Every gate keeps its floor in
    /// the plan's floor list; elsewhere (MCO, PHL) nothing changes. Scripts/test_indoor_nyc_airports.py
    /// checks the same fixture against the bundle script's floor list.
    func testInferredGateFloorsAreGuessesOnlyAtNYCAirports() throws {
        let gates = try features("""
        {"type":"node","id":1,"lat":40.645,"lon":-73.78,"tags":{"aeroway":"gate","ref":"B22","level":"3","level:inferred":"ways"}},
        {"type":"node","id":2,"lat":40.7735,"lon":-73.87,"tags":{"aeroway":"gate","ref":"C1","level":"2","level:inferred":"gates"}},
        {"type":"node","id":3,"lat":40.69,"lon":-74.18,"tags":{"aeroway":"gate","ref":"A1","level":"1","level:inferred":"outline"}},
        {"type":"node","id":4,"lat":40.645,"lon":-73.78,"tags":{"aeroway":"gate","ref":"B23","level":"1"}},
        {"type":"node","id":5,"lat":28.43,"lon":-81.31,"tags":{"aeroway":"gate","ref":"1","level":"2","level:inferred":"ways"}},
        {"type":"node","id":6,"lat":39.877,"lon":-75.24,"tags":{"aeroway":"gate","ref":"C16","level":"2","level:inferred":"gates"}},
        {"type":"way","id":7,"tags":{"aeroway":"gate","ref":"B24","level":"3","level:inferred":"ways"},
         "geometry":[{"lat":40.645,"lon":-73.78},{"lat":40.645,"lon":-73.7799}]}
        """)
        XCTAssertEqual(gates.map(\.levels), [[3], [2], [1], [1], [2], [2], [3]], "no inferred floor is dropped")
        XCTAssertEqual(gates.map(\.floorIsGuess), [true, true, true, false, false, false, true])
        XCTAssertEqual(IndoorViewModel.floorValues(in: gates), [1, 2, 3])
        XCTAssertEqual(IndoorViewModel.floorValues(in: Array(gates[4...5])), [2], "MCO and PHL keep their gate floors")

        let rows = IndoorViewModel.airportGates(in: gates)
        XCTAssertEqual(rows.map(\.name), ["B22", "C1", "A1", "B23", "Gate 1", "C16", "B24"])
        XCTAssertEqual(rows.map(\.floors), [[3], [2], [1], [1], [2], [2], [3]])
        XCTAssertEqual(rows.map(\.floorIsGuess), [true, true, true, false, false, false, true])

        // A gate mapped twice keeps its reported floor and drops its twin's guess.
        let twins = try features("""
        {"type":"node","id":1,"lat":40.645,"lon":-73.78,"tags":{"aeroway":"gate","ref":"B22","level":"3","level:inferred":"ways"}},
        {"type":"node","id":2,"lat":40.6451,"lon":-73.78,"tags":{"aeroway":"gate","ref":"B22","level":"1"}}
        """)
        let twin = try XCTUnwrap(IndoorViewModel.airportGates(in: twins).first)
        XCTAssertEqual(IndoorViewModel.airportGates(in: twins).count, 1)
        XCTAssertEqual(twin.floors, [1])
        XCTAssertFalse(twin.floorIsGuess)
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
                let url = try XCTUnwrap(IndoorMapService.bundledURL(for: .init(row: row, column: column)))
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
        XCTAssertFalse(model.isNearAirport)
        XCTAssertTrue(model.groundContent(isDark: false).places.isEmpty)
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
        "BOS": (42.358, -71.033, 42.372, -71.013), "TPA": (27.970, -82.544, 27.988, -82.526),
        "DEN": (39.845, -104.684, 39.866, -104.662), "SEA": (47.436, -122.307, 47.451, -122.294),
        "MSP": (44.870, -93.230, 44.893, -93.193), "IAH": (29.982, -95.355, 29.992, -95.329),
    ]

    private func features(_ code: String) throws -> [IndoorFeature] {
        let (s, w, n, e) = try XCTUnwrap(boxes[code])
        let first = IndoorMapService.Cell(.init(latitude: s, longitude: w)), last = IndoorMapService.Cell(.init(latitude: n, longitude: e))
        var all: [IndoorFeature] = [], seen = Set<Int64>()
        for row in first.row...last.row {
            for column in first.column...last.column {
                let url = try XCTUnwrap(IndoorMapService.bundledURL(for: .init(row: row, column: column)),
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
    /// Mapbox gives one centre per building; for a concave terminal it falls outside the outline
    /// (JFK Terminal 4's vertex mean is 108 m out). Every bundled terminal outline must count its
    /// own centre, however it's taken, as covered.
    func testEveryTerminalOutlineCoversItsOwnCentre() throws {
        var checked = 0
        for code in boxes.keys.sorted() {
            for terminal in try features(code) where terminal.kind == .footprint && terminal.subtype == "terminal" && terminal.coordinates.count >= 4 {
                let ring = terminal.coordinates
                let lats = ring.map(\.latitude), lons = ring.map(\.longitude)
                let box = CLLocationCoordinate2D(latitude: (lats.min()! + lats.max()!) / 2, longitude: (lons.min()! + lons.max()!) / 2)
                for (how, centre) in [("vertex mean", terminal.centroid), ("box centre", box)] {
                    XCTAssertTrue(IndoorViewModel.mapboxCovers(structureCenter: centre, boundary: ring),
                                  "\(code) \(terminal.name ?? "?") (\(terminal.id)): its \(how)")
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThan(checked, 100)
    }

    /// JFK Terminal 4's centre is outside its walls, Terminal 5's is 500 m north: each Mapbox
    /// building is given to its own terminal, and only to it.
    /// MCO's 110 gates all have inferred floors: they keep them, and its floor list is the
    /// same as before NYC's rule (Scripts/test_indoor_nyc_airports.py checks the same list).
    /// JFK's 31 inferred gate floors are guesses but still count toward its floors.
    func testInferredGateFloorsOnlyBecomeGuessesAtNYCAirports() throws {
        for (code, inferredCount, floorsListed, guess) in [("MCO", 110, [0.0, 2, 6], false), ("JFK", 31, [0.0, 1, 2, 3], true)] {
            let (s, w, n, e) = try XCTUnwrap(boxes[code])
            let first = IndoorMapService.Cell(.init(latitude: s, longitude: w)), last = IndoorMapService.Cell(.init(latitude: n, longitude: e))
            var inferred: [Int64: [String: String]] = [:]
            for row in first.row...last.row {
                for column in first.column...last.column {
                    let url = try XCTUnwrap(IndoorMapService.bundledURL(for: .init(row: row, column: column)))
                    for element in try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url)).elements {
                        guard let tags = element.tags, tags["aeroway"] == "gate", tags["level:inferred"] != nil,
                              let lat = element.lat, let lon = element.lon, s...n ~= lat, w...e ~= lon else { continue }
                        inferred[element.id] = tags
                    }
                }
            }
            XCTAssertEqual(inferred.count, inferredCount, code)
            let all = try features(code)
            let gates = all.filter { $0.kind == .gate && inferred[$0.id] != nil }
            XCTAssertEqual(gates.count, inferredCount, code)
            for gate in gates {
                let tags = try XCTUnwrap(inferred[gate.id])
                let mapped = IndoorMapParsing.levels(from: tags["level"]) + IndoorMapParsing.levels(from: tags["repeat_on"])
                XCTAssertEqual(gate.levels, Array(Set(mapped)).sorted(), "\(code) gate \(gate.id)")
                XCTAssertFalse(gate.levels.isEmpty, "\(code) gate \(gate.id)")
                XCTAssertEqual(gate.floorIsGuess, guess, "\(code) gate \(gate.id)")
            }
            XCTAssertEqual(IndoorViewModel.floorValues(in: all), floorsListed, code)
        }
    }

    func testJFKTerminalsEachTakeTheirOwnMapboxBuilding() throws {
        let all = try features("JFK")
        let buildings = all.filter { $0.kind == .footprint && $0.coordinates.count >= 4 }
        let t4 = try XCTUnwrap(buildings.first { $0.id == 2276480700 }, "Terminal 4's outline")
        let t5 = try XCTUnwrap(buildings.first { $0.id == 284907689 }, "Terminal 5's outline")
        XCTAssertFalse(IndoorViewModel.contains(t4.coordinates, t4.centroid), "the case this guards: centre outside the walls")
        XCTAssertEqual(IndoorViewModel.outline(coveredByStructureAt: t4.centroid, among: buildings), t4.id)
        // Terminal 5 is mapped twice (this way, and multipolygon 9077350): either outline is Terminal 5.
        let t5Outline = try XCTUnwrap(IndoorViewModel.outline(coveredByStructureAt: t5.centroid, among: buildings))
        XCTAssertNotEqual(t5Outline, t4.id)
        XCTAssertEqual(buildings.first { $0.id == t5Outline }?.name, "Terminal 5")
        XCTAssertFalse(IndoorViewModel.mapboxCovers(structureCenter: t5.centroid, boundary: t4.coordinates))
    }

    /// Every bundled cell an airport's ground places can show over was built with the airport
    /// query, so none of them asks Overpass again on the first visit.
    func testEveryCellNearAnAirportAnswersTheAirportQuery() throws {
        var checked = 0
        for airport in KnownVenue.bundled where airport.isAirport {
            let reach = airport.radius + IndoorViewModel.groundReach
            let dLat = reach / 111_320, dLon = reach / (111_320 * cos(airport.center.latitude * .pi / 180))
            let low = IndoorMapService.Cell(.init(latitude: airport.center.latitude - dLat, longitude: airport.center.longitude - dLon))
            let high = IndoorMapService.Cell(.init(latitude: airport.center.latitude + dLat, longitude: airport.center.longitude + dLon))
            for row in low.row...high.row {
                for column in low.column...high.column {
                    guard let url = IndoorMapService.bundledURL(for: .init(row: row, column: column)) else { continue }
                    let response = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(contentsOf: url))
                    XCTAssertEqual(response.landside, true, "\(airport.shortName) cell \(row),\(column)")
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThan(checked, 150)
    }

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
        // And the other way round: the script asks for nothing the app doesn't, but for the ways a gate stands on.
        let body = try XCTUnwrap(source.range(of: "def query(box").map { source[$0.upperBound...] })
        let text = String(body[..<(body.range(of: "\ndef ")?.lowerBound ?? body.endIndex)])
        let regex = try NSRegularExpression(pattern: #"(?:node|way|rel|nwr)\[[^;]*\(\{b\}\)"#)
        let asked = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { String(text[Range($0.range, in: text)!]) }
        XCTAssertGreaterThanOrEqual(asked.count, clauses.count)
        for clause in asked where clause != "node[aeroway=gate]({b})" {
            XCTAssertTrue(query.contains(clause), clause)
        }
        XCTAssertFalse(IndoorMapService.overpassQuery(box: "{b}", includesLandside: false).contains("car_rental"))
    }

    /// The app corrects the same floors as the build script, so a cell fetched live from Overpass
    /// (no CDN copy) doesn't put DEN C31 or ORD L28 on the wrong floor.
    func testLevelFixesMatchTheBundleScriptAndApplyToLiveAnswers() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Scripts/fetch_indoor_venues.py")
        let source = try String(contentsOf: script, encoding: .utf8)
        let block = try XCTUnwrap(source.range(of: "LEVEL_FIXES = {").map { source[$0.upperBound...] })
        let body = block[..<(block.range(of: "\n}")?.lowerBound ?? block.endIndex)]
        let regex = try NSRegularExpression(pattern: #"\("(\w+)",\s*(\d+)\):\s*"([^"]+)""#)
        let text = String(body)
        var scriptFixes: [String: String] = [:]
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            let part = { (i: Int) in String(text[Range(match.range(at: i), in: text)!]) }
            scriptFixes["\(part(1))/\(part(2))"] = part(3)
        }
        XCTAssertFalse(scriptFixes.isEmpty)
        XCTAssertEqual(scriptFixes, OverpassIndoorResponse.Element.levelFixes)

        let live = #"{"elements":[{"type":"node","id":2412802669,"lat":39.85,"lon":-104.67,"tags":{"aeroway":"gate","ref":"C31","level":"2"}},{"type":"node","id":13522893199,"lat":41.98,"lon":-87.9,"tags":{"aeroway":"gate","ref":"L28","level":"0"}},{"type":"node","id":7,"lat":0,"lon":0,"tags":{"aeroway":"gate","ref":"C30","level":"2"}}]}"#
        let response = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(live.utf8))
        let levels = Dictionary(uniqueKeysWithValues: response.elements.map { ($0.id, $0.tags?["level"]) })
        XCTAssertEqual(levels[2412802669], "1")
        XCTAssertEqual(levels[13522893199], "1")
        XCTAssertEqual(levels[7], "2", "other elements are untouched")
    }
}

/// Lima's old terminal, shut in June 2025, is still in OpenStreetMap: a live answer drops it as the built cells do.
@MainActor
final class ClosedTerminalTests: XCTestCase {
    private var cacheFolder: URL!
    private static let live = #"""
    {"elements":[
    {"type":"node","id":17,"lat":-12.0241,"lon":-77.1086,"tags":{"aeroway":"gate","ref":"17","level":"1"}},
    {"type":"node","id":15,"lat":-12.0232,"lon":-77.1091,"tags":{"aeroway":"gate","ref":"15"}},
    {"type":"node","id":5,"lat":-12.0297,"lon":-77.1187,"tags":{"aeroway":"gate","ref":"D5","level":"2"}},
    {"type":"node","id":9,"lat":-12.0241,"lon":-77.1086,"tags":{"highway":"bus_stop","name":"Aeropuerto"}}]}
    """#

    override func setUp() {
        super.setUp()
        cacheFolder = FileManager.default.temporaryDirectory.appendingPathComponent("IndoorTests-\(UUID().uuidString)")
        IndoorMapService.cacheDirectoryOverride = cacheFolder
        IndoorMapService.usesManifest = false
        IndoorMapService.bundledFromAppOnly = true
        StubURLProtocol.reset()
    }

    override func tearDown() {
        IndoorMapService.cacheDirectoryOverride = nil
        IndoorMapService.bundledFromAppOnly = false
        StubURLProtocol.reset()
        try? FileManager.default.removeItem(at: cacheFolder)
        super.tearDown()
    }

    func testALiveAnswerDropsTheClosedTerminalsGates() throws {
        let features = try JSONDecoder().decode(OverpassIndoorResponse.self, from: Data(Self.live.utf8)).features
        XCTAssertEqual(Set(features.map(\.id)), [5, 9], "old gates 17 and 15 (no floor) go; the new gate and the bus stop stay")
        let hood = IndoorViewModel.makeNeighbourhood(from: features, revision: 0)
        XCTAssertEqual(hood.gates.map(\.gate.name), ["D5"])
    }

    /// The venue's data isn't on the CDN: straight from Overpass to the directory.
    func testLimasDirectoryFromOverpassHasOnlyTheNewTerminal() async throws {
        StubURLProtocol.respond = { $0.url?.absoluteString.contains("interpreter") == true ? Self.live : nil }
        let lima = try XCTUnwrap(KnownVenue.bundled.first { $0.shortName == "LIM" })
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        model.cameraChanged(center: lima.center, distance: 500)
        let deadline = Date().addingTimeInterval(8)
        while model.directoryPOIs.count < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(StubURLProtocol.requests.contains { $0.url?.absoluteString.contains("interpreter") == true })
        XCTAssertEqual(model.directoryPOIs.filter { $0.category == .gate }.map(\.name), ["D5"])
        XCTAssertTrue(model.directoryPOIs.contains { $0.name.contains("Aeropuerto") }, "\(model.directoryPOIs.map(\.name))")
    }

    func testTheClosedTerminalsMatchTheScripts() throws {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Scripts/fetch_indoor_venues.py")
        let source = try String(contentsOf: script, encoding: .utf8)
        let line = try XCTUnwrap(source.split(separator: "\n").first { $0.hasPrefix("CLOSED = ") })
        let numbers = line.matches(of: /-?\d+\.\d+/).compactMap { Double($0.output) }
        XCTAssertEqual(numbers, OverpassIndoorResponse.closedTerminals.flatMap { $0 })
    }
}

/// How the service decides a cell is complete for an airport, and upgrades one that isn't.
final class IndoorLandsideLoadingTests: XCTestCase {
    private var cacheFolder: URL!

    override func setUp() {
        super.setUp()
        // Saved cells go to a folder of this test's own: a copy the app saved on this simulator,
        // or another test's, can't decide what it reads.
        cacheFolder = FileManager.default.temporaryDirectory.appendingPathComponent("IndoorTests-\(UUID().uuidString)")
        IndoorMapService.cacheDirectoryOverride = cacheFolder
        IndoorMapService.usesManifest = false
    }

    override func tearDown() {
        IndoorMapService.cacheDirectoryOverride = nil
        IndoorMapService.usesManifest = false
        try? FileManager.default.removeItem(at: cacheFolder)
        super.tearDown()
    }

    /// A rebuilt JFK cell with gates and terminal walls but no garage or station in it: it
    /// answers the airport query all the same, so nothing is asked of Overpass.
    func testBundledCellWithoutGroundPlacesIsComplete() async {
        // The bundle's copy, not one a run of the app saved on this simulator.
        for flag in [true, false] {
            if let url = IndoorMapService.cacheURL(for: IndoorMapService.Cell(row: 6772, column: -12297), answersLandside: flag) {
                try? FileManager.default.removeItem(at: url)
            }
        }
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
            if request.url?.host?.hasSuffix("kovamaps.com") == true {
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

    /// Loads of one cell at the same time: whoever joins a running load sees its result already
    /// in the cache, and one wanting the airport's surroundings that joins an indoor-only load
    /// goes on to ask for them itself. Whichever starts first, both come back complete.
    func testOverlappingLoadsSeeTheCommittedResult() async {
        let cell = IndoorMapService.Cell(row: 2, column: 2)
        StubURLProtocol.reset()
        StubURLProtocol.respond = { request in
            // No CDN copy: both go to Overpass.
            if request.url?.host?.hasSuffix("kovamaps.com") == true { return nil }
            return #"{"elements":[{"type":"node","id":7,"lat":0.015,"lon":0.015,"tags":{"shop":"gift","name":"Hudson","level":"1"}},{"type":"node","id":8,"lat":0.016,"lon":0.016,"tags":{"amenity":"taxi","name":"Taxi"}}]}"#
        }
        let service = IndoorMapService(session: StubURLProtocol.session())
        async let indoor = service.load(cell)
        async let airport = service.load(cell, includesLandside: true)
        let (indoorLoaded, airportLoaded) = await (indoor, airport)
        XCTAssertTrue(indoorLoaded)
        XCTAssertTrue(airportLoaded)
        let complete = await service.hasLoaded(cell, includesLandside: true)
        XCTAssertTrue(complete)

        // Two indoor-only loads at once: one Overpass request between them.
        let other = IndoorMapService.Cell(row: 4, column: 4)
        StubURLProtocol.reset()
        StubURLProtocol.respond = { request in
            request.url?.host?.hasSuffix("kovamaps.com") == true ? nil
                : #"{"elements":[{"type":"node","id":9,"lat":0.027,"lon":0.027,"tags":{"shop":"gift","name":"Hudson","level":"1"}}]}"#
        }
        async let first = service.load(other)
        async let second = service.load(other)
        let (firstLoaded, secondLoaded) = await (first, second)
        XCTAssertTrue(firstLoaded)
        XCTAssertTrue(secondLoaded)
        XCTAssertEqual(StubURLProtocol.requests.filter { $0.url?.host?.hasSuffix("kovamaps.com") != true }.count, 1)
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
            request.url?.host?.hasSuffix("kovamaps.com") == true ? nil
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
            request.url?.host?.hasSuffix("kovamaps.com") == true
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
        configuration.protocolClasses = [StubURLProtocol.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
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
    private var cacheFolder: URL!

    override func setUp() {
        super.setUp()
        // Saved cells go to a folder of this test's own: a copy the app saved on this simulator,
        // or another test's, can't decide what it reads.
        cacheFolder = FileManager.default.temporaryDirectory.appendingPathComponent("IndoorTests-\(UUID().uuidString)")
        IndoorMapService.cacheDirectoryOverride = cacheFolder
        IndoorMapService.usesManifest = false
    }

    override func tearDown() {
        IndoorMapService.cacheDirectoryOverride = nil
        IndoorMapService.usesManifest = false
        try? FileManager.default.removeItem(at: cacheFolder)
        super.tearDown()
    }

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
        XCTAssertTrue(model.groundPlaces.contains { $0.name == "Orange Parking Garage" }, "the neighbour's ground places")
        XCTAssertFalse(model.nearbyGates.isEmpty, "and its gates")
        // End the load (its retries would otherwise keep calling the shared stub).
        model.cameraChanged(center: .init(latitude: 40.6580, longitude: -73.7850), distance: 5_000)
    }

    /// A directory row in Terminal 4 picked while Terminal 5 shows: once the flight there makes
    /// Terminal 4 the venue, it opens on the row's floor, not its default one. (Terminal 4, as
    /// since the November 2026 refresh OSM maps Terminal 5's places on one floor.)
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
        // Learn Terminal 4's floors and its default.
        model.cameraChanged(center: t4, distance: 300)
        try await wait { model.venueName == "Terminal 4" && model.selectedLevel != nil }
        let floors = model.levels.map(\.value)
        let standard = try XCTUnwrap(model.selectedLevel)
        let other = try XCTUnwrap(floors.first { $0 != standard }, "Terminal 4 has more than one floor")
        // Over Terminal 5, pick a Terminal 4 place on the other floor, then fly there.
        model.cameraChanged(center: t5, distance: 300)
        try await wait { model.venueName == "Terminal 5" }
        model.focus(on: IndoorPOI(id: "x", name: "Somewhere", category: .shop, level: other, coordinate: t4))
        model.cameraChanged(center: t4, distance: 300)
        try await wait { model.venueName == "Terminal 4" && model.selectedLevel == other }
        XCTAssertEqual(model.selectedLevel, other)
        model.cameraChanged(center: t4, distance: 5_000)
    }

    /// A gate drawn on a pier 30 m outside Terminal 4's outline (many floor-tagged bundled gates
    /// sit outside every outline): tapping it switches floor, whether Terminal 4 is showing or the
    /// tap comes from Terminal 5.
    func testDirectoryTapOnAPierGateSwitchesFloor() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in #"{"elements":[]}"# }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let t4 = CLLocationCoordinate2D(latitude: 40.64164, longitude: -73.78087)
        let t5 = CLLocationCoordinate2D(latitude: 40.64646, longitude: -73.77686)
        let pier = CLLocationCoordinate2D(latitude: 40.642653, longitude: -73.784918)   // west tip + 30 m
        func wait(until done: @escaping () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while !done(), Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        }
        model.cameraChanged(center: t4, distance: 300)
        try await wait { model.venueName == "Terminal 4" && model.selectedLevel != nil }
        let standard = try XCTUnwrap(model.selectedLevel)
        let other = try XCTUnwrap(model.levels.map(\.value).first { $0 != standard })
        let gate = IndoorPOI(id: "gate:1", name: "Gate 99", category: .gate, level: other, coordinate: pier)
        // Terminal 4 showing: switches at once.
        model.focus(on: gate)
        XCTAssertEqual(model.selectedLevel, other)
        // From Terminal 5: switches once the camera lands on the gate.
        model.cameraChanged(center: t5, distance: 300)
        try await wait { model.venueName == "Terminal 5" }
        model.focus(on: gate)
        model.cameraChanged(center: pier, distance: 300)
        try await wait { model.venueName == "Terminal 4" && model.selectedLevel == other }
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
        // On the plan once, as a gate tag on its floor.
        let tags = model.planContent(isDark: false).places.filter { $0.properties?["name"]??.string == "B22" }
        XCTAssertEqual(tags.count, 1)
        XCTAssertEqual(tags.first?.properties?["floors"]??.string, ",1,")
        XCTAssertEqual(tags.first?.properties?["gate"]??.boolean, true)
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

/// Round 3 of the airport review: one plan per building, Mapbox's floor from the directory,
/// labels that say which curb is which, and the neighbourhood worked out once.
@MainActor
final class AirportPlanOwnershipTests: XCTestCase {
    private var cacheFolder: URL!

    override func setUp() {
        super.setUp()
        // Saved cells go to a folder of this test's own: a copy the app saved on this simulator,
        // or another test's, can't decide what it reads.
        cacheFolder = FileManager.default.temporaryDirectory.appendingPathComponent("IndoorTests-\(UUID().uuidString)")
        IndoorMapService.cacheDirectoryOverride = cacheFolder
        IndoorMapService.usesManifest = false
    }

    override func tearDown() {
        IndoorMapService.cacheDirectoryOverride = nil
        IndoorMapService.usesManifest = false
        try? FileManager.default.removeItem(at: cacheFolder)
        super.tearDown()
    }

    private func square(_ id: Int64, latitude: Double, longitude: Double, size: Double = 0.002,
                        subtype: String? = "terminal", name: String? = nil) -> IndoorFeature {
        let ring = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (1.0, 0.0), (0.0, 0.0)].map {
            CLLocationCoordinate2D(latitude: latitude + $0.0 * size, longitude: longitude + $0.1 * size)
        }
        return IndoorFeature(id: id, kind: .footprint, name: name, levels: [], coordinates: ring, isArea: true, subtype: subtype)
    }

    /// A U-shaped terminal: its centre is in the courtyard, outside its walls, but it's still the
    /// building Mapbox means.
    func testConcaveTerminalOwnsTheCentreInItsCourtyard() {
        let u = [(0.0, 0.0), (0.0, 3.0), (3.0, 3.0), (3.0, 2.0), (1.0, 2.0), (1.0, 1.0), (3.0, 1.0), (3.0, 0.0), (0.0, 0.0)]
            .map { CLLocationCoordinate2D(latitude: 40.64 + $0.0 * 0.002, longitude: -73.78 + $0.1 * 0.002) }
        // In the courtyard, 85 m from the nearest wall: outside the walls by more than the 60 m slack.
        let courtyard = CLLocationCoordinate2D(latitude: 40.644, longitude: -73.777)
        XCTAssertFalse(IndoorViewModel.contains(u, courtyard))
        XCTAssertTrue(IndoorViewModel.mapboxCovers(structureCenter: courtyard, boundary: u))
        let terminal = IndoorFeature(id: 4, kind: .footprint, name: "Terminal 4", levels: [], coordinates: u, isArea: true, subtype: "terminal")
        XCTAssertEqual(IndoorViewModel.outline(coveredByStructureAt: courtyard, among: [terminal]), 4)
    }

    /// Two concourses wall to wall, and Mapbox maps only one: its centre is inside that one and
    /// 20 m from the other's wall. Only the mapped one hands its plan over.
    func testMapboxBuildingGoesToOneOfTwoAdjacentConcourses() {
        let a = square(1, latitude: 33.64, longitude: -84.44)
        let b = square(2, latitude: 33.64, longitude: -84.438)
        let centre = CLLocationCoordinate2D(latitude: 33.641, longitude: -84.4382)
        XCTAssertTrue(IndoorViewModel.mapboxCovers(structureCenter: centre, boundary: b.coordinates), "near B's wall")
        XCTAssertEqual(IndoorViewModel.outline(coveredByStructureAt: centre, among: [a, b]), 1)
        // A station hall over the terminal's centre doesn't take the terminal's Mapbox building.
        let hall = square(3, latitude: 33.6409, longitude: -84.4383, size: 0.0003, subtype: "station")
        XCTAssertEqual(IndoorViewModel.outline(coveredByStructureAt: centre, among: [a, b, hall]), 1)
        XCTAssertNil(IndoorViewModel.outline(coveredByStructureAt: .init(latitude: 33.65, longitude: -84.44), among: [a, b]))
    }

    func testDirectoryTapChoosesMapboxsFloorInThePlacesBuilding() {
        let t4 = MapboxIndoorStructure(id: "t4", name: "JFK Terminal 4", center: .init(latitude: 40.6441, longitude: -73.7822))
        let t5 = MapboxIndoorStructure(id: "t5", name: "JFK Terminal 5", center: .init(latitude: 40.6465, longitude: -73.7769))
        func floor(_ id: String, _ name: String, _ structure: String, z: Int, isDefault: Bool = false) -> MapboxIndoorFloor {
            MapboxIndoorFloor(id: id, name: name, description: "", structureIDs: [structure], zIndex: z,
                              isDefault: isDefault, connectedFloorIDs: [], conflictedFloorIDs: [])
        }
        let floors = [floor("t4-1", "1", "t4", z: 0, isDefault: true), floor("t4-4", "4", "t4", z: 1),
                      floor("t5-1", "1", "t5", z: 0, isDefault: true), floor("t5-2", "2", "t5", z: 1)]
        let model = MapboxIndoorViewModel()
        model.update(floors: floors, structures: [t4, t5], center: t4.center)
        XCTAssertEqual(model.selectedLevel, 1)
        // A Terminal 4 shop on level 4, tapped while Terminal 4 shows: it switches at once.
        model.focus(at: .init(latitude: 40.6442, longitude: -73.7820), floors: [4])
        XCTAssertEqual(model.selectedLevel, 4)
        // A Terminal 5 gate on level 2: Terminal 5 opens on it once the camera gets there.
        model.focus(at: .init(latitude: 40.6466, longitude: -73.7768), floors: [2])
        model.update(floors: floors, structures: [t4, t5], center: t5.center)
        XCTAssertEqual(model.selectedLevel, 2)
        // A floor Mapbox doesn't have leaves the building as it was.
        model.focus(at: t5.center, floors: [7])
        XCTAssertEqual(model.selectedLevel, 2)
    }

    func testDirectoryTapWaitsForTheBuildingsTiles() {
        let t5 = MapboxIndoorStructure(id: "t5", name: "JFK Terminal 5", center: .init(latitude: 40.6465, longitude: -73.7769))
        let floors = [MapboxIndoorFloor(id: "t5-1", name: "1", description: "", structureIDs: ["t5"], zIndex: 0,
                                        isDefault: true, connectedFloorIDs: [], conflictedFloorIDs: []),
                      MapboxIndoorFloor(id: "t5-3", name: "3", description: "", structureIDs: ["t5"], zIndex: 2,
                                        isDefault: false, connectedFloorIDs: [], conflictedFloorIDs: [])]
        let model = MapboxIndoorViewModel()
        model.focus(at: t5.center, floors: [3])   // nothing loaded yet
        model.update(floors: floors, structures: [t5], center: t5.center)
        XCTAssertEqual(model.selectedLevel, 3)
    }

    func testCurbLabelsDropTheTerminalTheyStandBeside() {
        let terminal = square(4, latitude: 40.6435, longitude: -73.7835, name: "Terminal 4")
        let curb = CLLocationCoordinate2D(latitude: 40.6434, longitude: -73.7830)
        XCTAssertEqual(IndoorViewModel.shortLabel("Terminal 4 Pick-Up B", at: curb, terminals: [terminal]), "Pick-Up B")
        XCTAssertEqual(IndoorViewModel.shortLabel("Terminal 4 - taxi", at: curb, terminals: [terminal]), "Taxi")
        XCTAssertNil(IndoorViewModel.shortLabel("Terminal 40 Garage", at: curb, terminals: [terminal]))
        XCTAssertNil(IndoorViewModel.shortLabel("Terminal 4", at: curb, terminals: [terminal]), "never down to nothing")
        XCTAssertNil(IndoorViewModel.shortLabel("Terminal 4 Pick-Up B", at: .init(latitude: 40.66, longitude: -73.7830),
                                                terminals: [terminal]), "far from Terminal 4 the name says where")
        let places = IndoorViewModel.groundPlaces(in: [terminal, IndoorFeature(
            id: 9, kind: .landside, name: "Terminal 4 Pick-Up B", levels: [], coordinates: [curb], isArea: false, subtype: "pickup")])
        XCTAssertEqual(places.map(\.mapLabel), ["Pick-Up B"])
        XCTAssertEqual(places.map(\.name), ["Terminal 4 Pick-Up B"], "the directory keeps the full name")
    }

    /// Offline, with an indoor-only download saved over a bundled airport cell: the bundle's
    /// complete copy (garages, stations) is the one used.
    func testBundledAirportCellBeatsASavedIndoorOnlyCopy() throws {
        let cell = IndoorMapService.Cell(row: 6772, column: -12297)
        let bundled = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertTrue(bundled.answersLandside)
        let plain = try XCTUnwrap(IndoorMapService.cacheURL(for: cell, answersLandside: false))
        defer { try? FileManager.default.removeItem(at: plain) }
        try FileManager.default.createDirectory(at: plain.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"{"elements":[{"type":"node","id":1,"lat":40.64,"lon":-73.78,"tags":{"shop":"books","level":"1","name":"Only"}}]}"#.utf8)
            .write(to: plain)
        XCTAssertTrue(FileManager.default.fileExists(atPath: plain.path), "the saved copy is there")
        let stored = try XCTUnwrap(IndoorMapService.stored(cell))
        XCTAssertTrue(stored.answersLandside)
        XCTAssertEqual(stored.features.count, bundled.features.count)
        XCTAssertFalse(stored.features.contains { $0.name == "Only" }, "the saved indoor-only shop isn't what's read")
    }

    /// The tapped gate is on a pier far from its terminal's centre, nearer the next concourse's;
    /// the next concourse's tiles arrive first. Its own building, by our outlines, gets the floor.
    func testDirectoryTapWaitsForItsOwnBuildingNotTheNearestOne() {
        let concourseB = MapboxIndoorStructure(id: "b", name: "ATL Concourse B", center: .init(latitude: 33.6400, longitude: -84.4300))
        let concourseC = MapboxIndoorStructure(id: "c", name: "ATL Concourse C", center: .init(latitude: 33.6400, longitude: -84.4260))
        func floor(_ id: String, _ name: String, _ structure: String, z: Int, isDefault: Bool = false) -> MapboxIndoorFloor {
            MapboxIndoorFloor(id: id, name: name, description: "", structureIDs: [structure], zIndex: z,
                              isDefault: isDefault, connectedFloorIDs: [], conflictedFloorIDs: [])
        }
        let gate = CLLocationCoordinate2D(latitude: 33.6400, longitude: -84.4274)   // 130 m from C's centre, 240 m from B's
        let model = MapboxIndoorViewModel()
        model.focus(at: gate, floors: [2], match: { $0.center.longitude < -84.428 ? .exact : nil })   // our outline says: B
        // C arrives first, with a floor 2 of its own: not the gate's building, so nothing changes.
        model.update(floors: [floor("c-1", "1", "c", z: 0, isDefault: true), floor("c-2", "2", "c", z: 1)],
                     structures: [concourseC], center: concourseC.center)
        XCTAssertEqual(model.selectedLevel, 1)
        // B arrives: its floor 2 is chosen.
        let all = [floor("b-1", "1", "b", z: 0, isDefault: true), floor("b-2", "2", "b", z: 1),
                   floor("c-1", "1", "c", z: 0, isDefault: true), floor("c-2", "2", "c", z: 1)]
        model.update(floors: all, structures: [concourseB, concourseC], center: concourseB.center)
        XCTAssertEqual(model.selectedLevel, 2)
        model.update(floors: all, structures: [concourseB, concourseC], center: concourseC.center)
        XCTAssertEqual(model.selectedLevel, 1, "Concourse C left as it was")
        // The camera lands on the gate, nearer C's centre than B's: B's floors still show and are picked.
        model.update(floors: all, structures: [concourseB, concourseC], center: gate)
        XCTAssertEqual(model.selectedLevel, 2)
        XCTAssertEqual(model.levels.map(\.value), [1, 2])
        XCTAssertEqual(model.visibleFloorIDs, ["b-2", "c-1"])
        // Away from the gate again: the nearest building, as usual, and the anchor is let go.
        model.update(floors: all, structures: [concourseB, concourseC], center: concourseC.center)
        XCTAssertEqual(model.selectedLevel, 1)
        model.update(floors: all, structures: [concourseB, concourseC], center: gate)
        XCTAssertEqual(model.selectedLevel, 1, "C is nearest once the tap is done with")
    }

    /// One provisional choice per tap: a second touching part loading nearer doesn't take over,
    /// and the row's own building arriving gives the first part its floor back. Leaving the row
    /// after arriving ends the wait before a building on that same report can switch floors.
    func testOneProvisionalChoicePerTapAndLeavingEndsIt() {
        func floor(_ id: String, _ name: String, _ structure: String, z: Int, isDefault: Bool = false) -> MapboxIndoorFloor {
            MapboxIndoorFloor(id: id, name: name, description: "", structureIDs: [structure], zIndex: z,
                              isDefault: isDefault, connectedFloorIDs: [], conflictedFloorIDs: [])
        }
        let row = CLLocationCoordinate2D(latitude: 40.77307, longitude: -73.86832)
        let first = MapboxIndoorStructure(id: "p1", name: "Headhouse", center: .init(latitude: 40.7730, longitude: -73.8721))
        let second = MapboxIndoorStructure(id: "p2", name: "Bridge", center: .init(latitude: 40.7734, longitude: -73.8703))
        let own = MapboxIndoorStructure(id: "e", name: "Eastern Concourse", center: .init(latitude: 40.7738, longitude: -73.8689))
        let match: @Sendable (MapboxIndoorStructure) -> MapboxBuildingMatch? = { $0.id == "e" ? .exact : .part }
        let floors1 = [floor("p1-1", "1", "p1", z: 0, isDefault: true), floor("p1-2", "2", "p1", z: 1)]
        let floors2 = [floor("p2-1", "1", "p2", z: 0, isDefault: true), floor("p2-2", "2", "p2", z: 1)]
        let floorsE = [floor("e-1", "1", "e", z: 0, isDefault: true), floor("e-2", "2", "e", z: 1)]
        let model = MapboxIndoorViewModel()
        model.update(floors: floors1, structures: [first], center: row)
        model.focus(at: row, floors: [2], match: match)
        XCTAssertEqual(model.selectedLevel, 2, "the first part's floor 2 meanwhile")
        // A nearer part loads: not chosen as well.
        model.update(floors: floors1 + floors2, structures: [first, second], center: row)
        XCTAssertEqual(model.visibleFloorIDs, ["p1-2", "p2-1"], "the second part left on its default")
        // The row's own building: it takes the floor, and the first part gets its default back.
        model.update(floors: floors1 + floors2 + floorsE, structures: [first, second, own], center: row)
        XCTAssertEqual(model.visibleFloorIDs, ["e-2", "p1-1", "p2-1"])

        // Arrive with only a part, leave, and the row's own building loads on that same report:
        // no switch behind the camera.
        let leaving = MapboxIndoorViewModel()
        leaving.update(floors: floors1, structures: [first], center: row)
        leaving.focus(at: row, floors: [2], match: match)
        leaving.update(floors: floors1 + floorsE, structures: [first, own], center: .init(latitude: 40.7800, longitude: -73.8600))
        leaving.update(floors: floors1 + floorsE, structures: [first, own], center: row)
        XCTAssertEqual(leaving.visibleFloorIDs, ["e-1", "p1-1"], "the concourse wasn't switched to floor 2")
        // Back over the headhouse later: its own default, not the floor the tap gave it.
        leaving.update(floors: floors1 + floorsE, structures: [first, own], center: first.center)
        XCTAssertEqual(leaving.selectedLevel, 1)

        // Another row picked before the first settles: the headhouse gets its floor back too.
        let replaced = MapboxIndoorViewModel()
        replaced.update(floors: floors1, structures: [first], center: row)
        replaced.focus(at: row, floors: [2], match: match)
        XCTAssertEqual(replaced.visibleFloorIDs, ["p1-2"])
        replaced.focus(at: .init(latitude: 40.7800, longitude: -73.8600), floors: [1], match: { _ in nil })
        XCTAssertEqual(replaced.visibleFloorIDs, ["p1-1"])

        // A floor picked by hand for another building: the headhouse still gets its own back.
        // Stopped 80 m short of the row, so the camera never arrives: leaving gives nothing back
        // by itself, and only the pick does.
        let elsewhere = MapboxIndoorViewModel()
        let nearRow = CLLocationCoordinate2D(latitude: row.latitude + 80 / 111_320, longitude: row.longitude)
        elsewhere.update(floors: floors1, structures: [first], center: nearRow)
        elsewhere.focus(at: row, floors: [2], match: { $0.id == "p1" ? .part : nil })
        XCTAssertEqual(elsewhere.selectedLevel, 2, "lent the row's floor")
        elsewhere.update(floors: floors1 + floorsE, structures: [first, own], center: .init(latitude: 40.7746, longitude: -73.8689))
        elsewhere.pickedLevel = 2
        XCTAssertEqual(elsewhere.visibleFloorIDs, ["e-2", "p1-1"])
        // A building the camera isn't over draws its default whatever was chosen for it, so only
        // going back over the headhouse shows whether the lent floor was given back.
        elsewhere.update(floors: floors1 + floorsE, structures: [first, own], center: first.center)
        XCTAssertEqual(elsewhere.selectedLevel, 1)

        // The flight stopped 80 m short and the wait ran out: given back on panning away.
        let interrupted = MapboxIndoorViewModel()
        interrupted.patience = 0
        let short = CLLocationCoordinate2D(latitude: row.latitude + 80 / 111_320, longitude: row.longitude)
        interrupted.update(floors: floors1, structures: [first], center: short)
        interrupted.focus(at: row, floors: [2], match: match)
        interrupted.update(floors: floors1, structures: [first], center: short)
        XCTAssertEqual(interrupted.visibleFloorIDs, ["p1-2"], "not switched under the camera")
        interrupted.update(floors: floors1, structures: [first], center: .init(latitude: 40.7800, longitude: -73.8600))
        XCTAssertEqual(interrupted.visibleFloorIDs, ["p1-1"])
    }

    /// A whole airport is often one chain of touching outlines: a part stops at two steps and is
    /// never another numbered terminal (LAX Terminal 7 never takes Terminal 1's or 6's floors).
    /// LGA's Eastern Concourse reaches its headhouse in two. JFK's Terminal 8, two rings 79 m
    /// apart, is one building.
    func testPartsStayInTheirTerminalAndRingsAreOneBuilding() async throws {
        let lax = await neighbourhood(around: .init(latitude: 33.9425, longitude: -118.4030))
        let t7 = try XCTUnwrap(lax.buildings.first { $0.id == 413226251 }, "LAX Terminal 7")
        let parts = IndoorViewModel.parts(of: t7, among: lax.buildings, touching: lax.touching)
        let others = lax.buildings.filter { parts.contains($0.id) }.compactMap(\.name)
            .filter { IndoorViewModel.terminalDesignation($0).map { $0 != "7" } ?? false }
        XCTAssertEqual(others, [], "parts of Terminal 7 named for another terminal")

        let lga = await neighbourhood(around: .init(latitude: 40.7735, longitude: -73.8705))
        let eastern = try XCTUnwrap(lga.buildings.first { $0.id == 633420347 })
        let headhouse = try XCTUnwrap(lga.buildings.first { $0.id == 644536343 })
        XCTAssertTrue(IndoorViewModel.parts(of: eastern, among: lga.buildings, touching: lga.touching).contains(headhouse.id))

        let jfk = await neighbourhood(around: .init(latitude: 40.6467, longitude: -73.7898))
        // The multipolygon's rings (relation 9077394; a ring's id is the relation's times 100 plus its index).
        let t8 = jfk.buildings.filter { $0.id / 100 == 9077394 }
        XCTAssertGreaterThanOrEqual(t8.count, 2, "Terminal 8's rings")
        for ring in t8 {
            XCTAssertTrue(Set(t8.map(\.id)).isSubset(of: jfk.sameBuilding[ring.id] ?? []), "every Terminal 8 ring is one building")
        }
        // EWR: the AirTrain's "Terminal A" station, 360 m from Terminal A, isn't Terminal A.
        let ewr = await neighbourhood(around: .init(latitude: 40.6880, longitude: -74.1820))
        if let station = ewr.buildings.first(where: { $0.id == 531252492 }),
           let terminal = ewr.buildings.first(where: { $0.id == 802991914 }) {
            XCTAssertFalse(ewr.sameBuilding[terminal.id, default: []].contains(station.id))
        }
        XCTAssertEqual(IndoorViewModel.terminalDesignation("Terminal 1.5"), "1.5")
        XCTAssertNil(IndoorViewModel.terminalDesignation("Tom Bradley International Terminal"))
    }

    /// The chain doesn't cross another terminal: Terminal 7 touches Terminal 6, which touches an
    /// unnamed concourse; neither is a part of Terminal 7. A concourse with no terminal in its name
    /// touching Terminal 7 directly is.
    func testPartsDoNotStepThroughAnotherTerminal() {
        let t7 = square(7, latitude: 33.942, longitude: -118.400, name: "Terminal 7")
        let t6 = square(6, latitude: 33.942, longitude: -118.402, name: "Terminal 6")
        let concourse6 = square(60, latitude: 33.944, longitude: -118.402, name: nil)
        let concourse7 = square(70, latitude: 33.944, longitude: -118.400, name: "Satellite")
        let touching: [Int64: Set<Int64>] = [7: [6, 70], 6: [7, 60], 60: [6], 70: [7]]
        let parts = IndoorViewModel.parts(of: t7, among: [t7, t6, concourse6, concourse7], touching: touching)
        XCTAssertEqual(parts, [70])
        // A terminal named without a number is still a terminal: Terminal 6 beside it isn't its part.
        let tbit = square(8, latitude: 33.942, longitude: -118.404, name: "Tom Bradley International Terminal")
        XCTAssertEqual(IndoorViewModel.parts(of: tbit, among: [tbit, t6], touching: [8: [6], 6: [8]]), [])
        // A concourse may still reach its numbered terminal.
        XCTAssertEqual(IndoorViewModel.parts(of: concourse7, among: [t7, concourse7], touching: [70: [7], 7: [70]]), [7])
    }

    /// The row's own building reports floor 1 first and its floor 2 on the next idle: the request
    /// waits for floor 2 rather than settling on the building alone.
    func testATapWaitsForItsFloorNotJustItsBuilding() {
        let t5 = MapboxIndoorStructure(id: "t5", name: "JFK Terminal 5", center: .init(latitude: 40.6465, longitude: -73.7769))
        func floor(_ id: String, _ name: String, z: Int, isDefault: Bool = false) -> MapboxIndoorFloor {
            MapboxIndoorFloor(id: id, name: name, description: "", structureIDs: ["t5"], zIndex: z,
                              isDefault: isDefault, connectedFloorIDs: [], conflictedFloorIDs: [])
        }
        let model = MapboxIndoorViewModel()
        model.update(floors: [floor("t5-1", "1", z: 0, isDefault: true)], structures: [t5], center: t5.center)
        model.focus(at: t5.center, floors: [2], match: { $0.id == "t5" ? .exact : nil })
        XCTAssertEqual(model.selectedLevel, 1)
        model.update(floors: [floor("t5-1", "1", z: 0, isDefault: true), floor("t5-2", "2", z: 1)], structures: [t5], center: t5.center)
        XCTAssertEqual(model.selectedLevel, 2)
    }

    /// A gate mapped without a floor (JFK's B30 has no level tag): the tap leaves Mapbox's floor as
    /// it is rather than guessing, and drops any earlier tap's hold on the floor button. The map
    /// marks the gate itself (`DirectoryPickMarker`).
    func testAFloorlessRowLeavesTheFloorAlone() {
        let t4 = MapboxIndoorStructure(id: "t4", name: "JFK Terminal 4", center: .init(latitude: 40.6441, longitude: -73.7822))
        let floors = [MapboxIndoorFloor(id: "t4-1", name: "1", description: "", structureIDs: ["t4"], zIndex: 0,
                                        isDefault: true, connectedFloorIDs: [], conflictedFloorIDs: []),
                      MapboxIndoorFloor(id: "t4-4", name: "4", description: "", structureIDs: ["t4"], zIndex: 1,
                                        isDefault: false, connectedFloorIDs: [], conflictedFloorIDs: [])]
        let model = MapboxIndoorViewModel()
        model.update(floors: floors, structures: [t4], center: t4.center)
        model.selectedLevel = 4
        model.focus(at: .init(latitude: 40.6445, longitude: -73.7790), floors: [])
        model.update(floors: floors, structures: [t4], center: .init(latitude: 40.6445, longitude: -73.7790))
        XCTAssertEqual(model.selectedLevel, 4)
    }

    /// A row on a concourse mapped apart from its terminal (LGA's Eastern Concourse), whose Mapbox
    /// building has its centre on the touching headhouse: that floor is chosen at once, but a
    /// building of the concourse's own, loading later, overrides it; and the camera reaching the
    /// row with none settles it.
    func testATouchingPartIsProvisionalUntilTheCameraArrives() {
        let headhouse = MapboxIndoorStructure(id: "h", name: "Terminal B", center: .init(latitude: 40.7730, longitude: -73.8721))
        let concourse = MapboxIndoorStructure(id: "e", name: "Eastern Concourse", center: .init(latitude: 40.7738, longitude: -73.8689))
        func floor(_ id: String, _ name: String, _ structure: String, z: Int, isDefault: Bool = false) -> MapboxIndoorFloor {
            MapboxIndoorFloor(id: id, name: name, description: "", structureIDs: [structure], zIndex: z,
                              isDefault: isDefault, connectedFloorIDs: [], conflictedFloorIDs: [])
        }
        let row = CLLocationCoordinate2D(latitude: 40.77307, longitude: -73.86832)
        let match: @Sendable (MapboxIndoorStructure) -> MapboxBuildingMatch? = { $0.id == "e" ? .exact : $0.id == "h" ? .part : nil }
        let headFloors = [floor("h-1", "1", "h", z: 0, isDefault: true), floor("h-2", "2", "h", z: 1)]
        let model = MapboxIndoorViewModel()
        model.update(floors: headFloors, structures: [headhouse], center: headhouse.center)
        model.focus(at: row, floors: [2], match: match)
        XCTAssertEqual(model.selectedLevel, 1, "a part isn't switched on a guess before the camera gets there")
        // The concourse's own building loads, with its own floor 2: it takes over.
        let all = headFloors + [floor("e-1", "1", "e", z: 0, isDefault: true), floor("e-2", "2", "e", z: 1)]
        model.update(floors: all, structures: [headhouse, concourse], center: row)
        XCTAssertEqual(model.visibleFloorIDs, ["e-2", "h-1"], "the concourse's own floor 2; the headhouse back on its default")
        XCTAssertEqual(model.selectedLevel, 2)

        // Arriving with only the headhouse loaded: its floor 2 shows, and the request stays open.
        let other = MapboxIndoorViewModel()
        other.update(floors: headFloors, structures: [headhouse], center: headhouse.center)
        other.focus(at: row, floors: [2], match: match)
        other.update(floors: headFloors, structures: [headhouse], center: row)
        XCTAssertEqual(other.selectedLevel, 2)
        XCTAssertEqual(other.visibleFloorIDs, ["h-2"])
        // The concourse's own building loads on the next report, the camera still at the row: it takes over.
        other.update(floors: all, structures: [headhouse, concourse], center: row)
        XCTAssertEqual(other.visibleFloorIDs, ["e-2", "h-1"])

        // A floor picked by hand ends the wait: the concourse loading later doesn't switch it back.
        let manual = MapboxIndoorViewModel()
        manual.update(floors: headFloors, structures: [headhouse], center: row)
        manual.focus(at: row, floors: [2], match: match)
        XCTAssertEqual(manual.selectedLevel, 2)
        manual.pickedLevel = 1
        manual.update(floors: all, structures: [headhouse, concourse], center: row)
        XCTAssertEqual(manual.visibleFloorIDs, ["e-1", "h-1"], "no floor 2 forced on the concourse")
    }

    /// JFK Terminal 4 from the bundle: Mapbox reporting nothing lets our plan draw; a failed read
    /// (coverage unknown again) makes it wait; Mapbox reporting T4's building hands the plan over.
    func testCoverageFollowsTheLatestReadAtJFKTerminal4() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in #"{"elements":[]}"# }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let t4 = CLLocationCoordinate2D(latitude: 40.64164, longitude: -73.78087)
        model.cameraChanged(center: t4, distance: 300)
        let deadline = Date().addingTimeInterval(5)
        while model.venueName != "Terminal 4", Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.venueName, "Terminal 4")
        model.mapboxReportCenter = t4
        model.mapboxStructureCenters = []
        XCTAssertTrue(model.drawsOwnFloorPlan, "Mapbox has nothing here")
        model.mapboxStructureCenters = nil
        XCTAssertFalse(model.drawsOwnFloorPlan, "unknown at an airport: ours waits")
        // Terminal 4's own centre, outside its walls (the concave case).
        let service = IndoorMapService(session: StubURLProtocol.session())
        let cell = IndoorMapService.Cell(t4)
        for each in [cell] + IndoorMapService.neighbours(of: cell) { await service.loadStoredOnly(each) }
        let hood = await service.neighbourhood(in: [cell] + IndoorMapService.neighbours(of: cell))
        let ring = try XCTUnwrap(hood.buildings.first { $0.id == 2276480700 })
        model.mapboxStructureCenters = [ring.centroid]
        XCTAssertTrue(model.mapboxDrawsPlan)
        XCTAssertFalse(model.drawsOwnFloorPlan, "Mapbox draws Terminal 4: ours steps aside")
        model.cameraChanged(center: t4, distance: 5_000)
    }

    /// A Mapbox report taken more than a kilometre from the camera counts as none, whichever of
    /// the two moved: the report's centre or the camera.
    func testAFarMapboxReportCountsAsNone() async throws {
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in #"{"elements":[]}"# }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let t4 = CLLocationCoordinate2D(latitude: 40.64164, longitude: -73.78087)
        model.cameraChanged(center: t4, distance: 300)
        let deadline = Date().addingTimeInterval(5)
        while model.venueName != "Terminal 4", Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(model.venueName, "Terminal 4")
        model.mapboxStructureCenters = []
        model.mapboxReportCenter = t4
        XCTAssertTrue(model.drawsOwnFloorPlan, "a nearby report of nothing: ours draws")
        // About 2.2 km north: the report says nothing about here, so ours waits as at any airport.
        model.mapboxReportCenter = CLLocationCoordinate2D(latitude: t4.latitude + 0.02, longitude: t4.longitude)
        XCTAssertFalse(model.drawsOwnFloorPlan, "a far report counts as none")
        model.mapboxReportCenter = t4
        XCTAssertTrue(model.drawsOwnFloorPlan)
        // Now the camera moves instead: a report 900 m north is near, the camera 300 m south makes it far.
        model.mapboxReportCenter = CLLocationCoordinate2D(latitude: t4.latitude + 0.0081, longitude: t4.longitude)
        XCTAssertTrue(model.drawsOwnFloorPlan, "900 m away still counts")
        model.cameraChanged(center: CLLocationCoordinate2D(latitude: t4.latitude - 0.0027, longitude: t4.longitude), distance: 300)
        XCTAssertFalse(model.drawsOwnFloorPlan, "the camera moving away makes the same report far")
        model.cameraChanged(center: t4, distance: 5_000)
    }

    /// Saving the CDN copy failed (no room, or the folder can't be written): the upgrade still
    /// merges into what was on screen rather than dropping its rooms.
    func testUpgradeKeepsTheCopyOnScreenWhenSavingItFailed() async throws {
        // A plain file where the folder should be: every save fails.
        let blocker = cacheFolder.appendingPathComponent("blocked")
        try FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
        try Data().write(to: blocker)
        IndoorMapService.cacheDirectoryOverride = blocker
        let cell = IndoorMapService.Cell(row: 3, column: 3)
        StubURLProtocol.reset()
        StubURLProtocol.respond = { request in
            request.url?.host?.hasSuffix("kovamaps.com") == true
                ? #"{"elements":[{"type":"node","id":5,"lat":0.019,"lon":0.019,"tags":{"shop":"gift","name":"Hudson","level":"1"}}]}"#
                : #"{"elements":[{"type":"node","id":6,"lat":0.02,"lon":0.02,"tags":{"amenity":"taxi","name":"Taxi"}}]}"#
        }
        let service = IndoorMapService(session: StubURLProtocol.session())
        let first = await service.load(cell, includesLandside: true)
        XCTAssertFalse(first)
        XCTAssertNil(IndoorMapService.storedUpgradeBase(cell), "nothing was saved")
        let second = await service.load(cell, includesLandside: true)
        XCTAssertTrue(second)
        let features = await service.cachedFeatures(in: [cell])
        XCTAssertEqual(Set(features.map(\.id)), [5, 6])
    }

    private func loadedModel(at center: CLLocationCoordinate2D, venue: String?) async throws -> IndoorViewModel {
        StubURLProtocol.reset()
        StubURLProtocol.respond = { _ in #"{"elements":[]}"# }
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        model.cameraChanged(center: center, distance: 300)
        let deadline = Date().addingTimeInterval(5)
        while !(model.isShowing && (venue == nil || model.venueName == venue)), Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(model.isShowing)
        if let venue { XCTAssertEqual(model.venueName, venue) }
        return model
    }

    private func neighbourhood(around center: CLLocationCoordinate2D) async -> IndoorViewModel.Neighbourhood {
        let service = IndoorMapService(session: StubURLProtocol.session())
        let cells = [IndoorMapService.Cell(center)] + IndoorMapService.neighbours(of: IndoorMapService.Cell(center))
        for cell in cells { await service.loadStoredOnly(cell) }
        return await service.neighbourhood(in: cells)
    }

    /// LGA's Terminal B is mapped as a headhouse and two concourses, touching; Mapbox has it as
    /// one building whose centre goes to the headhouse. Over the Eastern Concourse the centre rule
    /// alone says Mapbox doesn't draw it; Mapbox drawing rooms there does.
    func testSplitTerminalHandsOverWhenMapboxDrawsInsideIt() async throws {
        // Inside the Eastern Concourse, 90 m from any other outline.
        let eastern = CLLocationCoordinate2D(latitude: 40.773065, longitude: -73.86832)
        let model = try await loadedModel(at: eastern, venue: nil)
        let hood = await neighbourhood(around: eastern)
        let headhouse = try XCTUnwrap(hood.buildings.first { $0.id == 644536343 }, "Terminal B's headhouse")
        model.mapboxReportCenter = eastern
        model.mapboxStructureCenters = [headhouse.centroid]
        XCTAssertFalse(model.mapboxDrawsPlan, "the centre is the headhouse's")
        let probe = try XCTUnwrap(model.mapboxProbe(floorIDs: ["f1"]))
        XCTAssertFalse(probe.points.isEmpty)
        let concourse = try XCTUnwrap(hood.buildings.first { $0.id == 633420347 })
        XCTAssertTrue(probe.points.allSatisfy { IndoorViewModel.contains(concourse.coordinates, $0) }, "asked inside the concourse")
        model.mapboxProbeAnswered(probe, drawn: true)
        XCTAssertTrue(model.mapboxDrawsPlan)
        XCTAssertFalse(model.drawsOwnFloorPlan, "one plan: Mapbox's")
        // An answer about another venue is ignored.
        model.mapboxProbeAnswered(MapboxIndoorProbe(venueID: 1, points: [], floorIDs: []), drawn: false)
        XCTAssertTrue(model.mapboxDrawsPlan)
        // Mapbox's floor changes: the last definite answer stands until the new floor is asked, so
        // ours never flashes over Mapbox's; a late answer about the old floor is dropped.
        model.mapboxFloorsChanged(to: ["f2"])
        XCTAssertTrue(model.mapboxDrawsPlan)
        model.mapboxProbeAnswered(probe, drawn: false)
        XCTAssertTrue(model.mapboxDrawsPlan, "a late answer asked on floor f1")
        let onF2 = try XCTUnwrap(model.mapboxProbe(floorIDs: ["f2"]))
        // No point on screen (a fly-to the end of a pier) says nothing: the last answer stands.
        model.mapboxProbeAnswered(onF2, drawn: nil)
        XCTAssertTrue(model.mapboxDrawsPlan)
        // An answer about other points of the venue (an older outline) is dropped.
        model.mapboxProbeAnswered(MapboxIndoorProbe(venueID: onF2.venueID, points: [eastern], floorIDs: ["f2"]), drawn: false)
        XCTAssertTrue(model.mapboxDrawsPlan)
        // A definite "nothing here" on the floor drawn now switches ours on.
        model.mapboxProbeAnswered(onF2, drawn: false)
        XCTAssertFalse(model.mapboxDrawsPlan)
        XCTAssertTrue(model.drawsOwnFloorPlan)
        model.mapboxProbeAnswered(onF2, drawn: true)
        XCTAssertTrue(model.mapboxDrawsPlan)
        // A directory row on the concourse finds the Mapbox building by the headhouse's centre.
        let test = try XCTUnwrap(model.mapboxBuildingTest(for: eastern))
        XCTAssertEqual(test(MapboxIndoorStructure(id: "b", name: "Terminal B", center: headhouse.centroid)), .part,
                       "a touching part: likely the same building, settled on arrival")
        XCTAssertEqual(test(MapboxIndoorStructure(id: "e", name: "Eastern Concourse", center: concourse.centroid)), .exact)
        model.cameraChanged(center: eastern, distance: 5_000)
    }

    /// Every bundled terminal outline at every listed airport has points to ask the map about,
    /// all inside it.
    func testEveryTerminalHasProbePointsInsideIt() async {
        let airports = KnownVenue.bundled.filter(\.isAirport)
        XCTAssertGreaterThanOrEqual(airports.count, 11)
        for airport in airports {
            // Every cell the airport's radius reaches.
            let latSpan = airport.radius / 111_320
            let lonSpan = latSpan / cos(airport.center.latitude * .pi / 180)
            var cells = Set<IndoorMapService.Cell>()
            var lat = airport.center.latitude - latSpan
            while lat <= airport.center.latitude + latSpan + IndoorMapService.cellSize {
                var lon = airport.center.longitude - lonSpan
                while lon <= airport.center.longitude + lonSpan + IndoorMapService.cellSize {
                    cells.insert(IndoorMapService.Cell(CLLocationCoordinate2D(latitude: min(lat, airport.center.latitude + latSpan),
                                                                              longitude: min(lon, airport.center.longitude + lonSpan))))
                    lon += IndoorMapService.cellSize
                }
                lat += IndoorMapService.cellSize
            }
            let service = IndoorMapService(session: StubURLProtocol.session())
            for cell in cells { await service.loadStoredOnly(cell) }
            let hood = await service.neighbourhood(in: Array(cells))
            let terminals = hood.buildings.filter { $0.subtype == "terminal" }
            XCTAssertFalse(terminals.isEmpty, "\(airport.shortName) has terminal outlines")
            for terminal in terminals {
                let points = IndoorViewModel.probePoints(in: terminal.coordinates)
                XCTAssertFalse(points.isEmpty, "\(airport.shortName): \(terminal.name ?? "?") (\(terminal.id))")
                if terminal.id == 20056349 {
                    // LGA's Terminal C: concave enough that its middle and pulled-in corners are outside.
                    XCTAssertGreaterThanOrEqual(points.count, 3, "LGA Terminal C, from the spans across it")
                }
                XCTAssertTrue(points.allSatisfy { IndoorViewModel.contains(terminal.coordinates, $0) },
                              "\(airport.shortName): \(terminal.name ?? "?") (\(terminal.id))")
            }
        }
    }

    /// A Terminal 4 gate at the far end of its concourse, more than 300 m from the terminal's
    /// centre: the tap still changes Mapbox's floor in Terminal 4, not in Terminal 5.
    func testTapOnAFarGateFindsItsTerminalsMapboxBuilding() async throws {
        let t4Centre = CLLocationCoordinate2D(latitude: 40.64164, longitude: -73.78087)
        let model = try await loadedModel(at: t4Centre, venue: "Terminal 4")
        let hood = await neighbourhood(around: t4Centre)
        let t4 = try XCTUnwrap(hood.buildings.first { $0.id == 2276480700 })
        let t5 = try XCTUnwrap(hood.buildings.first { $0.id == 284907689 })
        let here = CLLocation(latitude: t4.centroid.latitude, longitude: t4.centroid.longitude)
        let far = try XCTUnwrap(hood.features.first { gate in
            gate.kind == .gate && IndoorViewModel.owner(of: gate.centroid, among: hood.venues.map(\.footprint)) == t4.id
                && CLLocation(latitude: gate.centroid.latitude, longitude: gate.centroid.longitude).distance(from: here) > 300
        }, "a Terminal 4 gate 300 m from its centre")
        let mapboxT4 = MapboxIndoorStructure(id: "t4", name: "JFK Terminal 4", center: t4.centroid)
        let mapboxT5 = MapboxIndoorStructure(id: "t5", name: "JFK Terminal 5", center: t5.centroid)
        func floor(_ id: String, _ name: String, _ structure: String, z: Int, isDefault: Bool = false) -> MapboxIndoorFloor {
            MapboxIndoorFloor(id: id, name: name, description: "", structureIDs: [structure], zIndex: z,
                              isDefault: isDefault, connectedFloorIDs: [], conflictedFloorIDs: [])
        }
        let floors = [floor("t4-1", "1", "t4", z: 0, isDefault: true), floor("t4-4", "4", "t4", z: 1),
                      floor("t5-1", "1", "t5", z: 0, isDefault: true), floor("t5-4", "4", "t5", z: 1)]
        let mapbox = MapboxIndoorViewModel()
        mapbox.update(floors: floors, structures: [mapboxT4, mapboxT5], center: t4.centroid)
        let match = try XCTUnwrap(model.mapboxBuildingTest(for: far.centroid))
        XCTAssertEqual(match(mapboxT4), .exact)
        XCTAssertNil(match(mapboxT5))
        mapbox.focus(at: far.centroid, floors: [4], match: match)
        XCTAssertEqual(mapbox.selectedLevel, 4, "Terminal 4 switched")
        // The camera lands on the gate: Terminal 4's floor 4 is what's drawn and picked there.
        mapbox.update(floors: floors, structures: [mapboxT4, mapboxT5], center: far.centroid)
        XCTAssertEqual(mapbox.selectedLevel, 4)
        XCTAssertTrue(mapbox.visibleFloorIDs.contains("t4-4"))
        XCTAssertTrue(mapbox.visibleFloorIDs.contains("t5-1"), "Terminal 5 left alone")
        mapbox.update(floors: floors, structures: [mapboxT4, mapboxT5], center: t5.centroid)
        XCTAssertEqual(mapbox.selectedLevel, 1, "Terminal 5 left alone")
        model.cameraChanged(center: t4Centre, distance: 5_000)
    }

    /// The same cells give back the same neighbourhood; a cell loading changes it.
    func testNeighbourhoodIsReusedUntilACellChanges() async {
        let service = IndoorMapService(session: StubURLProtocol.session())
        let jfk = IndoorMapService.Cell(row: 6774, column: -12297)
        let cells = [jfk] + IndoorMapService.neighbours(of: jfk)
        await service.loadStoredOnly(jfk)
        let first = await service.neighbourhood(in: cells)
        let again = await service.neighbourhood(in: cells)
        XCTAssertEqual(first.revision, again.revision)
        XCTAssertFalse(first.features.isEmpty)
        for neighbour in IndoorMapService.neighbours(of: jfk) { await service.loadStoredOnly(neighbour) }
        let grown = await service.neighbourhood(in: cells)
        XCTAssertNotEqual(grown.revision, first.revision)
        XCTAssertGreaterThan(grown.features.count, first.features.count)
    }
}
