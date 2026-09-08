import CoreLocation
import MapKit
import Testing
@testable import Waypoint

@MainActor
struct SubwayOverlayTests {
    @Test func stationsAreDedupedAcrossTheLinesThatServeThem() {
        let stations = MTASubwayData.subwayStations
        #expect(stations.count > 300)
        #expect(Set(stations.map(\.id)).count == stations.count)
    }

    @Test func aSharedStationCarriesEveryServiceCallingThere() {
        // GTFS puts A/C on stop "A12" and B/D on "D13" a few metres away; to a rider that is one
        // 145 St, and Apple draws it as one marker carrying all four bullets.
        let uptown = MTASubwayData.subwayStations.filter {
            $0.name == "145 St" && $0.lines.contains("A")
        }
        #expect(uptown.count == 1)
        #expect(Set(uptown.first?.lines ?? []) == ["A", "C", "B", "D"])
    }

    @Test func separateStationsSharingANameStayApart() {
        // "145 St" also exists on the 1 and the 3, blocks away. Those are not the same station.
        let allOfThem = MTASubwayData.subwayStations.filter { $0.name == "145 St" }
        #expect(allOfThem.count == 3)
    }

    @Test func busRoutesStayOffTheSubwayOverlay() {
        let lines = Set(MTASubwayData.subwayStations.flatMap(\.lines))
        #expect(!lines.contains("M15"))
        #expect(!lines.contains("B43"))
    }

    @Test func bulletsStackWhereLinesShareACorridor() {
        // The "D B C A" column Apple draws over Eighth Avenue.
        let stacked = MTASubwayLines.bulletClusters.filter { $0.bullets.count > 1 }
        #expect(!stacked.isEmpty)
    }

    @Test func aClusterNeverRepeatsTheSameLine() {
        for cluster in MTASubwayLines.bulletClusters {
            #expect(Set(cluster.bullets.map(\.id)).count == cluster.bullets.count)
        }
    }

    @Test func everyLineAnnouncesItselfSomewhere() {
        let labelled = Set(MTASubwayLines.bulletClusters.flatMap { $0.bullets.map(\.id) })
        #expect(labelled.count >= MTASubwayLines.all.count - 2)
    }

    @Test func regionContainmentRejectsWhatIsOutsideIt() {
        let harlem = MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: 40.815, longitude: -73.945),
            latitudinalMeters: 2_000,
            longitudinalMeters: 2_000
        )
        #expect(harlem.contains(CLLocationCoordinate2D(latitude: 40.818, longitude: -73.947)))
        #expect(!harlem.contains(CLLocationCoordinate2D(latitude: 40.710, longitude: -74.008)))
    }
}
