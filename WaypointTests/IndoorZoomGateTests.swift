import CoreLocation
import Foundation
import Testing
@testable import Waypoint

@MainActor
struct IndoorZoomGateTests {
    // MARK: Zoom hysteresis

    @Test func entersOnlyPastTheEnterDistance() {
        var gate = IndoorZoomGate()
        do { let crossed = gate.update(distance: 3_000); #expect(!crossed) }
        #expect(!gate.isActive)
        do { let crossed = gate.update(distance: IndoorZoomGate.enterDistance + 1); #expect(!crossed) }
        #expect(!gate.isActive)
        do { let crossed = gate.update(distance: IndoorZoomGate.enterDistance); #expect(crossed) }
        #expect(gate.isActive)
    }

    @Test func staysInsideBetweenTheThresholds() {
        var gate = IndoorZoomGate()
        gate.update(distance: 900)
        // Zooming back out across the enter line keeps the plan and the floor picker up.
        do { let crossed = gate.update(distance: IndoorZoomGate.enterDistance + 200); #expect(!crossed) }
        #expect(gate.isActive)
        do { let crossed = gate.update(distance: IndoorZoomGate.exitDistance); #expect(!crossed) }
        #expect(gate.isActive)
        do { let crossed = gate.update(distance: IndoorZoomGate.exitDistance + 1); #expect(crossed) }
        #expect(!gate.isActive)
    }

    @Test func aWobblingPinchAtTheBoundaryNeverFlickers() {
        var gate = IndoorZoomGate()
        gate.update(distance: IndoorZoomGate.enterDistance - 10)
        var crossings = 0
        for step in 0..<200 {
            let wobble = IndoorZoomGate.enterDistance + (step.isMultiple(of: 2) ? 120 : -120)
            let crossed = gate.update(distance: wobble)
            if crossed { crossings += 1 }
        }
        #expect(crossings == 0)
        #expect(gate.isActive)
    }

    @Test func exitIsWiderThanEnter() {
        #expect(IndoorZoomGate.exitDistance > IndoorZoomGate.enterDistance)
        #expect(IndoorZoomGate.enterDistance == IndoorViewModel.maxCameraDistance)
    }

    @Test func resetGoesBackOutside() {
        var gate = IndoorZoomGate()
        gate.update(distance: 500)
        gate.reset()
        #expect(!gate.isActive)
    }

    // MARK: Venue matching

    let mall = KnownVenue(name: "Mall", shortName: "Mall",
                          center: CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0), radius: 200)
    let kiosk = KnownVenue(name: "Kiosk Hall", shortName: "Kiosk",
                           center: CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0), radius: 50)

    /// A point `metres` east of the mall's centre.
    func east(_ metres: Double) -> CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: 40.0, longitude: -74.0 + metres / (111_320 * cos(40.0 * .pi / 180)))
    }

    @Test func entersAVenueInsideItsRadius() {
        #expect(IndoorZoomGate.venue(at: east(150), current: nil, in: [mall]) == mall)
        #expect(IndoorZoomGate.venue(at: east(230), current: nil, in: [mall]) == nil)
    }

    @Test func keepsTheVenueWhilePanningAlongItsEdge() {
        #expect(IndoorZoomGate.venue(at: east(230), current: mall, in: [mall]) == mall)
        #expect(IndoorZoomGate.venue(at: east(200 * IndoorZoomGate.venueExitScale - 5), current: mall, in: [mall]) == mall)
    }

    @Test func letsGoOncePannedWellAway() {
        #expect(IndoorZoomGate.venue(at: east(200 * IndoorZoomGate.venueExitScale + 20), current: mall, in: [mall]) == nil)
    }

    @Test func aSmallerVenueInsideStillWins() {
        #expect(IndoorZoomGate.venue(at: east(10), current: mall, in: [mall, kiosk]) == kiosk)
    }

    @Test func aVenueGoneFromTheDirectoryIsDropped() {
        #expect(IndoorZoomGate.venue(at: east(10), current: kiosk, in: [mall]) == mall)
    }

    // MARK: The view model

    @Test func viewModelUsesTheHysteresis() {
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let center = CLLocationCoordinate2D(latitude: 40.6413, longitude: -73.7781)
        model.cameraChanged(center: center, distance: 2_000)
        #expect(!model.isInIndoorRange)
        model.cameraChanged(center: center, distance: 1_200)
        #expect(model.isInIndoorRange)
        model.cameraChanged(center: center, distance: 1_600)
        #expect(model.isInIndoorRange)
        model.cameraChanged(center: center, distance: 1_900)
        #expect(!model.isInIndoorRange)
        #expect(!model.isShowing)
    }

    @Test func liveCameraPassesOnTheExitCrossingOnly() {
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let center = CLLocationCoordinate2D(latitude: 40.6413, longitude: -73.7781)
        let start = Date()
        model.cameraMoving(center: center, distance: 1_000, now: start)
        #expect(model.isInIndoorRange)
        // Inside the hysteresis band the live camera doesn't count as leaving.
        model.cameraMoving(center: center, distance: 1_600, now: start.addingTimeInterval(1))
        #expect(model.isInIndoorRange)
        model.cameraMoving(center: center, distance: 1_800, now: start.addingTimeInterval(1.05))
        #expect(!model.isInIndoorRange)
    }
}
