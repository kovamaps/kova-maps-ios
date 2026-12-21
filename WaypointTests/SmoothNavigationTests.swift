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
        #expect(car.minimum == 20 && car.maximum == 30)
    }

    /// The bug: an uncapped range reached 120 (30 with a car) whatever was asked for, so a
    /// following map's 60, a warm phone's 60 or 30, or a hot car-connected phone's 20 could
    /// still run faster. Every combination: the ceiling is the preferred rate, the floor is
    /// never above it, and the glide's link gets exactly the map's range.
    @Test(arguments: [ProcessInfo.ThermalState.nominal, .fair, .serious, .critical])
    func ceilingIsNeverAboveThePreferredRate(thermal: ProcessInfo.ThermalState) {
        for lowPower in [false, true] {
            for following in [false, true] {
                for car in [false, true] {
                    for cap in [nil, 15, 30, 60] as [Float?] {
                        let preferred = MapboxFrameRate.preferred(lowPowerMode: lowPower, thermalState: thermal,
                                                                  following: following, carScreen: car)
                        let map = MapboxFrameRate.map(preferred: preferred, cap: cap, carScreen: car)
                        let glide = MapboxFrameRate.glide(preferred: preferred, cap: cap, carScreen: car)
                        #expect(map.range.upperBound == map.preferred)
                        #expect(map.range.lowerBound <= map.preferred)
                        #expect(map.preferred <= preferred)
                        #expect(glide.minimum == map.range.lowerBound && glide.maximum == map.range.upperBound
                                && glide.preferred == map.preferred)
                    }
                }
            }
        }
    }

    @Test func namedCasesFromTheAudit() {
        // Following on a cool phone: 60, not 30...120.
        #expect(MapboxFrameRate.map(preferred: 60, cap: nil, carScreen: false).range == 30...60)
        // Following on a hot phone: 30 flat.
        #expect(MapboxFrameRate.map(preferred: 30, cap: nil, carScreen: false).range == 30...30)
        // Hot with a car connected: 20, not 20...30.
        #expect(MapboxFrameRate.map(preferred: 20, cap: nil, carScreen: true).range == 20...20)
        #expect(MapboxFrameRate.glide(preferred: 20, cap: nil, carScreen: true).maximum == 20)
        // Browsing on a cool phone keeps the full range.
        #expect(MapboxFrameRate.glide(preferred: 120, cap: nil, carScreen: false).maximum == 120)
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
