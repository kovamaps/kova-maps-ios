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
        region.lookupInterval = 0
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

    /// "Allowed" is trusted for 400 m, "banned" for 2 km: a car leaving the Netherlands for
    /// Germany loses warnings within a few hundred metres, not kilometres.
    @Test func allowingAnswersReachLessFarThanBanningOnes() {
        let nl = CameraWarningLaw.Answer(country: "NL", latitude: Self.maastricht.latitude, longitude: Self.maastricht.longitude)
        let near = CLLocationCoordinate2D(latitude: Self.maastricht.latitude + 0.003, longitude: Self.maastricht.longitude)   // ~330 m
        let far = CLLocationCoordinate2D(latitude: Self.maastricht.latitude + 0.009, longitude: Self.maastricht.longitude)    // ~1 km
        #expect(CameraWarningLaw.allowsWarnings(at: near, answer: nl, deviceRegion: "US"))
        #expect(!CameraWarningLaw.allowsWarnings(at: far, answer: nl, deviceRegion: "US"), "1 km from a Dutch answer: cautious again")
        let de = CameraWarningLaw.Answer(country: "DE", latitude: Self.berlin.latitude, longitude: Self.berlin.longitude)
        let berlinFar = CLLocationCoordinate2D(latitude: Self.berlin.latitude + 0.015, longitude: Self.berlin.longitude)     // ~1.7 km
        #expect(CameraWarningLaw.reach(of: de) == 2_000)
        #expect(!CameraWarningLaw.allowsWarnings(at: berlinFar, answer: de, deviceRegion: "US"))
    }

    /// With the user's enforcement warnings off nothing is sent to the geocoder.
    @Test func noLookupWhileWarningsAreOff() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        region.lookupInterval = 0
        var asked = 0
        region.lookUpCountry = { _ in asked += 1; return "NL" }
        region.update(with: CLLocation(latitude: Self.maastricht.latitude, longitude: Self.maastricht.longitude), mayLookUp: false)
        await region.settle()
        #expect(asked == 0)
        #expect(!region.allowsEnforcementWarnings, "rectangles alone decide, cautiously")
    }

    /// The geocoder answering nil without an error (at sea) leaves the rectangles deciding.
    @Test func nowhereLeavesTheRectanglesDeciding() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        region.lookupInterval = 0
        region.lookUpCountry = { _ in nil }
        region.update(with: CLLocation(latitude: Self.maastricht.latitude, longitude: Self.maastricht.longitude))
        await region.settle()
        #expect(!region.allowsEnforcementWarnings)
    }

    @Test func aFailedLookupStaysCautious() async {
        let region = CameraWarningRegion()
        region.deviceRegion = { "US" }
        region.lookupInterval = 0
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
    }
}
