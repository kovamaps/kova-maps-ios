import CoreLocation
import QuartzCore
import Testing
@testable import Waypoint

/// The frame-rate ceiling for a map that is mostly hidden, the compass's heading, and the bundled
/// New York tables being buildable off the main thread.
struct SmoothNavigationTests {
    @Test func uncoveredMapKeepsItsRates() {
        let phone = MapboxFrameRate.map(preferred: 120, cap: nil, carScreen: false)
        #expect(phone.range == 30...120)
        #expect(phone.preferred == 120)
        let car = MapboxFrameRate.map(preferred: 30, cap: nil, carScreen: true)
        #expect(car.range == 20...30)
    }

    @Test func coveredMapDrawsAtTheCap() {
        let covered = MapboxFrameRate.map(preferred: 120, cap: 15, carScreen: false)
        #expect(covered.range == 10...15)
        #expect(covered.preferred == 15)
    }

    @Test func capNeverRaisesTheRate() {
        // A hot phone already asking for 20 keeps 20 under a 30 cap.
        let hot = MapboxFrameRate.map(preferred: 20, cap: 30, carScreen: true)
        #expect(hot.preferred == 20)
        #expect(hot.range.upperBound == 20)
    }

    @Test func glideLinkFollowsTheCap() {
        let free = MapboxFrameRate.glide(preferred: 120, cap: nil, carScreen: false)
        #expect(free.minimum == 30 && free.maximum == 120 && free.preferred == 120)
        let covered = MapboxFrameRate.glide(preferred: 60, cap: 15, carScreen: false)
        #expect(covered.minimum == 10 && covered.maximum == 15 && covered.preferred == 15)
        let car = MapboxFrameRate.glide(preferred: 30, cap: nil, carScreen: true)
        #expect(car.maximum == 30)
    }

    @Test func headingIsSignedAroundNorth() {
        #expect(MapScreen.signedHeading(0) == 0)
        #expect(MapScreen.signedHeading(90) == 90)
        #expect(MapScreen.signedHeading(270) == -90)
        #expect(MapScreen.signedHeading(-200) == 160)
        #expect(MapScreen.signedHeading(720 + 10) == 10)
    }

    /// Only a map that is mostly out of sight is slowed, and never on a trip.
    @Test(arguments: [
        // navigating, searchScreen, wide, sheetAtTop, docked, expected cap
        (false, false, false, false, false, nil as Float?),
        (false, true, false, false, false, 30),   // full-screen search page
        (false, true, true, false, false, nil),   // search panel beside the map
        (false, false, false, true, false, 30),   // card at the top detent
        (false, false, true, true, true, nil),    // full-height card docked on a wide window
        (true, true, false, true, false, nil),    // a trip is never slowed
    ])
    func coveredMapCapDecision(_ c: (Bool, Bool, Bool, Bool, Bool, Float?)) {
        #expect(MapScreen.coveredMapFrameRateCap(
            navigating: c.0, searchScreen: c.1, wideLayout: c.2,
            sheetAtTop: c.3, sheetDockedLeading: c.4) == c.5)
    }

    /// Reading the tables from a background task must compile and work (they are no longer
    /// main-actor bound). Whether this run builds them or finds them built depends on test order.
    @Test func newYorkTablesBuildOffTheMainThread() async {
        let timesSquare = CLLocationCoordinate2D(latitude: 40.7580, longitude: -73.9855)
        let counts = await Task.detached(priority: .utility) {
            (MTASubwayData.subwayStations.count, MTASubwayData.busStops.count,
             MTASubwayData.stationIndex.items(within: 800, of: timesSquare).count,
             MTASubwayData.busStopIndex.items(within: 400, of: timesSquare).count)
        }.value
        #expect(counts.0 > 400)
        #expect(counts.1 > 10_000)
        #expect(counts.2 > 0)
        #expect(counts.3 > 0)
    }
}
