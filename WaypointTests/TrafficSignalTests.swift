import CoreLocation
import Testing
@testable import Waypoint

struct TrafficSignalTests {
    @Test func parsesLightsAndStopSigns() throws {
        let reply = Data(#"{"elements":[{"type":"node","id":1,"lat":28.5,"lon":-81.4,"tags":{"highway":"traffic_signals"}},{"type":"node","id":2,"lat":28.51,"lon":-81.4,"tags":{"highway":"stop"}},{"type":"node","id":3}]}"#.utf8)
        let signals = try #require(TrafficSignalService.parseOverpass(reply))
        #expect(signals.map(\.kind) == [.light, .stop])
        #expect(TrafficSignalService.parseOverpass(Data("busy".utf8)) == nil)
    }

    @Test func keepsOnlySignalsOnTheRouteAndNearTheDriver() {
        // A road running north; one light on it, one a block east, one on it but far ahead.
        let route = RouteLineMeasure([CLLocationCoordinate2D(latitude: 28.50, longitude: -81.40),
                                      CLLocationCoordinate2D(latitude: 28.60, longitude: -81.40)])
        let on = TrafficSignal(id: 1, latitude: 28.505, longitude: -81.40, kind: .light)
        let side = TrafficSignal(id: 2, latitude: 28.505, longitude: -81.399, kind: .light)
        let far = TrafficSignal(id: 3, latitude: 28.59, longitude: -81.40, kind: .stop)
        let kept = TrafficSignalService.signals([on, side, far], on: route)
        #expect(kept.map(\.id) == [1, 3])
        let here = CLLocationCoordinate2D(latitude: 28.50, longitude: -81.40)
        #expect(TrafficSignalService.nearest(kept, to: here).map(\.id) == [1])
        // The light at a camera being warned about gives way to it; one further on doesn't.
        #expect(TrafficSignalService.nearest(kept, to: here, clearOf: on.coordinate).isEmpty)
        #expect(TrafficSignalService.nearest(kept, to: here, clearOf: far.coordinate).map(\.id) == [1])
    }
}
