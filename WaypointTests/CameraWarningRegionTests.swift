import CoreLocation
import Foundation
import Testing
@testable import Waypoint

/// Speed-camera warnings stay off where they're illegal, decided from where the phone is.
@MainActor
struct CameraWarningRegionTests {
    private struct LookupFailed: Error {}

    // Inside the countries, away from borders.
    static let paris = CLLocationCoordinate2D(latitude: 48.8566, longitude: 2.3522)
    static let berlin = CLLocationCoordinate2D(latitude: 52.52, longitude: 13.405)
    static let zurich = CLLocationCoordinate2D(latitude: 47.3769, longitude: 8.5417)
    static let vienna = CLLocationCoordinate2D(latitude: 48.2082, longitude: 16.3738)
    static let brussels = CLLocationCoordinate2D(latitude: 50.8503, longitude: 4.3517)
    static let luxembourg = CLLocationCoordinate2D(latitude: 49.6116, longitude: 6.1319)
    static let bratislava = CLLocationCoordinate2D(latitude: 48.1486, longitude: 17.1077)
    static let ankara = CLLocationCoordinate2D(latitude: 39.9334, longitude: 32.8597)
    static let nicosia = CLLocationCoordinate2D(latitude: 35.1856, longitude: 33.3823)
    static let sarajevo = CLLocationCoordinate2D(latitude: 43.8563, longitude: 18.4131)
    static let saintDenisReunion = CLLocationCoordinate2D(latitude: -20.8823, longitude: 55.4504)
    // Allowed, and outside every rectangle.
    static let newYork = CLLocationCoordinate2D(latitude: 40.7128, longitude: -74.0060)
    static let london = CLLocationCoordinate2D(latitude: 51.5074, longitude: -0.1278)
    static let madrid = CLLocationCoordinate2D(latitude: 40.4168, longitude: -3.7038)
    // Allowed, but inside a neighbour's rectangle: only the geocoder can tell.
    static let maastricht = CLLocationCoordinate2D(latitude: 50.8514, longitude: 5.6910)

    @Test func everyRequiredCountryIsListed() {
        for code in ["FR", "DE", "CH", "AT", "BE", "LU", "SK", "TR", "CY", "BA"] {
            #expect(CameraWarningLaw.forbidsWarnings(inCountry: code), "\(code)")
            #expect(CameraWarningLaw.boxes.contains { $0.country == code }, "\(code) has an outline")
        }
        #expect(CameraWarningLaw.forbidsWarnings(inCountry: "fr"), "case-insensitive")
        for code in ["US", "GB", "ES", "NL", "IT", "CA"] {
            #expect(!CameraWarningLaw.forbidsWarnings(inCountry: code), "\(code)")
        }
        #expect(!CameraWarningLaw.forbidsWarnings(inCountry: nil))
        // Every outline belongs to a listed country.
        #expect(CameraWarningLaw.boxes.allSatisfy { CameraWarningLaw.bannedCountries.contains($0.country) })
    }

    @Test func rectanglesCoverEachCountryAndMissElsewhere() {
        for city in [Self.paris, Self.berlin, Self.zurich, Self.vienna, Self.brussels, Self.luxembourg,
                     Self.bratislava, Self.ankara, Self.nicosia, Self.sarajevo, Self.saintDenisReunion] {
            #expect(CameraWarningLaw.mightBeInBannedCountry(city), "\(city)")
        }
        for city in [Self.newYork, Self.london, Self.madrid] {
            #expect(!CameraWarningLaw.mightBeInBannedCountry(city), "\(city)")
        }
    }

    @Test func aNearbyGeocodedAnswerDecides() {
        let nl = CameraWarningLaw.Answer(country: "NL", latitude: Self.maastricht.latitude, longitude: Self.maastricht.longitude)
        #expect(CameraWarningLaw.allowsWarnings(at: Self.maastricht, answer: nl, deviceRegion: "DE"))
        // With no answer the rectangle is read cautiously: Maastricht is inside Belgium's.
        #expect(!CameraWarningLaw.allowsWarnings(at: Self.maastricht, answer: nil, deviceRegion: "US"))
        // An answer from far away (an hour ago, in the Netherlands) doesn't speak for Berlin.
        #expect(!CameraWarningLaw.allowsWarnings(at: Self.berlin, answer: nl, deviceRegion: "US"))
        let de = CameraWarningLaw.Answer(country: "DE", latitude: Self.berlin.latitude, longitude: Self.berlin.longitude)
        #expect(!CameraWarningLaw.allowsWarnings(at: Self.berlin, answer: de, deviceRegion: "US"))
    }

    @Test func theFixBeatsTheDeviceRegion() {
        // An American phone driving in France: off. A French phone in New York: on.
        #expect(!CameraWarningLaw.allowsWarnings(at: Self.paris, answer: nil, deviceRegion: "US"))
        #expect(CameraWarningLaw.allowsWarnings(at: Self.newYork, answer: nil, deviceRegion: "FR"))
        // No fix at all: the device region is all there is.
        #expect(!CameraWarningLaw.allowsWarnings(at: nil, answer: nil, deviceRegion: "DE"))
        #expect(CameraWarningLaw.allowsWarnings(at: nil, answer: nil, deviceRegion: "US"))
        #expect(CameraWarningLaw.allowsWarnings(at: nil, answer: nil, deviceRegion: nil))
    }

    @Test func regionFollowsFixesAndGeocodes() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        region.failedLookupBackoff = 0
        region.minimumLookupInterval = 0
        var asked: [CLLocationCoordinate2D] = []
        var answer: String? = "NL"
        region.lookUpCountry = { location in
            asked.append(location.coordinate)
            return answer
        }

        // Outside every rectangle: allowed, and no geocoder request.
        region.update(with: CLLocation(latitude: Self.newYork.latitude, longitude: Self.newYork.longitude))
        await region.settle()
        #expect(region.allowsEnforcementWarnings)
        #expect(asked.isEmpty)

        // Maastricht: off until the geocoder says the Netherlands, then on.
        region.update(with: CLLocation(latitude: Self.maastricht.latitude, longitude: Self.maastricht.longitude))
        #expect(!region.allowsEnforcementWarnings)
        await region.settle()
        #expect(region.allowsEnforcementWarnings)
        #expect(asked.count == 1)

        // Across the border into Germany: off at once (the Dutch answer is out of reach), and
        // the geocoder's "DE" keeps it off.
        answer = "DE"
        region.update(with: CLLocation(latitude: 50.7753, longitude: 6.0839))  // Aachen
        #expect(!region.allowsEnforcementWarnings)
        await region.settle()
        #expect(!region.allowsEnforcementWarnings)
        #expect(asked.count == 2)
    }

    /// "Allowed" is trusted for 1 km, "banned" for 2 km.
    @Test func allowingAnswersReachLessFarThanBanningOnes() {
        let nl = CameraWarningLaw.Answer(country: "NL", latitude: Self.maastricht.latitude, longitude: Self.maastricht.longitude)
        let near = CLLocationCoordinate2D(latitude: Self.maastricht.latitude + 0.008, longitude: Self.maastricht.longitude)   // ~890 m
        let far = CLLocationCoordinate2D(latitude: Self.maastricht.latitude + 0.012, longitude: Self.maastricht.longitude)    // ~1.3 km
        #expect(CameraWarningLaw.allowsWarnings(at: near, answer: nl, deviceRegion: "US"))
        #expect(!CameraWarningLaw.allowsWarnings(at: far, answer: nl, deviceRegion: "US"), "past 1 km from a Dutch answer: cautious again")
        let de = CameraWarningLaw.Answer(country: "DE", latitude: 0, longitude: 0)
        #expect(CameraWarningLaw.reach(of: de) == 2_000)
        #expect(CameraWarningLaw.reach(of: nl) == 1_000)
        // A German answer at sea level (outside every rectangle) bans 1.5 km away: only its reach can.
        let gulf = CLLocationCoordinate2D(latitude: 0, longitude: 0.0135)                                                     // ~1.5 km
        #expect(!CameraWarningLaw.allowsWarnings(at: gulf, answer: de, deviceRegion: "US"))
    }

    /// On a motorway inside a rectangle, a fresh answer is asked for every 300 m (at most every
    /// 10 s), so an allowed country stays allowed without gaps.
    @Test func motorwayInsideARectangleStaysCovered() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        region.minimumLookupInterval = 0
        var asked = 0
        region.lookUpCountry = { _ in asked += 1; return "NL" }
        for step in 0..<10 {   // 10 fixes 360 m apart
            let lat = Self.maastricht.latitude + Double(step) * 0.00324
            region.update(with: CLLocation(latitude: lat, longitude: Self.maastricht.longitude))
            await region.settle()
            #expect(region.allowsEnforcementWarnings, "step \(step)")
        }
        #expect(asked == 10)
    }

    /// The real timing rules, on a fake clock: 10 s minimum, no request within 300 m, a 30 s
    /// back-off after a failure (cut short when the answer is nearly spent), and recovery.
    @Test func lookupTimingFollowsTheClock() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        var clock = Date(timeIntervalSince1970: 1_000)
        region.now = { clock }
        var asked = 0
        var fails = false
        region.lookUpCountry = { _ in asked += 1; if fails { throw URLError(.notConnectedToInternet) }; return "NL" }
        func at(_ metresNorth: Double) -> CLLocation {
            CLLocation(latitude: Self.maastricht.latitude + metresNorth / 111_000, longitude: Self.maastricht.longitude)
        }
        region.update(with: at(0)); await region.settle()
        #expect(asked == 1)
        clock += 15
        region.update(with: at(200)); await region.settle()
        #expect(asked == 1, "15 s on but within 300 m of the answer: no request")
        fails = true
        region.update(with: at(400)); await region.settle()
        #expect(asked == 2, "past 300 m, 15 s on: asked (and failed)")
        #expect(region.allowsEnforcementWarnings, "the 400 m-old Dutch answer still holds")
        clock += 25
        region.update(with: at(500)); await region.settle()
        #expect(asked == 2, "25 s after a failure with reach to spare: still backing off")
        clock += 5
        region.update(with: at(500)); await region.settle()
        #expect(asked == 3, "the full 30 s back-off has passed")
        clock += 5
        region.update(with: at(750)); await region.settle()
        #expect(asked == 3, "answer nearly spent, but 5 s is under the 10 s minimum")
        clock += 5
        region.update(with: at(750)); await region.settle()
        #expect(asked == 4, "answer nearly spent: retried at the 10 s minimum")
        clock += 10
        region.update(with: at(1_200)); await region.settle()
        #expect(asked == 4, "answer spent: the ordinary 30 s back-off again")
        #expect(!region.allowsEnforcementWarnings, "the rectangles decide, cautiously")
        fails = false
        clock += 20
        region.update(with: at(1_200)); await region.settle()
        #expect(asked == 5)
        #expect(region.allowsEnforcementWarnings)
        clock += 10
        region.update(with: at(1_550)); await region.settle()
        #expect(asked == 6, "recovered: back to the 10 s minimum")
    }

    /// A lookup that never answers is abandoned after `lookupTimeout`; its late answer is ignored.
    @Test func aHungLookupIsAbandoned() async throws {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        var clock = Date(timeIntervalSince1970: 1_000)
        region.now = { clock }
        let here = CLLocation(latitude: Self.maastricht.latitude, longitude: Self.maastricht.longitude)
        var requests = 0
        // Simulate a geocoder that ignores cancellation. The first request has to be
        // suspended before moving the clock, and can still return after its replacement.
        let lateAnswer: CheckedContinuation<String?, Never> = await withCheckedContinuation { started in
            region.lookUpCountry = { _ in
                requests += 1
                guard requests == 1 else { return "NL" }
                return await withCheckedContinuation { started.resume(returning: $0) }
            }
            region.update(with: here)
        }
        let first = try #require(region.lookup)
        #expect(requests == 1)
        clock += 10
        region.update(with: here)
        #expect(region.lookup == first)
        #expect(!region.allowsEnforcementWarnings)
        clock += 5
        region.update(with: here)
        guard let retry = region.lookup, retry != first else {
            lateAnswer.resume(returning: "DE")
            Issue.record("The request was not replaced at the 15 s timeout")
            return
        }
        await retry.value
        #expect(requests == 2)
        #expect(region.allowsEnforcementWarnings)
        lateAnswer.resume(returning: "DE")
        await first.value
        #expect(region.allowsEnforcementWarnings, "the abandoned request cannot override the Dutch answer")
        #expect(!region.countryConfirmedBanned)
    }

    /// A vague fix is judged but not geocoded.
    @Test func vagueFixesAreNotGeocoded() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        var asked = 0
        region.lookUpCountry = { _ in asked += 1; return "NL" }
        region.update(with: CLLocation(coordinate: Self.maastricht, altitude: 0, horizontalAccuracy: 1_500,
                                       verticalAccuracy: -1, timestamp: .now))
        await region.settle()
        #expect(asked == 0)
        #expect(!region.allowsEnforcementWarnings)
    }

    /// Only a geocoded answer confirms a ban; the rectangles alone don't.
    @Test func onlyAnAnswerConfirmsABan() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        region.lookUpCountry = { _ in "DE" }
        region.update(with: CLLocation(latitude: Self.berlin.latitude, longitude: Self.berlin.longitude))
        #expect(!region.countryConfirmedBanned)
        await region.settle()
        #expect(region.countryConfirmedBanned)
    }

    /// The geocoder answering nil without an error (at sea) leaves the rectangles deciding.
    @Test func nowhereLeavesTheRectanglesDeciding() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        region.failedLookupBackoff = 0
        region.minimumLookupInterval = 0
        region.lookUpCountry = { _ in nil }
        region.update(with: CLLocation(latitude: Self.maastricht.latitude, longitude: Self.maastricht.longitude))
        await region.settle()
        #expect(!region.allowsEnforcementWarnings)
    }

    @Test func aFailedLookupStaysCautious() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        region.failedLookupBackoff = 0
        region.minimumLookupInterval = 0
        region.lookUpCountry = { _ in throw LookupFailed() }
        region.update(with: CLLocation(latitude: Self.maastricht.latitude, longitude: Self.maastricht.longitude))
        await region.settle()
        #expect(!region.allowsEnforcementWarnings, "offline near the German border: no camera warnings")
    }

    @Test func aTestInstanceLeavesTheAppsAnswerAlone() async {
        let before = CameraWarningRegion.enforcementWarningsAllowedNow
        let region = CameraWarningRegion()
        region.lookUpCountry = { _ in "FR" }
        region.update(with: CLLocation(latitude: Self.paris.latitude, longitude: Self.paris.longitude))
        await region.settle()
        #expect(!region.allowsEnforcementWarnings)
        #expect(CameraWarningRegion.enforcementWarningsAllowedNow == before)
    }

    @Test func reportCardDropsSpeedTrapWhereHidden() {
        #expect(!IncidentReportCard.kinds(showsSpeedTraps: false).contains(.speedTrap))
        #expect(IncidentReportCard.kinds(showsSpeedTraps: false).count == ReportedIncident.Kind.allCases.count - 1)
        #expect(IncidentReportCard.kinds(showsSpeedTraps: true) == ReportedIncident.Kind.allCases)
    }

    @Test func driverAlertsSectionExplainsItself() {
        #expect(NavigationSettingsView.driverAlertsHeader == "Driver Alerts")
        let allowed = NavigationSettingsView.driverAlertsFooter(enforcementAllowed: true).joined(separator: " ")
        #expect(allowed.contains("spoken when Voice Guidance is on"))
        #expect(allowed.contains("OpenStreetMap's Overpass servers"))
        #expect(allowed.contains("Kova's server"))
        let banned = NavigationSettingsView.driverAlertsFooter(enforcementAllowed: false).joined(separator: " ")
        #expect(banned.contains("law where you're driving forbids them"))
        #expect(!banned.contains("speed cameras, red-light cameras and tolls"))
        let pending = NavigationSettingsView.driverAlertsFooter(enforcementAllowed: false, banConfirmed: false).joined(separator: " ")
        #expect(pending.contains("paused until Kova Maps can confirm"))
        #expect(!pending.contains("law where you're driving forbids them"))
    }
}
