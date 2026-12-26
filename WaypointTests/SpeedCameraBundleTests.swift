import CoreLocation
import XCTest
@testable import Waypoint

/// The cameras that ship with the app: reading them, and what they add to a live answer.
final class SpeedCameraBundleTests: XCTestCase {
    /// One record as `Scripts/speed_cameras.py` packs it.
    private func file(_ rows: [(id: Int64, lat: Double, lon: Double, heading: UInt16, kind: UInt8, kph: UInt8)], magic: String = "KCM1") -> Data {
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        var data = Data(magic.utf8) + bytes(UInt32(20_811)) + bytes(UInt32(rows.count))
        for row in rows {
            data += bytes(row.id) + bytes(Int32((row.lat * 1e7).rounded())) + bytes(Int32((row.lon * 1e7).rounded()))
            data += bytes(row.heading) + bytes(row.kind) + bytes(row.kph)
        }
        return data
    }

    func testReadsRecordsInABox() {
        let bundle = SpeedCameraBundle(world: file([
            (1, -33.8, 151.2, .max, 1, 60), (2, 40.7, -73.9, 900, 2, 0), (3, 40.7, -73.9, 2_700, 0x12, 0),
            (4, 40.71, -73.0, .max, 3, 40), (5, 40.72, -73.91, .max, 4, 48), (6, 52, 0, .max, 9, 0),
        ]))
        XCTAssertEqual(bundle.count, 6)
        XCTAssertEqual(bundle.date, Date(timeIntervalSince1970: 20_811 * 86_400))
        let found = bundle.cameras(in: CameraBox(south: 40.69, west: -74, north: 40.73, east: -73.8))
        XCTAssertEqual(found.map(\.type), [.redLight, .redLight, .redLightSpeed])
        XCTAssertEqual(found.map(\.headingDegrees), [90, 270, 0])
        XCTAssertEqual(found.map(\.isOmnidirectional), [false, false, true])
        XCTAssertEqual(found.map(\.maxSpeedKph), [nil, nil, 48])
        // The ids a live OpenStreetMap answer gives the same cameras.
        XCTAssertEqual(found[0].id, SpeedCamera.stableID(osmNodeID: 2))
        XCTAssertEqual(bundle.cameras(in: CameraBox(south: -34, west: 151, north: -33, east: 152)).map(\.maxSpeedKph), [60])
        XCTAssertTrue(bundle.cameras(in: CameraBox(south: 51, west: -1, north: 53, east: 1)).isEmpty, "a kind from a newer format")
    }

    func testADamagedFileIsNoCameras() {
        let whole = file([(1, 40.7, -73.9, .max, 1, 0)])
        for data in [nil, Data(), whole.dropLast(3), whole + Data([0]), file([(1, 40.7, -73.9, .max, 1, 0)], magic: "NOPE"), Data("KCM1".utf8)] {
            let bundle = SpeedCameraBundle(world: data, cities: [Data("not json".utf8)])
            XCTAssertEqual(bundle.count, 0)
            XCTAssertTrue(bundle.cameras(in: CameraBox(south: -90, west: -180, north: 90, east: 180)).isEmpty)
            XCTAssertTrue(bundle.citySites.isEmpty)
        }
        // A slice, whose indices don't start at zero, reads the same.
        XCTAssertEqual(SpeedCameraBundle(world: (Data([9, 9]) + whole).dropFirst(2)).count, 1)
    }

    /// The files in the app, looked at where cameras are known to be, and known not to be.
    func testShippedCoverage() {
        let bundle = SpeedCameraBundle.shared
        XCTAssertGreaterThan(bundle.count, 60_000)
        XCTAssertGreaterThan(bundle.citySites.count, 2_500)
        let places: [(String, CameraBox, Int)] = [
            ("New York", CameraBox(south: 40.49, west: -74.26, north: 40.92, east: -73.70), 50),
            ("London", CameraBox(south: 51.28, west: -0.51, north: 51.69, east: 0.33), 300),
            ("Sydney", CameraBox(south: -34.2, west: 150.6, north: -33.5, east: 151.4), 200),
            ("São Paulo", CameraBox(south: -23.8, west: -46.9, north: -23.3, east: -46.3), 1_000),
            ("Toronto", CameraBox(south: 43.55, west: -79.7, north: 43.9, east: -79.1), 30),
        ]
        for (name, box, least) in places { XCTAssertGreaterThan(bundle.cameras(in: box).count, least, name) }
        // Where warning of them is illegal there is nothing to show at all.
        for (name, lat, lon) in [("Paris", 48.857, 2.352), ("Berlin", 52.52, 13.405), ("Zurich", 47.377, 8.541)] {
            XCTAssertTrue(bundle.cameras(in: CameraBox(around: CLLocationCoordinate2D(latitude: lat, longitude: lon), metres: 10_000)).isEmpty, name)
        }
        // Canberra also lists cameras that time cars between two points, or watch a light and their speed.
        XCTAssertTrue(bundle.citySites.allSatisfy { [.fixedRadar, .redLight, .redLightSpeed, .averageSpeed].contains($0.type) })
        // The lists other cities publish of their own, beside New York's.
        for (name, lat, lon, least) in [("Chicago", 41.85, -87.68, 400), ("Washington", 38.905, -77.02, 200), ("Toronto", 43.72, -79.39, 200),
                                        ("Edmonton", 53.54, -113.5, 50), ("Calgary", 51.05, -114.07, 40), ("Canberra", -35.3, 149.12, 20),
                                        ("Ottawa", 45.38, -75.7, 60), ("Newmarket", 44.05, -79.46, 30), ("Baltimore", 39.3, -76.61, 150), ("Arlington", 38.88, -77.1, 40),
                                        ("Tacoma", 47.25, -122.46, 15), ("Sydney", -33.87, 151.1, 30), ("Montréal", 45.5, -73.6, 5), ("Hong Kong", 22.32, 114.17, 150)] {
            let box = CameraBox(around: CLLocationCoordinate2D(latitude: lat, longitude: lon), metres: 30_000)
            XCTAssertGreaterThan(bundle.citySites.filter { box.contains($0.coordinate) }.count, least, name)
        }
        XCTAssertGreaterThan(bundle.citySites.filter(\.watchesNamedTraffic).count, 2_500)
        // The national lists.
        XCTAssertGreaterThan(bundle.countryCount, 30_000)
        for (name, lat, lon, least) in [("Seoul", 37.55, 126.99, 1_000), ("Busan", 35.18, 129.07, 500), ("Taipei", 25.04, 121.54, 80)] {
            let box = CameraBox(around: CLLocationCoordinate2D(latitude: lat, longitude: lon), metres: 20_000)
            XCTAssertGreaterThan(bundle.citySites(in: box).count, least, name)
        }
    }

    /// A national list stands beside the cities' own, and where it says which way a camera looks only that traffic is warned.
    func testANationalListIsTheAuthoritysOwn() {
        let ours: Int64 = 1 << 62
        let bundle = SpeedCameraBundle(world: file([(1, 25.0, 121.5, 900, 1, 50)]), cities: [],
                                       countries: file([(ours | 1, 25.0, 121.5, 1_800, 1, 50), (ours | 2, 25.01, 121.5, .max, 4, 60)]))
        let box = CameraBox(around: CLLocationCoordinate2D(latitude: 25, longitude: 121.5), metres: 5_000)
        XCTAssertEqual(bundle.count, 1)
        XCTAssertEqual(bundle.countryCount, 2)
        let sites = bundle.citySites(in: box)
        XCTAssertEqual(sites.map(\.watchesNamedTraffic), [true, false])
        XCTAssertEqual(sites.map(\.type), [.fixedRadar, .redLightSpeed])
        XCTAssertEqual(bundle.cameras(in: box).map(\.watchesNamedTraffic), [false])
        XCTAssertEqual(SpeedCameraBundle(world: nil, countries: Data("KCM1".utf8)).countryCount, 0)
    }

    func testACityListsLimitInItsOwnUnit() {
        let row = { (unit: String) in Data("""
        [{"id":"x:speed:1","kind":"speed","lat":-35.3,"lon":149.1,"bearing":null,\(unit),"name":"A Rd"}]
        """.utf8) }
        let limits = [row("\"mph\":25"), row("\"mph\":null,\"kph\":80"), row("\"mph\":null,\"kph\":null")]
            .map { SpeedCameraBundle(world: nil, cities: [$0]).citySites.map(\.maxSpeedKph) }
        XCTAssertEqual(limits, [[40], [80], [nil]])
        // One file that can't be read doesn't take the others with it.
        XCTAssertEqual(SpeedCameraBundle(world: nil, cities: [Data("no".utf8), row("\"mph\":25")]).citySites.count, 1)
    }

    func testReadingAnAreaIsQuick() {
        let bundle = SpeedCameraBundle.shared
        let box = CameraBox(south: 40.6, west: -74.05, north: 40.66, east: -73.99)
        let start = ContinuousClock.now
        for _ in 0..<100 { _ = bundle.cameras(in: box) }
        XCTAssertLessThan(ContinuousClock.now - start, .seconds(1))
    }

    // MARK: Kinds OpenStreetMap combines

    func testCombinedKinds() {
        let expected: [(String, SpeedCamera.CameraType?)] = [
            ("maxspeed;traffic_signals", .redLightSpeed), ("traffic_signals; maxspeed", .redLightSpeed),
            ("red_light_camera", .redLight), ("speed", .fixedRadar), ("maxspeed;road_marking", .fixedRadar),
            ("toll;road_marking", .tollGantry), ("maxweight", nil),
        ]
        for (value, type) in expected { XCTAssertEqual(SpeedCameraService.cameraType(forEnforcement: value), type, value) }
    }

    func testRelationsOnOneDeviceAndLightsWithoutOne() throws {
        let cameras = try SpeedCameraService.parseOverpass(Data("""
        {"elements":[
          {"type":"node","id":1,"lat":40.7,"lon":-73.9},{"type":"node","id":2,"lat":40.71,"lon":-73.9},
          {"type":"node","id":3,"lat":40.72,"lon":-73.9},{"type":"node","id":4,"lat":40.73,"lon":-73.9},
          {"type":"relation","id":10,"members":[{"type":"node","ref":1,"role":"device"}],"tags":{"enforcement":"traffic_signals"}},
          {"type":"relation","id":11,"members":[{"type":"node","ref":1,"role":"device"}],"tags":{"enforcement":"maxspeed","maxspeed":"50"}},
          {"type":"relation","id":12,"members":[{"type":"node","ref":2,"role":"force"}],"tags":{"enforcement":"traffic_signals"}},
          {"type":"relation","id":13,"members":[{"type":"node","ref":3,"role":"force"}],"tags":{"enforcement":"maxspeed"}},
          {"type":"relation","id":14,"members":[{"type":"node","ref":4,"role":"device"}],"tags":{"type":"enforcement"}}
        ]}
        """.utf8))
        XCTAssertEqual(cameras.map(\.type), [.redLightSpeed, .redLight])
        XCTAssertEqual(cameras.first?.maxSpeedKph, 50)
    }
}

/// The service with no server answering, and with one.
@MainActor
final class SpeedCameraFallbackTests: XCTestCase {
    private final class Refusing: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
        override func stopLoading() {}
    }

    private let site = """
    [{"id":"nyc:speed:test","kind":"speed","lat":-48.8767,"lon":-123.3933,"bearing":10,"mph":25,"name":"NB Test Ave @ 1st St"}]
    """

    /// In the middle of the Pacific, so no cache from another run can hold this area.
    func testOfflineDriveHasTheBundledCameras() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Refusing.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        let bundle = SpeedCameraBundle(world: nil, cities: [Data(site.utf8)])
        let service = SpeedCameraService(session: URLSession(configuration: configuration), bundle: { bundle }, reportStore: MemoryStore())
        service.refresh(around: CLLocationCoordinate2D(latitude: -48.87, longitude: -123.39))
        for _ in 0..<200 where service.status != .loaded { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(service.status, .loaded)
        XCTAssertEqual(service.cameras.map(\.name), ["NB Test Ave @ 1st St"])
        XCTAssertEqual(service.cameras.first?.watchesNamedTraffic, true)
    }

    func testCitySiteReplacesTheCameraMappedAlongItsBlock() {
        let corner = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9)
        func camera(_ metres: Double, type: SpeedCamera.CameraType, named: Bool) -> SpeedCamera {
            var camera = SpeedCamera(id: UUID(), coordinate: RadarGeometry.destination(from: corner, bearingDegrees: 0, distanceMeters: metres),
                                     headingDegrees: 180, beamAngle: named ? 40 : 360, rangeMeters: 100, type: type)
            camera.watchesNamedTraffic = named
            return camera
        }
        let site = camera(0, type: .fixedRadar, named: true)
        let mapped = camera(90, type: .fixedRadar, named: false), light = camera(90, type: .redLight, named: false)
        let far = camera(200, type: .fixedRadar, named: false)
        let shown = SpeedCameraService.combined(reports: [], areas: [[mapped, light, far]], city: [[site], [site]], traffic: [],
                                                trafficAreas: [], tollsAndTraffic: true)
        XCTAssertEqual(Set(shown.map(\.id)), [site.id, light.id, far.id])
    }

    private final class MemoryStore: KeyValueStore, @unchecked Sendable {
        private var values: [String: Any] = [:]
        func data(forKey key: String) -> Data? { values[key] as? Data }
        func set(_ value: Any?, forKey key: String) { values[key] = value }
        func removeObject(forKey key: String) { values[key] = nil }
    }
}

final class RouteAwareCameraTests: XCTestCase {
    private let pole = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9)

    private func camera(heading: Double? = nil, named: Bool = false) -> SpeedCamera {
        var camera = SpeedCamera(id: UUID(), coordinate: pole, headingDegrees: heading ?? 0, beamAngle: heading == nil ? 360 : 40,
                                 rangeMeters: 100, type: .fixedRadar, maxSpeedKph: 40)
        camera.watchesNamedTraffic = named
        return camera
    }

    private func fix(bearing: Double, metres: Double, course: Double, speed: Double = 15) -> CLLocation {
        CLLocation(coordinate: RadarGeometry.destination(from: pole, bearingDegrees: bearing, distanceMeters: metres), altitude: 0,
                   horizontalAccuracy: 5, verticalAccuracy: 5, course: course, speed: speed, timestamp: Date())
    }

    func testTheRouteDecidesWhatIsAhead() throws {
        // Round a bend: the car points away from the camera its route reaches in 250 m.
        let car = fix(bearing: 180, metres: 200, course: 90)
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(location: car, cameras: [camera()]))
        let alert = try XCTUnwrap(SpeedCameraAlertEvaluator.evaluate(location: car, cameras: [camera()], onRoute: { _ in .init(metres: 250, course: 0) }))
        XCTAssertEqual(alert.level, .approaching)
        XCTAssertEqual(alert.distanceMeters, 150)
        XCTAssertEqual(SpeedCameraAlertEvaluator.evaluate(location: car, cameras: [camera()], onRoute: { _ in .init(metres: 60, course: 0) })?.level, .inZone)
        // Straight ahead of the car, but on a street the route doesn't take.
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(location: fix(bearing: 180, metres: 200, course: 0), cameras: [camera()], onRoute: { _ in nil }))
    }

    /// "NB Ocean Pkwy": the southbound side and the cross street hear nothing.
    func testNamedTrafficOnly() {
        let northbound = camera(heading: 180, named: true)
        func warns(course: Double, _ camera: SpeedCamera) -> Bool {
            SpeedCameraAlertEvaluator.evaluate(location: fix(bearing: course + 180, metres: 200, course: course), cameras: [camera]) != nil
        }
        XCTAssertTrue(warns(course: 0, northbound))
        XCTAssertFalse(warns(course: 180, northbound))
        XCTAssertFalse(warns(course: 90, northbound))
        // OpenStreetMap's direction is mapped both ways, so a lone camera there still warns.
        XCTAssertNotNil(SpeedCameraAlertEvaluator.evaluate(location: fix(bearing: 180, metres: 50, course: 180), cameras: [camera(heading: 180)]))
        let onRoute: (SpeedCamera) -> SpeedCameraAlertEvaluator.RoutePass? = { _ in .init(metres: 200, course: 180) }
        XCTAssertNil(SpeedCameraAlertEvaluator.evaluate(location: fix(bearing: 0, metres: 200, course: 180), cameras: [northbound], onRoute: onRoute))
    }

    /// The shipped rows of Washington and Canberra that name a direction in the middle of the text or a
    /// diagonal one: the traffic they enforce is warned, the opposite approach is not, on a route or off it.
    func testShippedCityDirectionsWarnOneWay() throws {
        let sites = SpeedCameraBundle.shared.citySites
        let examples: [(name: String, type: SpeedCamera.CameraType, travel: Double)] = [
            ("Malcolm X Ave e/b @ MLK Jr Ave SE", .redLight, 90),
            ("Southern Ave ne/b @ Wheeler Rd SE", .redLight, 45),
            ("400 blk Southern Ave SE", .fixedRadar, 225),
            ("2300 BLK MARION BARRY AVE SE", .fixedRadar, 315),
            ("HINDMARSH DRIVE EASTBOUND BETWEEN PALMER STREET AND DALRYMPLE STREET", .averageSpeed, 90),
            ("HINDMARSH DRIVE WESTBOUND BETWEEN MUGGA LANE AND TYAGARAH STREET", .averageSpeed, 270),
            // New York sites whose corner is on the other carriageway, or whose street leans far from the ticket's word.
            ("NB Hylan Blvd @ Rose Ave", .fixedRadar, 37), ("WB Atlantic Ave @ 6th Ave", .redLight, 285),
            ("EB Queens Blvd @ 65th Ave", .fixedRadar, 116), ("NB Boston Rd @ Baychester Ave", .fixedRadar, 64),
        ]
        for example in examples {
            let found = sites.filter { $0.name == example.name && $0.type == example.type }
            XCTAssertEqual(found.count, 1, example.name)
            let camera = try XCTUnwrap(found.first, example.name)
            XCTAssertTrue(camera.watchesNamedTraffic, example.name)
            XCTAssertFalse(camera.isOmnidirectional, example.name)
            func warns(course: Double, metresBefore: Double, onRoute: Bool) -> Bool {
                let start = RadarGeometry.destination(from: camera.coordinate, bearingDegrees: course + 180, distanceMeters: metresBefore)
                let car = CLLocation(coordinate: start, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: course, speed: 15, timestamp: Date())
                let pass = SpeedCameraAlertEvaluator.RoutePass(metres: metresBefore, course: course)
                return SpeedCameraAlertEvaluator.evaluate(location: car, cameras: [camera], onRoute: onRoute ? { _ in pass } : nil) != nil
            }
            let opposite = RadarGeometry.normalizedBearing(example.travel + 180)
            for onRoute in [false, true] {
                for metres in [200.0, 50] {
                    XCTAssertTrue(warns(course: example.travel, metresBefore: metres, onRoute: onRoute), "\(example.name) \(metres) \(onRoute)")
                    XCTAssertFalse(warns(course: opposite, metresBefore: metres, onRoute: onRoute), "opposite \(example.name) \(metres) \(onRoute)")
                }
            }
        }
        let washington = CameraBox(south: 38.79, west: -77.12, north: 39.0, east: -76.9)
        XCTAssertTrue(sites.filter { washington.contains($0.coordinate) }.allSatisfy(\.watchesNamedTraffic))
        let newYork = CameraBox(south: 40.49, west: -74.26, north: 40.92, east: -73.70)
        let named = sites.filter { newYork.contains($0.coordinate) && ["NB ", "SB ", "EB ", "WB "].contains($0.name?.prefix(3) ?? "") }
        XCTAssertGreaterThan(named.count, 3_000)
        XCTAssertEqual(named.filter { $0.isOmnidirectional || !$0.watchesNamedTraffic }.map(\.name), [])
    }
}

final class CameraPinsTests: XCTestCase {
    private let corner = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9)

    private func at(_ metres: Double, _ bearing: Double) -> CLLocationCoordinate2D {
        RadarGeometry.destination(from: corner, bearingDegrees: bearing, distanceMeters: metres)
    }

    private func camera(_ coordinate: CLLocationCoordinate2D, _ type: SpeedCamera.CameraType = .fixedRadar, facing: Double? = nil,
                        kph: Int? = nil) -> SpeedCamera {
        var camera = SpeedCamera(id: UUID(), coordinate: coordinate, headingDegrees: facing ?? 0, beamAngle: facing == nil ? 360 : 40,
                                 rangeMeters: 100, type: type, maxSpeedKph: kph)
        camera.watchesNamedTraffic = facing != nil
        return camera
    }

    private let empty = SpeedCameraBundle(world: nil)

    func testRoutePinsAreTheOnesPassed() {
        // North to the corner, then east.
        let line = [at(1_000, 180), corner, at(1_000, 90)]
        let on = camera(at(20, 90)), side = camera(at(300, 0)), parallel = camera(at(80, 0))
        let northbound = camera(at(400, 180), facing: 180), southbound = camera(at(600, 180), facing: 0)
        let turning = camera(corner, .redLight, facing: 180)      // northbound, at the corner the route turns at
        let pins = CameraPinsModel.pins(.route(id: UUID(), revision: nil), line: line,
                                        held: [on, side, parallel, northbound, southbound, turning], heldAreas: [], bundle: empty)
        let ids = pins.reduce(into: Set<UUID>()) { $0.formUnion($1.ids) }
        XCTAssertEqual(ids, [on.id, northbound.id, turning.id])
        XCTAssertTrue(CameraPinsModel.pins(.off, line: line, held: [on], heldAreas: [], bundle: empty).isEmpty)
        XCTAssertTrue(CameraPinsModel.pins(.route(id: UUID(), revision: nil), line: [corner], held: [on], heldAreas: [], bundle: empty).isEmpty)
    }

    /// Seoul to Busan: most of South Korea's list is in the route's box.
    func testALongRouteThroughAListedCountryIsQuick() {
        let line = (0...4_000).map { i in
            CLLocationCoordinate2D(latitude: 37.55 - 2.37 * Double(i) / 4_000, longitude: 126.99 + 2.08 * Double(i) / 4_000)
        }
        let bundle = SpeedCameraBundle.shared, start = ContinuousClock.now
        let pins = CameraPinsModel.pins(.route(id: UUID(), revision: nil), line: line, held: [], heldAreas: [], bundle: bundle)
        let took = ContinuousClock.now - start
        print("Seoul to Busan:", pins.count, "pins in", took)
        XCTAssertGreaterThan(pins.count, 10)
        XCTAssertLessThan(took, .seconds(2))
    }

    func testOneCornerIsOnePin() throws {
        let speed = camera(corner, .fixedRadar, kph: 40), light = camera(at(10, 45), .redLight)
        let again = camera(at(15, 200), .fixedRadar), average = camera(at(5, 0), .averageSpeed), next = camera(at(60, 0), .fixedRadar)
        let pins = CameraPinsModel.merged([speed, light, again, average, next])
        XCTAssertEqual(pins.count, 3)
        let shared = try XCTUnwrap(pins.first { $0.ids.count == 3 })
        XCTAssertEqual(shared.type, .redLightSpeed)
        XCTAssertEqual(shared.maxSpeedKph, 40)
        XCTAssertEqual(CameraPinsModel.merged([next, average, again, light, speed]), pins, "whatever order they came in")
    }

    /// Where the drive has a live answer, the bundle's copy (perhaps of a camera since removed) is not drawn.
    func testLiveAreasReplaceTheBundle() {
        let site = Data(#"[{"id":"a","kind":"speed","lat":40.7,"lon":-73.9}]"#.utf8)
        let bundle = SpeedCameraBundle(world: nil, cities: [site])
        let route = CameraPinsModel.Scope.route(id: UUID(), revision: nil)
        let line = [at(100, 180), corner, at(100, 0)]
        XCTAssertEqual(CameraPinsModel.pins(route, line: line, held: [], heldAreas: [], bundle: bundle).count, 1)
        XCTAssertEqual(CameraPinsModel.pins(route, line: line, held: [], heldAreas: [SpeedCameraService.tileKey(for: corner)], bundle: bundle).count, 0)
    }

    @MainActor
    func testLeavingDriveClearsPinsAndCancelsPendingRefresh() async {
        let site = Data(#"[{"id":"a","kind":"speed","lat":40.7,"lon":-73.9}]"#.utf8)
        let model = CameraPinsModel { SpeedCameraBundle(world: nil, cities: [site]) }
        let service = SpeedCameraService()
        let line = [at(100, 180), corner, at(100, 0)]
        let id = UUID()
        model.show(.route(id: id, revision: nil), line: line, held: service)
        await model.work?.value
        XCTAssertEqual(model.pins.count, 1)
        model.show(.route(id: id, revision: 1), line: line, held: service)
        await model.work?.value
        XCTAssertEqual(model.pins.count, 1, "Guidance retains the preview camera")
        model.show(.route(id: id, revision: 2), line: [at(500, 0), at(600, 0)], held: service)
        await model.work?.value
        XCTAssertTrue(model.pins.isEmpty, "Rerouting away removes the camera")
        model.show(.route(id: id, revision: 3), line: line, held: service)
        await model.work?.value
        XCTAssertEqual(model.pins.count, 1)
        model.show(.route(id: id, revision: 4), line: line, held: service)
        let pending = model.work
        model.show(.off, held: service)
        XCTAssertTrue(model.pins.isEmpty)
        await pending?.value
        XCTAssertTrue(model.pins.isEmpty)
    }

    @MainActor
    func testOnlyDrivingRoutesShowPins() {
        let id = UUID()
        for revision: Int? in [nil, 3] {
            XCTAssertEqual(CameraPinsModel.routeScope(mode: .automobile, id: id, revision: revision),
                           .route(id: id, revision: revision))
            for mode in DirectionsViewModel.Mode.allCases where mode != .automobile {
                XCTAssertEqual(CameraPinsModel.routeScope(mode: mode, id: id, revision: revision), .off)
            }
        }
        XCTAssertEqual(CameraPinsModel.routeScope(mode: nil, id: id, revision: nil), .off, "Explore with a stale selection")
        XCTAssertEqual(CameraPinsModel.routeScope(mode: .automobile, id: nil, revision: nil), .off)
    }

    @MainActor
    func testLooks() throws {
        var content = CameraPinsContent(pins: CameraPinsModel.merged([camera(corner, kph: 40), camera(at(100, 0), .redLight, kph: 40)]), revision: 1)
        XCTAssertEqual(content.pins.map(content.look).map(\.limit).compactMap { $0 }, [25])
        content.usesMiles = false
        XCTAssertEqual(content.pins.map(content.look).map(\.limit).compactMap { $0 }, [40])
        XCTAssertEqual(content.features.count, 2)
        content.hidden = content.pins[0].ids.first
        XCTAssertEqual(content.features.count, 1)
        for pin in content.pins { XCTAssertNotNil(MapboxCameraPins.image(content.look(pin))) }
    }
}
