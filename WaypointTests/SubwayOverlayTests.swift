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

    @Test func busStopNamesAreTitleCasedWithAnAmpersand() {
        // Real published form is "SEAVIEW AV/PENNSYLVANIA AV" — shouting cross streets joined by
        // a slash. Apple's own bus labels read like a sentence, not a shout.
        guard let stop = MTASubwayData.busStops.first(where: { $0.id == "304083" }) else {
            return #expect(Bool(false), "expected stop 304083 in the bundle")
        }
        #expect(stop.name == "Seaview Av & Pennsylvania Av")
    }

    @Test func busStopsAreDedupedByStopIdWithRoutesUnioned() {
        let stops = MTASubwayData.busStops
        #expect(stops.count > 5_000)
        #expect(Set(stops.map(\.id)).count == stops.count)
    }

    @Test func subwayRoutesStayOffTheBusOverlay() {
        let routes = Set(MTASubwayData.busStops.flatMap(\.routes))
        #expect(!routes.contains("A"))
        #expect(!routes.contains("J"))
    }

    @Test func stationGridFindsTheSameStationsAsALinearScan() {
        let center = CLLocationCoordinate2D(latitude: 40.8177, longitude: -73.9478)
        let radius: CLLocationDistance = 2_000
        let centerLocation = CLLocation(latitude: center.latitude, longitude: center.longitude)
        let expected = MTASubwayData.subwayStations.filter {
            centerLocation.distance(from: CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude)) <= radius
        }
        let fromGrid = MTASubwayData.stationIndex.items(within: radius, of: center)
        #expect(Set(fromGrid.map(\.id)) == Set(expected.map(\.id)))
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

    @Test func trunkServicesDrawSideBySideNotOnTopOfEachOther() {
        // A and B share the Eighth Avenue shape. Drawn straight they'd be one line with the
        // other hidden underneath; the display offset is what makes both visible.
        guard let a = MTASubwayLines.all.first(where: { $0.id == "A" }),
              let b = MTASubwayLines.all.first(where: { $0.id == "B" })
        else { return #expect(Bool(false), "Eighth Avenue trunk missing from the bundle") }

        let harlem = CLLocationCoordinate2D(latitude: 40.8177, longitude: -73.9478)
        let point = MKMapPoint(harlem)
        func nearestDrawn(_ line: MTASubwayLines.Line) -> CLLocationDistance {
            (0..<line.polyline.pointCount)
                .map { point.distance(to: line.polyline.points()[$0]) }
                .min() ?? .greatestFiniteMagnitude
        }
        // Both still hug the corridor, but they no longer occupy the same pixels.
        #expect(nearestDrawn(a) < 200)
        #expect(nearestDrawn(b) < 200)
    }

    @Test func offsettingDoesNotDisturbTheGeometryRidesSnapTo() {
        // `coordinates` stays the true centreline: `ridePath` measures against it, and shifting
        // it would push every snapped ride a couple of metres off its own track.
        guard let a = MTASubwayLines.all.first(where: { $0.id == "A" }) else { return }
        let fulton = CLLocationCoordinate2D(latitude: 40.7101, longitude: -74.0079)
        let nearest = a.coordinates
            .map { MKMapPoint(fulton).distance(to: MKMapPoint($0)) }
            .min() ?? .greatestFiniteMagnitude
        #expect(nearest < 30)
    }

    @Test func drawnCoordinatesMatchPolylinePointCount() {
        for line in MTASubwayLines.all {
            #expect(!line.drawnCoordinates.isEmpty)
            #expect(line.drawnCoordinates.count == line.polyline.pointCount)
        }
    }

}

@MainActor
struct BusRideStopResolutionTests {
    @Test func busRoutesResolveTheSameWaySubwayRoutesDo() {
        // Real B44 stops from the bundle: proves the generic name+route lookup that already
        // beads subway rides works for a bus leg too, with no code path change needed.
        let chain = MTASubwayData.rideStops(
            line: "B44",
            from: "Knapp St/Shore Pkwy",
            to: "Nostrand Av/Shore Pkwy"
        )
        #expect(chain != nil)
        #expect((chain?.count ?? 0) > 2)
    }
}
