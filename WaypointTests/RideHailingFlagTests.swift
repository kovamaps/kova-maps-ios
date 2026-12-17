import Foundation
import MapKit
import Testing
@testable import Waypoint

/// `FeatureFlags.rideHailing`: the Ride tab is on in Debug builds and hidden in Release. Release
/// can't be built into a test run, so its behaviour is checked through the same switch the flag
/// drives (`rideHailing: false`), which a Release build is fixed to.
@MainActor
struct RideHailingFlagTests {
    @MainActor private final class Counter { var value = 0 }

    private func makeDirections(rideHailing: Bool) -> (DirectionsViewModel, lookups: () -> Int) {
        let name = "RideHailingFlagTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        let directions = DirectionsViewModel(defaults: defaults, rideHailing: rideHailing)
        let count = Counter()
        directions.lookUpCountry = { _ in count.value += 1; return "US" }
        directions.calculatesRoutes = false
        directions.ridePickupMinInterval = 0
        directions.locationIsAvailable = { true }
        return (directions, { count.value })
    }

    private func place(_ name: String, _ latitude: Double, _ longitude: Double) -> MKMapItem {
        let item = MKMapItem(location: CLLocation(latitude: latitude, longitude: longitude), address: nil)
        item.name = name
        return item
    }

    @Test func theFlagIsOnInDebugBuildsOnly() {
        #if DEBUG
        #expect(FeatureFlags.rideHailing)
        #else
        #expect(!FeatureFlags.rideHailing)
        #endif
    }

    @Test func releaseDirectionsShowsOnlyDriveWalkTransitAndBike() {
        let modes = DirectionsViewModel.Mode.available(rideHailing: false)
        #expect(modes == [.automobile, .walking, .transit, .cycling])
        #expect(modes.map(\.label) == ["Drive", "Walk", "Transit", "Bike"])

        let (directions, _) = makeDirections(rideHailing: false)
        #expect(!directions.ridesEnabled)
        #expect(directions.availableModes == [.automobile, .walking, .transit, .cycling])
    }

    @Test func debugDirectionsStillOffersRide() {
        #expect(DirectionsViewModel.Mode.available(rideHailing: true).last == .ride)
        let (directions, _) = makeDirections(rideHailing: FeatureFlags.rideHailing)
        #if DEBUG
        #expect(directions.ridesEnabled)
        #expect(directions.availableModes == DirectionsViewModel.Mode.allCases)
        #else
        #expect(!directions.availableModes.contains(.ride))
        #endif
    }

    @Test func aHiddenRideFallsBackToDrive() {
        #expect(DirectionsViewModel.Mode.allowed(.ride, rideHailing: false) == .automobile)
        #expect(DirectionsViewModel.Mode.allowed(.walking, rideHailing: false) == .walking)
        #expect(DirectionsViewModel.Mode.allowed(.ride, rideHailing: true) == .ride)

        let (directions, _) = makeDirections(rideHailing: false)
        directions.start(destination: place("Empire State Building", 40.748817, -73.985428), from: nil)
        directions.mode = .walking
        // Anything asking for Ride (a saved trip, a deep link, a test hook) lands on Drive.
        directions.mode = .ride
        #expect(directions.mode == .automobile)
        // A stored trip or preference naming Ride resumes as a drive too.
        #expect(DirectionsViewModel.Mode.restoring("ride") == .automobile)
    }

    @Test func hiddenRideNeverLooksUpACountry() async {
        let (directions, lookups) = makeDirections(rideHailing: false)
        directions.start(destination: place("Empire State Building", 40.748817, -73.985428), from: nil)
        directions.mode = .ride
        directions.updateOrigin(CLLocation(latitude: 40.70, longitude: -74.01))
        directions.resolveRideCountryIfNeeded(networkIsBack: true)
        directions.appDidEnterBackground()
        directions.appDidBecomeActive()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(lookups() == 0)
        #expect(!directions.isLookingUpRideCountry)
        #expect(directions.mode == .automobile)
    }

    @Test func withTheFlagOnRideStillLooksUpItsCountry() async {
        guard FeatureFlags.rideHailing else { return }
        let (directions, lookups) = makeDirections(rideHailing: true)
        directions.start(destination: place("Empire State Building", 40.748817, -73.985428), from: nil)
        directions.mode = .ride
        #expect(directions.mode == .ride)
        for _ in 0..<50 where lookups() == 0 { try? await Task.sleep(for: .milliseconds(20)) }
        #expect(lookups() > 0)
    }
}
