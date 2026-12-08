import CoreLocation
import Testing
@testable import Waypoint

struct MapboxPuckAppearanceTests {
    private func state(accuracy: Double, bearing: Double? = 90, navigating: Bool = false) -> MapboxPuckState {
        MapboxPuckState(coordinate: .init(latitude: 40.7, longitude: -74), bearing: bearing,
                        isNavigating: navigating, headingAccuracy: accuracy, accuracyMetres: 5)
    }

    @Test func changingHeadingAccuracyRefreshesArtwork() {
        #expect(MapboxPuckAppearance(state(accuracy: 20)) != MapboxPuckAppearance(state(accuracy: 60)))
    }

    @Test func rotationAndSubDegreeNoiseDoNotRebuildArtwork() {
        #expect(MapboxPuckAppearance(state(accuracy: 20.1, bearing: 90))
                == MapboxPuckAppearance(state(accuracy: 20.4, bearing: 180)))
    }

    @Test func spreadIsBoundedAndInvalidAccuracyIsConservative() {
        #expect(MapboxPuckAppearance(state(accuracy: 2)).spread == 18)
        #expect(MapboxPuckAppearance(state(accuracy: 100)).spread == 70)
        #expect(MapboxPuckAppearance(state(accuracy: .nan)).spread == 70)
    }

    @Test func modeAndBearingAvailabilityChangeArtwork() {
        #expect(MapboxPuckAppearance(state(accuracy: 20)).kind == "browse")
        #expect(MapboxPuckAppearance(state(accuracy: 20, navigating: true)).kind == "nav")
        #expect(MapboxPuckAppearance(state(accuracy: 20, bearing: nil)).kind == "dot")
        #expect(MapboxPuckAppearance(state(accuracy: 20, bearing: nil))
                == MapboxPuckAppearance(state(accuracy: 60, bearing: nil)))
    }
}
