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

    @Test func wouldBeActiveDoesNotChangeTheGate() {
        var gate = IndoorZoomGate()
        #expect(gate.wouldBeActive(distance: 1_000))
        #expect(!gate.isActive)
        gate.update(distance: 1_000)
        #expect(gate.wouldBeActive(distance: 1_600))
        #expect(!gate.wouldBeActive(distance: 1_800))
        #expect(gate.isActive)
    }

    // MARK: Floor picker visibility

    /// The plan's opacity as `IndoorPlanLayers` draws it (linear through `fadeIn`).
    func opacity(distance: Double, latitude: Double, height: Double) -> Double {
        let zoom = MapboxCameraBridge.zoom(distance: distance, latitude: latitude, height: height)
        let fade = IndoorPlanLayers.fadeIn
        return min(1, max(0, (zoom - fade.start) / (fade.end - fade.start)))
    }

    @Test(arguments: [(40.7, 844.0), (40.7, 600.0), (25.8, 956.0), (47.4, 1_180.0), (61.2, 700.0), (1.36, 844.0)])
    func pickerNeverStandsOverAnInvisiblePlan(latitude: Double, height: Double) {
        var shown = false
        // Zoom in from far out, then back out, in 10 m steps.
        let path = Array(stride(from: 4_000.0, through: 200, by: -10)) + Array(stride(from: 200.0, through: 4_000, by: 10))
        var appearances = 0
        for distance in path {
            let next = IndoorZoomGate.planShown(distance: distance, latitude: latitude, viewportHeight: height, wasShown: shown)
            if next && !shown { appearances += 1 }
            shown = next
            if shown { #expect(opacity(distance: distance, latitude: latitude, height: height) > 0.04) }
        }
        #expect(appearances == 1)
        // Fully faded in, it is always shown.
        let near = MapboxCameraBridge.distance(zoom: IndoorPlanLayers.fadeIn.end, latitude: latitude, height: height)
        #expect(IndoorZoomGate.planShown(distance: near, latitude: latitude, viewportHeight: height, wasShown: false))
    }

    @Test func pickerHasItsOwnHysteresisAroundTheFade() {
        let lat = 40.7, h = 844.0
        let fade = IndoorPlanLayers.fadeIn
        func at(_ progress: Double) -> Double {
            MapboxCameraBridge.distance(zoom: fade.start + progress * (fade.end - fade.start), latitude: lat, height: h)
        }
        #expect(!IndoorZoomGate.planShown(distance: at(0.1), latitude: lat, viewportHeight: h, wasShown: false))
        #expect(IndoorZoomGate.planShown(distance: at(0.26), latitude: lat, viewportHeight: h, wasShown: false))
        #expect(IndoorZoomGate.planShown(distance: at(0.1), latitude: lat, viewportHeight: h, wasShown: true))
        #expect(!IndoorZoomGate.planShown(distance: at(0.0), latitude: lat, viewportHeight: h, wasShown: true))
    }

    @Test func pickerWaitsForVisibleWallsBeforeShopfrontLabels() {
        let fade = IndoorPlanLayers.fadeIn
        let entry = fade.start + IndoorZoomGate.pickerShowFade * (fade.end - fade.start)
        #expect(entry > fade.start)
        #expect(entry < IndoorPlanLayers.Tier.wanted.minZoom)
        #expect(fade.end < IndoorPlanLayers.Tier.shopfront.minZoom)
        #expect(IndoorPlanLayers.Tier.kiosk.minZoom < IndoorPlanLayers.Tier.services.minZoom)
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

    @Test func theVenueNextDoorTakesOverOnceItsCentreIsNearer() {
        let next = KnownVenue(name: "Next", shortName: "Next", center: east(300), radius: 210)
        #expect(IndoorZoomGate.venue(at: east(120), current: mall, in: [mall, next]) == mall)
        #expect(IndoorZoomGate.venue(at: east(195), current: mall, in: [mall, next]) == next, "both hold it, but it is 90 m nearer")
        #expect(IndoorZoomGate.venue(at: east(230), current: mall, in: [mall, next]) == next)
        #expect(IndoorZoomGate.venue(at: east(230), current: next, in: [mall, next]) == next)
    }

    @Test func panningBetweenNeighboursDoesNotFlip() {
        let next = KnownVenue(name: "Next", shortName: "Next", center: east(300), radius: 210)
        for x in [145.0, 155] {
            #expect(IndoorZoomGate.venue(at: east(x), current: mall, in: [mall, next]) == mall)
            #expect(IndoorZoomGate.venue(at: east(x), current: next, in: [mall, next]) == next)
        }
    }

    @Test func aVenueInsideAnotherIsKeptPastItsEdge() {
        #expect(IndoorZoomGate.venue(at: east(55), current: kiosk, in: [mall, kiosk]) == kiosk)
        #expect(IndoorZoomGate.venue(at: east(55), current: mall, in: [mall, kiosk]) == mall)
        #expect(IndoorZoomGate.venue(at: east(70), current: kiosk, in: [mall, kiosk]) == mall)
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

    @Test func mixedLiveAndSettledCamerasAgree() {
        // Live far out, settled close (indoor on), then live out past the exit: must leave.
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let center = CLLocationCoordinate2D(latitude: 40.6413, longitude: -73.7781)
        let start = Date()
        model.cameraMoving(center: center, distance: 2_000, now: start)
        model.cameraChanged(center: center, distance: 1_200)
        #expect(model.isInIndoorRange)
        model.cameraMoving(center: center, distance: 1_900, now: start.addingTimeInterval(0.01))
        #expect(!model.isInIndoorRange)
        #expect(!model.isPlanShown)
        // And the other way: settled far, live back in at once.
        model.cameraChanged(center: center, distance: 2_500)
        model.cameraMoving(center: center, distance: 900, now: start.addingTimeInterval(0.02))
        #expect(model.isInIndoorRange)
        #expect(model.isPlanShown)
    }

    @Test func pickerHidesInTheHysteresisBandButIndoorStaysOn() {
        let model = IndoorViewModel(service: IndoorMapService(session: StubURLProtocol.session()))
        let center = CLLocationCoordinate2D(latitude: 40.6413, longitude: -73.7781)
        model.viewportHeight = 844
        model.cameraChanged(center: center, distance: 1_350)
        #expect(model.isInIndoorRange)
        #expect(!model.isPlanShown)
        model.cameraChanged(center: center, distance: 900)
        #expect(model.isPlanShown)
        model.cameraChanged(center: center, distance: 1_600)
        #expect(model.isInIndoorRange)
        #expect(!model.isPlanShown)
    }

    // MARK: Floor-plan footprint hysteresis

    /// A square terminal `size` metres across whose west wall is `west` metres east of 40N 74W.
    func terminal(_ id: Int64, west: Double, size: Double = 200) -> (footprint: IndoorFeature, contents: [IndoorFeature]) {
        let s = 0.5 * size / 111_320
        let a = east(west), b = east(west + size)
        let ring = [CLLocationCoordinate2D(latitude: 40 - s, longitude: a.longitude),
                    CLLocationCoordinate2D(latitude: 40 - s, longitude: b.longitude),
                    CLLocationCoordinate2D(latitude: 40 + s, longitude: b.longitude),
                    CLLocationCoordinate2D(latitude: 40 + s, longitude: a.longitude)]
        return (IndoorFeature(id: id, kind: .footprint, name: "T\(id)", levels: [], coordinates: ring, isArea: true), [])
    }

    func pick(_ outlines: [(footprint: IndoorFeature, contents: [IndoorFeature])], at metres: Double,
              keeping: Int64?) -> Int64? {
        IndoorViewModel.selectVenue(from: outlines, around: east(metres), radius: 220, keeping: keeping)?.footprint.id
    }

    @Test func adjacentTerminalsDontSwapAtTheirSharedWall() {
        // T1 spans 0–200 m, T2 200–400 m: they touch at 200 m.
        let both = [terminal(1, west: 0), terminal(2, west: 200)]
        #expect(pick(both, at: 100, keeping: nil) == 1)
        // Just across the wall, the plan shown stays.
        #expect(pick(both, at: 210, keeping: 1) == 1)
        #expect(pick(both, at: 235, keeping: 1) == 1)
        // Well into T2, it switches.
        #expect(pick(both, at: 260, keeping: 1) == 2)
        // And back the other way the same.
        #expect(pick(both, at: 190, keeping: 2) == 2)
        #expect(pick(both, at: 140, keeping: 2) == 1)
    }

    @Test func boundaryWobbleNeverSwapsPlans() {
        let both = [terminal(1, west: 0), terminal(2, west: 200)]
        var shown: Int64? = pick(both, at: 150, keeping: nil)
        var swaps = 0
        for step in 0..<100 {
            let next = pick(both, at: step.isMultiple(of: 2) ? 185 : 215, keeping: shown)
            if next != shown { swaps += 1 }
            shown = next
        }
        #expect(swaps == 0)
        #expect(shown == 1)
    }

    @Test func aShownPlanOutlastsTheRadiusWhenPanningAway() {
        let one = [terminal(1, west: 0)]
        // 250 m past the east wall: outside the 220 m radius, inside 1.3×.
        #expect(pick(one, at: 450, keeping: nil) == nil)
        #expect(pick(one, at: 450, keeping: 1) == 1)
        #expect(pick(one, at: 200 + 220 * IndoorZoomGate.venueExitScale + 20, keeping: 1) == nil)
    }

    @Test func aKeptPlanIsDroppedWhenItsOutlineIsGone() {
        #expect(pick([terminal(2, west: 200)], at: 210, keeping: 1) == 2)
    }

    @Test func anExplicitDirectoryPickInTheNextTerminalWins() {
        // T1 shown; a directory row 20 m inside T2, camera arrived on it.
        let both = [terminal(1, west: 0), terminal(2, west: 200)]
        let keep = IndoorViewModel.venueToKeep(current: 1, pending: 2)
        #expect(keep == 2)
        #expect(pick(both, at: 220, keeping: keep) == 2)
        // Without the pick, ordinary panning to the same spot keeps T1.
        #expect(pick(both, at: 220, keeping: IndoorViewModel.venueToKeep(current: 1, pending: nil)) == 1)
    }

    // MARK: Directory pick → building → floor, end to end of the decisions

    /// A directory row 20 m inside T2 while T1 shows: the request it leaves, the building picked
    /// once the camera is there, and the floor that building then shows.
    func arrive(with poi: IndoorPOI, previous: Double?, t2Levels: [Double] = [1, 2, 3], t2Default: Double = 1)
        -> (venue: Int64?, level: Double?, pendingDone: Bool) {
        let both = [terminal(1, west: 0), terminal(2, west: 200)]
        let owner = IndoorViewModel.owner(of: poi.coordinate, among: both.map(\.footprint))
        let pending = IndoorViewModel.pendingFocus(for: poi, owner: owner, expires: .distantFuture)
        // `pendingOwnerReached`: the camera has landed on the row.
        let venue = pick(both, at: 220, keeping: IndoorViewModel.venueToKeep(current: 1, pending: pending?.owner))
        // A new venue starts from no floor (`reset`), as `apply` does on a switch.
        let start = venue == 1 ? previous : nil
        let floors = venue == pending?.owner ? pending?.floors : nil
        let arrival = IndoorViewModel.floorOnArrival(pendingFloors: floors, levels: t2Levels, previous: start,
                                                     defaultLevel: t2Default)
        return (venue, arrival.level, arrival.pendingDone)
    }

    func row(level: Double?, guess: Bool = false) -> IndoorPOI {
        var poi = IndoorPOI(id: "row", name: "Gate C4", category: .gate, level: level, coordinate: east(220))
        poi.floorIsGuess = guess
        return poi
    }

    @Test func aConfirmedFloorSwitchesBuildingAndFloor() {
        let result = arrive(with: row(level: 3), previous: 2)
        #expect(result.venue == 2)
        #expect(result.level == 3)
        #expect(result.pendingDone)
    }

    @Test func aGuessedFloorStillSwitchesBuildingButNotToTheGuess() {
        let poi = row(level: 3, guess: true)
        let pending = IndoorViewModel.pendingFocus(for: poi, owner: 2, expires: .distantFuture)
        #expect(pending?.owner == 2)
        #expect(pending?.floors == [])
        let result = arrive(with: poi, previous: 2)
        #expect(result.venue == 2)
        #expect(result.level == 1, "the new terminal's default, never the guessed 3")
        #expect(result.pendingDone, "done once its building shows, so ordinary panning takes over")
    }

    @Test func aMissingFloorStillSwitchesBuilding() {
        let result = arrive(with: row(level: nil), previous: 2)
        #expect(result.venue == 2)
        #expect(result.level == 1)
        #expect(result.pendingDone)
    }

    @Test func aRowWithNeitherBuildingNorFloorLeavesNoRequest() {
        #expect(IndoorViewModel.pendingFocus(for: row(level: nil), owner: nil, expires: .distantFuture) == nil)
        #expect(IndoorViewModel.pendingFocus(for: row(level: 2, guess: true), owner: nil, expires: .distantFuture) == nil)
        #expect(IndoorViewModel.pendingFocus(for: row(level: 2), owner: nil, expires: .distantFuture)?.floors == [2])
    }

    @Test func aConfirmedFloorTheBuildingLacksWaitsAndKeepsTheFloorShown() {
        let arrival = IndoorViewModel.floorOnArrival(pendingFloors: [7], levels: [1, 2], previous: 2, defaultLevel: 1)
        #expect(arrival.level == 2)
        #expect(!arrival.pendingDone)
    }

    @Test func withoutAPickTheFloorYouChoseStays() {
        let arrival = IndoorViewModel.floorOnArrival(pendingFloors: nil, levels: [1, 2, 3], previous: 3, defaultLevel: 1)
        #expect(arrival.level == 3)
        #expect(!arrival.pendingDone)
    }
}
