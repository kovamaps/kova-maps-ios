import CoreLocation
import MapKit
import Testing
@testable import Waypoint

@MainActor
struct TrackAlignmentTests {
    private let fultonSt = CLLocationCoordinate2D(latitude: 40.7101, longitude: -74.0079)
    private let oneThirtyFifthSt = CLLocationCoordinate2D(latitude: 40.8177, longitude: -73.9478)
    private let leffertsBlvd = CLLocationCoordinate2D(latitude: 40.6858, longitude: -73.8259)

    private func straightLine(_ a: CLLocationCoordinate2D, _ b: CLLocationCoordinate2D) -> Double {
        MKMapPoint(a).distance(to: MKMapPoint(b))
    }

    @Test func snapsAnEighthAvenueRideToTheTrack() {
        let path = MTASubwayLines.ridePath(
            line: "A",
            from: fultonSt,
            to: oneThirtyFifthSt,
            referenceLength: straightLine(fultonSt, oneThirtyFifthSt)
        )
        #expect(path != nil)
        // The whole point: far more points than Google's near-straight run between stations.
        #expect((path?.count ?? 0) > 20)
    }

    @Test func anchorsToTheSuppliedEndpoints() {
        let path = MTASubwayLines.ridePath(
            line: "A",
            from: fultonSt,
            to: oneThirtyFifthSt,
            referenceLength: straightLine(fultonSt, oneThirtyFifthSt)
        )
        // A gap between the ride and its walking legs would be worse than the curves being fixed.
        #expect(path?.first?.latitude == fultonSt.latitude)
        #expect(path?.last?.latitude == oneThirtyFifthSt.latitude)
    }

    @Test func rejectsABranchTheBundleDoesNotCover() {
        // The bundled A is Inwood–Far Rockaway; Lefferts is over a kilometre off it.
        let path = MTASubwayLines.ridePath(
            line: "A",
            from: fultonSt,
            to: leffertsBlvd,
            referenceLength: straightLine(fultonSt, leffertsBlvd)
        )
        #expect(path == nil)
    }

    @Test func rejectsAnUnknownLine() {
        let path = MTASubwayLines.ridePath(
            line: "M14A-SBS",
            from: fultonSt,
            to: oneThirtyFifthSt,
            referenceLength: straightLine(fultonSt, oneThirtyFifthSt)
        )
        #expect(path == nil)
    }

    @Test func rejectsWhenTheSliceRunsFarLongerThanTheRide() {
        // A reference length ten times too small means the two ends projected somewhere absurd.
        let path = MTASubwayLines.ridePath(
            line: "A",
            from: fultonSt,
            to: oneThirtyFifthSt,
            referenceLength: straightLine(fultonSt, oneThirtyFifthSt) / 10
        )
        #expect(path == nil)
    }

    @Test func walkingLegsKeepGoogleGeometry() {
        var segment = TransitSegment(
            coordinates: [fultonSt, oneThirtyFifthSt],
            range: 0..<2,
            isWalk: true,
            lineLabel: nil,
            providerColor: nil,
            isSubway: false
        )
        segment.snapToTrackAlignment()
        #expect(segment.drawnCoordinates == nil)
    }

    @Test func subwayLegsPickUpTheAlignment() {
        var segment = TransitSegment(
            coordinates: [fultonSt, oneThirtyFifthSt],
            range: 0..<2,
            isWalk: false,
            lineLabel: "A",
            providerColor: nil,
            isSubway: true
        )
        segment.snapToTrackAlignment()
        #expect((segment.drawnCoordinates?.count ?? 0) > 20)
    }
}
