import CoreLocation
import MapKit
import Testing
@testable import Waypoint

@MainActor
struct SubwayOverlayTests {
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

    @Test func ridesSnapToTheTrueCentreline() {
        guard let a = MTASubwayLines.all.first(where: { $0.id == "A" }) else { return }
        let fulton = CLLocationCoordinate2D(latitude: 40.7101, longitude: -74.0079)
        let nearest = a.coordinates
            .map { MKMapPoint(fulton).distance(to: MKMapPoint($0)) }
            .min() ?? .greatestFiniteMagnitude
        #expect(nearest < 30)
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
