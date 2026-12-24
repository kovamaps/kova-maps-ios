import CoreLocation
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

    @Test func drawsNothingUntilTurnedOn() {
        let model = TransitMapModel()
        model.update(center: midtown, distance: 5_000, directory: TransitDirectory())
        #expect(model.content.railRevision == 0)
    }

    @Test func aCityLoadsOnceAndStaysWhilePanning() async throws {
        let model = TransitMapModel(), directory = TransitDirectory()
        model.setOn(true, isDark: false)
        model.update(center: midtown, distance: 5_000, directory: directory)
        try await wait(model) { !$0.rail.lines.isEmpty }
        let revision = model.content.railRevision
        #expect(!model.stations.isEmpty)
        model.update(center: CLLocationCoordinate2D(latitude: 40.70, longitude: -73.95), distance: 4_000, directory: directory)
        #expect(model.content.railRevision == revision)
        // Out at sea, then too far out.
        model.update(center: CLLocationCoordinate2D(latitude: 30, longitude: -40), distance: 4_000, directory: directory)
        #expect(model.content.rail.lines.isEmpty)
    }

    @Test func newYorksBusStopsComeWithTheirRoutesAndOnlyUpClose() async throws {
        let model = TransitMapModel(), directory = TransitDirectory()
        model.setOn(true, isDark: false)
        model.update(center: midtown, distance: 9_000, directory: directory)
        #expect(model.content.buses.isEmpty)
        model.update(center: midtown, distance: 900, directory: directory)
        try await wait(model) { $0.buses.count > 5_000 }
        model.update(center: midtown, distance: 9_000, directory: directory)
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
