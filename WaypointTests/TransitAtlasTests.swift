import CoreLocation
import MapboxMaps
import SwiftUI
import Testing
import UIKit
@testable import Waypoint

struct TransitAtlasTests {
    private let atlas = TransitAtlas.shared

    private func city(_ id: String) throws -> TransitCity {
        let entry = try #require(atlas.entries.first { $0.id == id })
        return try #require(atlas.city(entry))
    }

    @Test func everyCityInTheBundleUnpacks() {
        #expect(atlas.entries.count > 100)
        #expect(Set(atlas.entries.map(\.id)).count == atlas.entries.count)
        for entry in atlas.entries {
            let city = atlas.city(entry)
            #expect(city?.lines.isEmpty == false, "\(entry.name)")
            #expect(city?.stations.allSatisfy { entry.contains($0.coordinate) } == true, "\(entry.name)")
        }
    }

    @Test(arguments: [Data(), Data("KTA1".utf8), Data("nope0000000000".utf8), Data("KTA1".utf8) + Data([255, 255, 255, 255, 1])])
    func aDamagedFileHasNoCities(_ data: Data) {
        #expect(TransitAtlas(data: data).entries.isEmpty)
        #expect(TransitAtlas(data: nil).entries.isEmpty)
    }

    @Test @MainActor func newYorkWearsTheColoursTheMTAPublishes() throws {
        let newYork = try city("newyork")
        for line in newYork.lines where line.mode == "metro" {
            for badge in line.badges where badge.count == 1 && badge != "S" {
                #expect(Color(hex: line.color) == MTASubwayLines.officialColor(forLine: badge), "\(badge)")
            }
        }
        let services = Set(newYork.lines.filter { $0.mode == "metro" }.flatMap(\.badges))
        #expect(services.isSuperset(of: ["1", "2", "3", "4", "5", "6", "7", "A", "B", "C", "D", "E", "F", "G", "J", "L", "M", "N", "Q", "R", "S", "W", "Z", "SIR"]))
    }

    @Test func newYorkHasItsRailwaysAndFerries() throws {
        let newYork = try city("newyork")
        let names = Set(newYork.lines.flatMap { $0.name.components(separatedBy: " · ") })
        #expect(names.isSuperset(of: ["Babylon", "Port Jefferson", "Harlem", "Hudson", "New Haven", "Pascack Valley"]))
        #expect(newYork.lines.contains { $0.mode == "ferry" })
        #expect(newYork.stations.contains { $0.name == "Montauk" })
        #expect(newYork.entrances.count > 2_000)
        #expect(newYork.entrances.contains { $0.isStepFree })
    }

    @Test func aTrainReachesTheBranchesTheOldOverlayLacked() throws {
        let newYork = try city("newyork")
        // Ozone Park-Lefferts Blvd and Far Rockaway-Mott Av, twenty minutes apart on the A.
        for end in [CLLocation(latitude: 40.68595, longitude: -73.82579), CLLocation(latitude: 40.60399, longitude: -73.75540)] {
            let nearest = newYork.lines.filter { $0.badges.contains("A") }
                .flatMap { PolylineDecoder.decode($0.path) }
                .map { end.distance(from: CLLocation(latitude: $0.latitude, longitude: $0.longitude)) }.min()
            #expect((nearest ?? .infinity) < 150)
        }
    }

    @Test func aStationHasItsDaytimeLines() throws {
        let stations = try city("newyork").stations
        let timesSquare = try #require(stations.first { $0.name == "Times Sq-42 St" })
        #expect(Set(timesSquare.badges.compactMap(\.first)) == ["1", "2", "3", "7", "N", "Q", "R", "W", "S"])
        // The 4 stops here only at night.
        let spring = stations.filter { $0.name == "Spring St" }.flatMap(\.badges).compactMap(\.first)
        #expect(spring.contains("6") && !spring.contains("4"))
    }

    @Test(arguments: ["london", "washington", "paris", "tokyo", "chicago", "berlin"])
    func otherCitiesHaveLinesStationsAndEntrances(_ id: String) throws {
        let city = try city(id)
        #expect(Set(city.lines.map(\.color)).count >= 6)
        #expect(city.stations.count > 100)
        #expect(city.entrances.count > 100)
        #expect(city.lines.allSatisfy { UInt32($0.color, radix: 16) != nil && $0.color.count == 6 && abs($0.side) <= 6 })
    }

    /// Kilometres in the plain colour of their mode, which lines nobody has given a colour wear.
    @Test func mostRailwaysAndTheFerriesWithAColourWearIt() throws {
        func plainShare(_ id: String, _ mode: String, _ plain: String) throws -> Double {
            var all = 0.0, uncoloured = 0.0
            for line in try city(id).lines where line.mode == mode {
                let path = PolylineDecoder.decode(line.path)
                let length = zip(path, path.dropFirst()).reduce(0) { $0 + RadarGeometry.distance(from: $1.0, to: $1.1) }
                all += length
                if line.color == plain { uncoloured += length }
            }
            return uncoloured / max(all, 1)
        }
        #expect(try plainShare("london", "rail", "6B7A90") < 0.1)
        #expect(try plainShare("tokyo", "rail", "6B7A90") < 0.1)
        #expect(try plainShare("newyork", "ferry", "2F7FB8") < 0.3)
        #expect(try plainShare("auckland", "ferry", "2F7FB8") < 0.5)
        // The Staten Island Ferry's orange, and Southeastern's blue.
        #expect(try city("newyork").lines.contains { $0.mode == "ferry" && $0.color == "FF8330" })
        #expect(try city("london").lines.contains { $0.mode == "rail" && $0.color == "389CFF" })
    }

    @Test(arguments: TransitAtlas.buses.entries.map(\.id))
    func everyCitysBusesUnpack(_ id: String) throws {
        let entry = try #require(TransitAtlas.buses.entries.first { $0.id == id })
        #expect(TransitAtlas.buses.busCity(entry)?.lines.isEmpty == false)
    }

    @Test func busStreetsKnowTheirRoutes() throws {
        let buses = TransitAtlas.buses
        #expect(buses.entries.count > 140)
        for id in ["newyork", "london", "tokyo", "saopaulo"] {
            let entry = try #require(buses.entries.first { $0.id == id })
            let city = try #require(buses.busCity(entry))
            #expect(city.routes.count > 100 && city.lines.count > 1_000, "\(id)")
            #expect(city.lines.allSatisfy { !city.on($0).isEmpty && $0.path.count > 1 }, "\(id)")
        }
        let entry = try #require(buses.entries.first { $0.id == "newyork" })
        let newYork = try #require(buses.busCity(entry))
        // The M15 down Second Avenue at 14th Street, midway along a straight line of many blocks.
        let corner = CLLocationCoordinate2D(latitude: 40.7317, longitude: -73.9853)
        let hasM15 = newYork.lines.contains { street in
            newYork.on(street).contains { newYork.routes[$0] == "M15" } && zip(street.path, street.path.dropFirst()).contains { a, b in
                // No longer by way of the corner than straight on.
                RadarGeometry.distance(from: a, to: corner) + RadarGeometry.distance(from: corner, to: b) - RadarGeometry.distance(from: a, to: b) < 10
            }
        }
        #expect(hasM15)
    }

    /// The two streets `test_bus_atlas.py` packs, byte for byte: the script and the app agree on the format.
    @Test func readsWhatTheScriptPacks() throws {
        let packed = try #require(Data(base64Encoded: "CwAAAAIAAAAIAAAAAgAAAAIAAAAEAAAAAgAAAAUAAABbIk0xIiwiTTIiXQMCiLn0Ab/UwwP//wAA6AfoB9jYAgABAQA="))
        let city = try #require(BusCity(packed))
        #expect(city.routes == ["M1", "M2"])
        #expect(city.lines.map(city.label) == ["M1", "M1 · M2"])
        let ends = city.lines.map { [$0.path[0], $0.path[$0.path.count - 1]].map { [$0.latitude, $0.longitude] }.sorted { $0[0] < $1[0] } }
        for (found, meant) in zip(ends.joined(), [[40.06, -74.0], [40.07, -74.0], [40.05, -74.0], [40.06, -74.0]]) {
            #expect(abs(found[0] - meant[0]) < 0.00002 && abs(found[1] - meant[1]) < 0.00002)
        }
        // Cut short or scrambled it is nothing, never a crash.
        for size in 0..<packed.count { #expect(BusCity(packed.prefix(size)) == nil) }
        for at in packed.indices {
            var damaged = packed
            damaged[at] ^= 0xFF
            _ = BusCity(damaged)
        }
    }

    /// Streams that don't end together, or bytes no stream claims, are not a city, least of all an empty one.
    @Test func streamsThatDontMatchAreNoCity() throws {
        let packed = try #require(Data(base64Encoded: "CwAAAAIAAAAIAAAAAgAAAAIAAAAEAAAAAgAAAAUAAABbIk0xIiwiTTIiXQMCiLn0Ab/UwwP//wAA6AfoB9jYAgABAQA="))
        let sizes = (0..<8).map { Int(packed[$0 * 4]) }
        #expect(32 + sizes.reduce(0, +) == packed.count)
        /// The city with one stream's bytes replaced and its length to match.
        func with(_ part: Int, _ change: (Data) -> Data) -> Data {
            let start = 32 + sizes[..<part].reduce(0, +)
            let stream = change(Data(packed[start..<start + sizes[part]]))
            var data = packed
            data.replaceSubrange(start..<start + sizes[part], with: stream)
            data[part * 4] = UInt8(stream.count)
            return data
        }
        #expect(BusCity(with(1) { $0 }) != nil)
        #expect(BusCity(with(1) { _ in Data() }) == nil, "no counts, but geometry")
        for part in 1..<8 { #expect(BusCity(with(part) { $0 + [0] }) == nil, "stream \(part) goes on") }
        #expect(BusCity(packed + [0]) == nil, "bytes after the last stream")
        // Nothing in any stream is a city with no buses.
        let none = Data([2] + [UInt8](repeating: 0, count: 31)) + Data("[]".utf8)
        #expect(BusCity(none)?.lines.isEmpty == true)
    }

    @Test func aStreetsPlateIsInOrderAndShort() {
        #expect(BusCity.label(["M20", "M7", "M7"]) == "M7 · M20")
        #expect(BusCity.label(["5", "4", "3", "2"]) == "2 · 3 · 4 · 5")
        #expect(BusCity.label(["10", "2", "1", "3", "4", "5"]) == "1 · 2 · 3 +3")
        #expect(BusCity.label([]) == "")
    }

    @Test func citiesAreFoundByPlace() {
        let center = CLLocationCoordinate2D(latitude: 40.75, longitude: -73.98)
        #expect(atlas.entry(at: center)?.id == "newyork")
        #expect(atlas.entries(in: CameraBox(around: center, metres: 2_000), around: center).map(\.id) == ["newyork"])
        #expect(atlas.entry(at: CLLocationCoordinate2D(latitude: 0, longitude: -30)) == nil)
    }
}

@MainActor
struct TransitBadgeTests {
    @Test func aRowIsNamedByWhatItShows() {
        #expect(TransitBadge.row([["A", "0062CF"], ["C", "0062CF"]]) == "kova-transit-row|A~0062CF|C~0062CF")
        #expect(TransitBadge.row([]) == "")
        #expect(TransitBadge.row([["a|b~c", "000000"]]) == "kova-transit-row|a/b-c~000000")
    }

    @Test func aBusSignPutsLocalsFirstAndCountsTheRest() {
        #expect(TransitBadge.buses(["SIM1", "X27", "M55", "M20"]) == "kova-transit-bus|M55|M20|SIM1|+1")
    }

    @Test func everyNameDrawsAnImage() {
        for id in [TransitBadge.row([["A", "0062CF"], ["PATH", "004D9F"], ["", "FFD411"]]), TransitBadge.buses([]), TransitBadge.buses(["B44"]),
                   TransitBadge.entrance(label: "", isStepFree: true), TransitBadge.entrance(label: "B2", isStepFree: false)]
            + ["metro", "rail", "light_rail", "monorail", "tram", "ferry", "bus", "gondola"].map(TransitBadge.kind) {
            #expect(TransitBadge.image(named: id) != nil, "\(id)")
        }
        #expect(TransitBadge.image(named: "somebody-elses") == nil)
    }

    @Test func manyLinesWrapToASecondRow() throws {
        let one = try #require(TransitBadge.image(named: TransitBadge.row([["A", "0062CF"]])))
        let nine = try #require(TransitBadge.image(named: TransitBadge.row((1...9).map { ["\($0)", "D82233"] })))
        #expect(nine.size.height > one.size.height * 1.7)
        #expect(nine.size.width < one.size.width * 6)
    }

    @Test func lightBadgesTakeBlackLetters() {
        #expect(TransitBadge.usesDarkText(on: "F6BC26"))
        #expect(!TransitBadge.usesDarkText(on: "0062CF"))
        #expect(!TransitBadge.usesDarkText(on: "D82233"))
    }
}

@MainActor
struct TransitMapModelTests {
    private let midtown = CLLocationCoordinate2D(latitude: 40.7527, longitude: -73.985)

    private func wait(_ model: TransitMapModel, until isDone: (TransitMapContent) -> Bool) async throws {
        for _ in 0..<200 where !isDone(model.content) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(isDone(model.content))
    }

    @Test func busRoutesComeUpCloseAndGoAgain() async throws {
        let model = TransitMapModel(), directory = TransitDirectory()
        model.setOn(true, isDark: false)
        model.update(center: midtown, distance: TransitNetwork.busRouteMaxCameraDistance + 1_000, directory: directory, readsAloud: false)
        #expect(model.content.busRoutes.isEmpty)
        model.update(center: midtown, distance: 5_000, directory: directory, readsAloud: false)
        try await wait(model) { !$0.busRoutes.isEmpty }
        let revision = model.content.busRouteRevision
        model.update(center: CLLocationCoordinate2D(latitude: 40.74, longitude: -73.99), distance: 4_000, directory: directory, readsAloud: false)
        #expect(model.content.busRouteRevision == revision)
        model.update(center: midtown, distance: 60_000, directory: directory, readsAloud: false)
        #expect(model.content.busRoutes.isEmpty)
    }

    /// A city's streets whole took some 50 MB on the map: only those around the view go on it.
    @Test func onlyTheBusStreetsAroundTheViewAreDrawn() async throws {
        let atlas = TransitAtlas.buses
        let entry = try #require(atlas.entry(at: midtown)), city = try #require(atlas.busCity(entry))
        let need = TransitMapModel.busNeed(center: midtown, distance: 2_000, view: nil)
        let window = TransitMapModel.busWindow(for: need, distance: 2_000)
        #expect(window.contains(need))
        let drawn = TransitMapModel.BusStreets(city).features(in: window)
        #expect(!drawn.isEmpty && drawn.count < city.lines.count / 2)
        // Every street that reaches into the window, whole.
        let expected = city.lines.filter { CameraBox(line: $0.path, margin: 0)?.overlaps(window) == true }
        #expect(drawn.count == expected.count)
        guard case .lineString(let first) = drawn[0].geometry else { Issue.record("not a line"); return }
        #expect(first.coordinates.count == expected[0].path.count)
        #expect(TransitMapModel.BusStreets(nil).features(in: window).isEmpty)
    }

    @Test func busStreetsFollowALongPanAcrossTheCity() async throws {
        let model = TransitMapModel(), directory = TransitDirectory()
        let coney = CLLocationCoordinate2D(latitude: 40.5755, longitude: -73.9707)
        func reaches(_ place: CLLocationCoordinate2D, _ streets: [Feature]) -> Bool {
            let box = CameraBox(around: place, metres: 800)
            return streets.contains { street in
                guard case .lineString(let line) = street.geometry else { return false }
                return line.coordinates.contains(where: box.contains)
            }
        }
        model.setOn(true, isDark: false)
        model.update(center: midtown, distance: 2_000, directory: directory, readsAloud: false)
        try await wait(model) { reaches(midtown, $0.busRoutes) }
        #expect(!reaches(coney, model.content.busRoutes))
        model.update(center: coney, distance: 2_000, directory: directory, readsAloud: false)
        #expect(model.content.busRoutes.isEmpty, "far out of view: let go before the next are made")
        try await wait(model) { reaches(coney, $0.busRoutes) }
        #expect(!reaches(midtown, model.content.busRoutes))
        // Straight back, then off, while the streets are still being made: none of them turn up.
        model.update(center: midtown, distance: 2_000, directory: directory, readsAloud: false)
        let making = Array(model.loading.values)
        model.setOn(false, isDark: false)
        for load in making { await load.value }
        #expect(model.content.busRoutes.isEmpty)
    }

    /// Tilted, the map sees much farther ahead than its distance says, but not without end.
    @Test func aTiltedViewAsksForTheStreetsAhead() {
        let flat = TransitMapModel.busNeed(center: midtown, distance: 2_000, view: nil)
        let ahead = CameraBox(south: 40.75, west: -73.99, north: 40.785, east: -73.98)
        #expect(TransitMapModel.busNeed(center: midtown, distance: 2_000, view: ahead).contains(ahead))
        let horizon = CameraBox(south: 40.75, west: -80, north: 60, east: -60)
        let capped = TransitMapModel.busNeed(center: midtown, distance: 2_000, view: horizon)
        #expect(capped.contains(flat) && capped.north < 41)
    }

    /// Lost when bus stops moved from views to a map layer, which VoiceOver cannot see.
    @Test func voiceOverReadsTheNearestBusStops() async throws {
        let model = TransitMapModel(), directory = TransitDirectory()
        model.setOn(true, isDark: false)
        model.update(center: midtown, distance: 1_000, directory: directory, readsAloud: true)
        for _ in 0..<200 where model.nearbyBusStops.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect((1...20).contains(model.nearbyBusStops.count))
        let nearest = try #require(model.nearbyBusStops.first)
        #expect(RadarGeometry.distance(from: midtown, to: nearest.coordinate) < 300)
        #expect(!nearest.routes.isEmpty && nearest.spoken.contains(nearest.routes[0]))
        // Nobody listening, nothing worked out; there again as soon as VoiceOver is.
        model.update(center: midtown, distance: 1_000, directory: directory, readsAloud: false)
        #expect(model.nearbyBusStops.isEmpty)
        model.update(center: midtown, distance: 1_000, directory: directory, readsAloud: true)
        #expect(model.nearbyBusStops.first == nearest)
        model.update(center: midtown, distance: 20_000, directory: directory, readsAloud: true)
        #expect(model.nearbyBusStops.isEmpty)
    }

    @Test func aBusStopIsReadByItsNameThenItsRoutes() {
        let stop = { (id: String, lat: Double) in
            TransitMapModel.BusStopPlace(id: id, name: "Broadway & W 42 St", latitude: lat, longitude: -73.985, routes: ["M7", "M20"])
        }
        #expect(stop("a", 40.75).spoken == String(localized: "\("Broadway & W 42 St") bus stop") + ", M7, M20")
        let found = TransitMapModel.nearest([stop("far", 40.76), stop("b", 40.7530), stop("a", 40.7528)], to: midtown, distance: 600)
        #expect(found.map(\.id) == ["a", "b"])
    }

    @Test func drawsNothingUntilTurnedOn() {
        let model = TransitMapModel()
        model.update(center: midtown, distance: 5_000, directory: TransitDirectory(), readsAloud: false)
        #expect(model.content.railRevision == 0)
    }

    /// Flicked across the world: only the city the map ends on is unpacked and shown.
    @Test func citiesFlickedPastAreDropped() async throws {
        let model = TransitMapModel(), directory = TransitDirectory()
        model.setOn(true, isDark: false)
        let london = CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278), paris = CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522)
        for city in [london, paris, midtown] {
            model.update(center: city, distance: 5_000, directory: directory, readsAloud: false)
        }
        #expect(model.loading.count <= 4, "one city's rails and buses, and any it overlaps: \(model.loading.keys)")
        try await wait(model) { !$0.rail.lines.isEmpty && !$0.busRoutes.isEmpty }
        while let load = model.loading.values.first { await load.value }
        #expect(model.stations.allSatisfy { ServiceRegion.isWithinNYC($0.coordinate) || abs($0.latitude - 40.75) < 2 })
        #expect(model.content.railRevision == 1, "New York is the first thing drawn")
    }

    /// Transit off: what was drawn is let go, and a city still unpacking doesn't come back.
    @Test func turningOffLetsEverythingGo() async throws {
        let model = TransitMapModel(), directory = TransitDirectory()
        model.setOn(true, isDark: false)
        model.update(center: midtown, distance: 900, directory: directory, readsAloud: true)
        let started = Array(model.loading.values)
        #expect(!started.isEmpty)
        model.setOn(false, isDark: false)
        #expect(model.loading.isEmpty)
        for load in started { await load.value }
        #expect(model.content.rail.lines.isEmpty && model.content.busRoutes.isEmpty && model.content.buses.isEmpty)

        model.setOn(true, isDark: false)
        model.update(center: midtown, distance: 900, directory: directory, readsAloud: true)
        try await wait(model) { !$0.rail.lines.isEmpty && !$0.busRoutes.isEmpty && !$0.buses.isEmpty }
        #expect(!model.stations.isEmpty)
        #expect(!model.nearbyBusStops.isEmpty)
        model.setOn(false, isDark: false)
        #expect(model.content.rail.lines.isEmpty && model.content.busRoutes.isEmpty && model.content.buses.isEmpty)
        #expect(model.stations.isEmpty && model.nearbyBusStops.isEmpty)
    }

    /// The files are looked up when Transit is first turned on, not with the map screen.
    @Test func theAtlasesAreNotOpenedUntilTransitIsOn() {
        var opened: [String] = []
        func open(_ name: String, _ atlas: TransitAtlas) -> TransitAtlas { opened.append(name); return atlas }
        let model = TransitMapModel(atlas: open("rail", .shared), busAtlas: open("bus", .buses))
        model.setOn(false, isDark: true)
        model.update(center: midtown, distance: 5_000, directory: TransitDirectory(), readsAloud: false)
        #expect(opened.isEmpty)
        model.setOn(true, isDark: true)
        model.update(center: midtown, distance: 5_000, directory: TransitDirectory(), readsAloud: false)
        #expect(opened.sorted() == ["bus", "rail"])
    }

    @Test func aCityLoadsOnceAndStaysWhilePanning() async throws {
        let model = TransitMapModel(), directory = TransitDirectory()
        model.setOn(true, isDark: false)
        model.update(center: midtown, distance: 5_000, directory: directory, readsAloud: false)
        try await wait(model) { !$0.rail.lines.isEmpty }
        let revision = model.content.railRevision
        #expect(!model.stations.isEmpty)
        model.update(center: CLLocationCoordinate2D(latitude: 40.70, longitude: -73.95), distance: 4_000, directory: directory, readsAloud: false)
        #expect(model.content.railRevision == revision)
        // Out at sea, then too far out.
        model.update(center: CLLocationCoordinate2D(latitude: 30, longitude: -40), distance: 4_000, directory: directory, readsAloud: false)
        #expect(model.content.rail.lines.isEmpty)
    }

    @Test func newYorksBusStopsComeWithTheirRoutesAndOnlyUpClose() async throws {
        let model = TransitMapModel(), directory = TransitDirectory()
        model.setOn(true, isDark: false)
        model.update(center: midtown, distance: 9_000, directory: directory, readsAloud: false)
        #expect(model.content.buses.isEmpty)
        model.update(center: midtown, distance: 900, directory: directory, readsAloud: false)
        try await wait(model) { $0.buses.count > 5_000 }
        model.update(center: midtown, distance: 9_000, directory: directory, readsAloud: false)
        #expect(model.content.buses.isEmpty)
    }

    @Test func aTablesPlatformsAreOneStationInItsLinesColours() {
        func stop(_ id: String, _ latitude: Double, _ routes: [String]) -> TransitStop {
            TransitStop(agency: "mdt", agencyName: "Miami-Dade Transit", stopID: id, name: "Brickell", latitude: latitude, longitude: -80.195, mode: "metro", routes: routes)
        }
        let line = TransitLine(agency: "mdt", lineID: "1:0", name: "GRN", color: "00FF00", mode: "metro", path: [[-80.2, 25.7], [-80.1, 25.8]])
        let got = TransitMapModel.stations([stop("a", 25.764, ["GRN"]), stop("b", 25.7641, ["GRN", "OGN"]), stop("c", 25.9, [])], lines: [line])
        #expect(got.count == 2)
        #expect(got.first?.badges == [["GRN", "00FF00"]])
    }

    @Test func everyLayerIsStyledOnItsOwnSource() {
        let layers = MapboxTransitLayers.layers(isDark: true, cities: [[40, -75, 41, -73]])
        let ids = layers.compactMap { $0["id"] as? String }
        #expect(Set(ids).count == layers.count)
        #expect(Set(MapboxTransitLayers.stationLayerIDs).isSubset(of: ids))
        #expect(JSONSerialization.isValidJSONObject(layers))
    }
}
