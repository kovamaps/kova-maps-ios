import MapKit
import SwiftUI
import Testing
@testable import Waypoint

@MainActor
struct StopReorderTests {
    @Test func movesInBothDirectionsKeepIdentity() throws {
        let a = UUID(), b = UUID(), c = UUID()
        for (source, target, expected) in [(a, c, [b, c, a]), (c, a, [c, a, b]),
                                           (a, b, [b, a, c]), (c, b, [a, c, b])] {
            var ids = [a, b, c]
            let move = try #require(StopMove.resolve(source, onto: .stop(target), in: ids))
            ids.move(fromOffsets: IndexSet(integer: move.from), toOffset: move.offset)
            #expect(ids == expected)
        }
    }

    @Test func originMakesFirstAndDestinationMakesLast() throws {
        let a = UUID(), b = UUID(), c = UUID()
        for (source, target, expected) in [(c, StopDropTarget.first, [c, a, b]), (b, .first, [b, a, c]),
                                           (a, .last, [b, c, a]), (b, .last, [a, c, b])] {
            var ids = [a, b, c]
            let move = try #require(StopMove.resolve(source, onto: target, in: ids))
            ids.move(fromOffsets: IndexSet(integer: move.from), toOffset: move.offset)
            #expect(ids == expected)
        }
        // Already there: no move, so no recalculation.
        #expect(StopMove.resolve(a, onto: .first, in: [a, b, c]) == nil)
        #expect(StopMove.resolve(c, onto: .last, in: [a, b, c]) == nil)
    }

    @Test func onlyCurrentRowFramesAcceptDrops() {
        let a = UUID(), b = UUID(), removed = UUID()
        let frames: [StopDropTarget: CGRect] = [
            .first: CGRect(x: 0, y: 0, width: 300, height: 46),
            .stop(a): CGRect(x: 0, y: 47, width: 300, height: 46),
            .stop(b): CGRect(x: 0, y: 94, width: 300, height: 80),
            .stop(removed): CGRect(x: 0, y: 175, width: 300, height: 46),
            .last: CGRect(x: 0, y: 222, width: 300, height: 46),
        ]
        func target(_ x: CGFloat, _ y: CGFloat) -> StopDropTarget? {
            StopMove.target(at: CGPoint(x: x, y: y), ids: [a, b], frames: frames)
        }
        #expect(target(280, 20) == .first)
        #expect(target(280, 60) == .stop(a))
        #expect(target(280, 150) == .stop(b))
        #expect(target(280, 190) == nil)
        #expect(target(280, 240) == .last)
        #expect(target(350, 150) == nil)
        #expect(target(280, 300) == nil)
    }

    @Test func ignoresSameRowAndMissingStops() {
        let a = UUID(), b = UUID()
        #expect(StopMove.resolve(a, onto: .stop(a), in: [a, b]) == nil)
        #expect(StopMove.resolve(a, onto: .stop(b), in: [a]) == nil)
        #expect(StopMove.resolve(a, onto: .stop(b), in: [b]) == nil)
        #expect(StopMove.resolve(a, onto: .last, in: [b]) == nil)
    }

    @Test func menuMovesStepOnePlace() throws {
        let a = UUID(), b = UUID(), c = UUID()
        #expect(StopMove.up(a, in: [a, b, c]) == nil)
        #expect(StopMove.down(c, in: [a, b, c]) == nil)
        for (move, expected) in [(StopMove.up(b, in: [a, b, c]), [b, a, c]), (StopMove.up(c, in: [a, b, c]), [a, c, b]),
                                 (StopMove.down(a, in: [a, b, c]), [b, a, c]), (StopMove.down(b, in: [a, b, c]), [a, c, b])] {
            var ids = [a, b, c]
            try #require(move).apply { ids.move(fromOffsets: $0, toOffset: $1) }
            #expect(ids == expected)
        }
    }

    // MARK: The inline card's pull

    @Test func aPullFromAGripDrivesTheStopNotTheCard() {
        let region = StopGripRegion()
        let owner = UUID(), stop = UUID()
        let grip = CGRect(x: 350, y: 100, width: 52, height: 44)
        var dragged: [CGPoint] = [], dropped: [CGPoint?] = []
        region.claim(owner: owner, handler: StopGripRegion.Handler(
            grip: { grip.contains($0) ? stop : nil },
            drag: { id, point in if id == stop { dragged.append(point) } },
            drop: { id, point in if id == stop { dropped.append(point) } }
        ))

        // Anywhere else, the card moves as before.
        let row = CGPoint(x: 100, y: 120)
        #expect(!region.pullChanged(start: row, location: CGPoint(x: 100, y: 60)))
        #expect(!region.pullEnded(start: row, location: CGPoint(x: 100, y: 60)))

        let start = CGPoint(x: 370, y: 120)
        #expect(region.pullChanged(start: start, location: CGPoint(x: 370, y: 140)))
        #expect(region.pullChanged(start: start, location: CGPoint(x: 370, y: 200)))
        #expect(region.pullEnded(start: start, location: CGPoint(x: 370, y: 220)))
        #expect(dragged == [CGPoint(x: 370, y: 140), CGPoint(x: 370, y: 200)])
        #expect(dropped == [CGPoint(x: 370, y: 220)])

        // A cancelled pull drops nowhere; a released list takes no more pulls.
        #expect(region.pullChanged(start: start, location: CGPoint(x: 370, y: 150)))
        region.cancel()
        #expect(dropped == [CGPoint(x: 370, y: 220), nil])
        region.release(owner: UUID())
        #expect(region.pullChanged(start: CGPoint(x: 371, y: 120), location: CGPoint(x: 371, y: 150)))
        region.release(owner: owner)
        #expect(dropped.count == 3)
        #expect(!region.pullChanged(start: CGPoint(x: 372, y: 120), location: CGPoint(x: 372, y: 150)))
    }

    // MARK: The card's model

    private func makeTrip(_ names: [String]) -> (DirectionsViewModel, recalculations: () -> Int) {
        let suite = "StopReorderTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(DirectionsViewModel.Mode.automobile.rawValue, forKey: Preferences.preferredTravelModeKey)
        let directions = DirectionsViewModel(defaults: defaults)
        directions.calculatesRoutes = false
        directions.lookUpCountry = { _ in nil }
        directions.start(destination: place("Home", 40.70), from: CLLocation(latitude: 40.75, longitude: -73.98))
        for (index, name) in names.enumerated() { directions.addStop(place(name, 40.74 - Double(index) * 0.01)) }
        // Every scheduled calculation tells the map the old routes are gone, once.
        let counter = Counter()
        directions.onRoutesChanged = { _, _ in counter.value += 1 }
        return (directions, { counter.value })
    }

    private final class Counter { var value = 0 }

    private func place(_ name: String, _ latitude: Double) -> MKMapItem {
        let item = MKMapItem(location: CLLocation(latitude: latitude, longitude: -73.98), address: nil)
        item.name = name
        return item
    }

    @Test func oneDropMovesOnceAndRecalculatesOnce() throws {
        let (directions, recalculations) = makeTrip(["A", "B", "C"])
        let ids = directions.stops.map(\.id)
        var calls = 0
        try #require(StopMove.resolve(ids[0], onto: .last, in: ids)).apply {
            calls += 1
            directions.moveStops(fromOffsets: $0, toOffset: $1)
        }
        #expect(calls == 1)
        #expect(recalculations() == 1)
        #expect(directions.stops.map(\.title) == ["B", "C", "A"])
        #expect(Set(directions.stops.map(\.id)) == Set(ids))
    }

    @Test func menuMovesReachTheModel() throws {
        let (directions, recalculations) = makeTrip(["A", "B", "C"])
        let ids = directions.stops.map(\.id)
        try #require(StopMove.up(ids[2], in: ids)).apply(directions.moveStops)
        #expect(directions.stops.map(\.title) == ["A", "C", "B"])
        let moved = directions.stops.map(\.id)
        try #require(StopMove.down(moved[0], in: moved)).apply(directions.moveStops)
        #expect(directions.stops.map(\.title) == ["C", "A", "B"])
        #expect(recalculations() == 2)
    }

    @Test func outOfBoundsAndNoOpMovesAreIgnored() {
        let (directions, recalculations) = makeTrip(["A", "B"])
        directions.moveStops(fromOffsets: IndexSet(integer: 2), toOffset: 0)
        directions.moveStops(fromOffsets: IndexSet(integer: 0), toOffset: 3)
        directions.moveStops(fromOffsets: IndexSet(integer: 0), toOffset: -1)
        directions.moveStops(fromOffsets: IndexSet(), toOffset: 0)
        directions.moveStops(fromOffsets: IndexSet(integer: 0), toOffset: 1)
        #expect(directions.stops.map(\.title) == ["A", "B"])
        #expect(recalculations() == 0)
    }

    @Test func transitSkipsDriveStopsWithoutLosingThem() {
        let (directions, _) = makeTrip(["A", "B"])
        directions.mode = .transit
        #expect(directions.routedStops.isEmpty)
        directions.mode = .automobile
        #expect(directions.routedStops.map(\.title) == ["A", "B"])
    }

    @Test func oldOptimizationCannotReorderAnotherMode() async {
        let (directions, _) = makeTrip(["A", "B"])
        directions.debugStopOrder = { _ in
            directions.mode = .walking
            return [1, 0]
        }
        await directions.optimizeStopOrder()
        #expect(directions.stops.map(\.title) == ["A", "B"])
    }

    @Test func cancelledPreviewClearsScheduleAndRejectsLateTaps() {
        let (directions, _) = makeTrip([])
        let route = DebugTrips.Transit.route()
        directions.calculatesRoutes = true
        directions.debugShow(route, to: place("End", 40.71), from: CLLocation(latitude: 40.72, longitude: -73.98), mode: .transit)
        #expect(directions.calculatesRoutes)
        #expect(directions.containsRoute(route))
        directions.mode = .cycling
        directions.select(route)
        #expect(!directions.containsRoute(route))
        #expect(directions.selectedRouteID == nil)
        directions.departureDate = Date().addingTimeInterval(3600)
        directions.stop()
        #expect(directions.departureDate == nil)
        directions.start(destination: place("Next", 40.74), from: nil)
        directions.arrivalDate = Date().addingTimeInterval(7200)
        directions.stop()
        #expect(directions.arrivalDate == nil)
    }

    @Test func replacingAndEndingTripsClearsFixesInEveryMode() {
        let nav = NavigationViewModel()
        let route = DebugNavigationFixture.route
        for mode in DirectionsViewModel.Mode.preferable {
            nav.isWalking = mode == .walking
            nav.start(route: route, destinationName: "Next", destinationCoordinate: route.coordinates.last!, mode: mode)
            #expect(nav.currentSpeed == nil)
            #expect(nav.currentLocation == nil)
            nav.update(with: CLLocation(coordinate: route.coordinates[0], altitude: 0, horizontalAccuracy: 5,
                                        verticalAccuracy: 5, course: 90, speed: 12, timestamp: Date()))
            #expect(nav.currentSpeed != nil)
            #expect(nav.hasFreshFix(at: Date()))
        }
        nav.end()
        #expect(!nav.hasFreshFix(at: Date()))
        #expect(nav.currentLocation == nil)
        #expect(nav.currentSpeed == nil)
        #expect(nav.drawableSegments.isEmpty)
        #expect(nav.remainingTime == 0)
        #expect(nav.distanceToNextManeuver == nil)
    }

    @Test func optimizedOrderAppliesToUnchangedStops() async {
        let (directions, recalculations) = makeTrip(["A", "B", "C"])
        directions.debugStopOrder = { _ in [2, 0, 1] }
        await directions.optimizeStopOrder()
        #expect(directions.stops.map(\.title) == ["C", "A", "B"])
        #expect(recalculations() == 1)
    }

    @Test func optimizedOrderIsDroppedWhenStopsChangeMeanwhile() async {
        let (directions, _) = makeTrip(["A", "B", "C"])
        directions.debugStopOrder = { asked in
            // The rider removes a stop while the order is worked out; applied, [2, 0, 1] would
            // index past the two stops left.
            directions.removeStop(asked[1])
            return [2, 0, 1]
        }
        await directions.optimizeStopOrder()
        #expect(directions.stops.map(\.title) == ["A", "C"])
        #expect(directions.stopOrderNotice == nil)

        directions.addStop(place("D", 40.71))
        directions.debugStopOrder = { asked in
            // Or moves one: same stops, another order, which the rider's move keeps.
            directions.moveStops(fromOffsets: IndexSet(integer: 0), toOffset: asked.count)
            return [2, 1, 0]
        }
        await directions.optimizeStopOrder()
        #expect(directions.stops.map(\.title) == ["C", "D", "A"])
        #expect(!directions.isOptimizingStops)
    }
}
