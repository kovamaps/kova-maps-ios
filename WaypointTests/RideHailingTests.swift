import Foundation
import MapKit
import Testing
@testable import Waypoint

/// The Ride tab's links: what each provider is sent, how names are escaped, and which link a
/// row opens with and without the app installed.
@MainActor
struct RideHailingTests {
    private let empireState = RidePlace(latitude: 40.748817, longitude: -73.985428,
                                        name: "Empire State Building", address: "20 W 34th St, New York, NY 10001")

    private func request(_ dropoff: RidePlace? = nil, pickup: RideRequest.Pickup = .currentLocation) -> RideRequest {
        RideRequest(pickup: pickup, dropoff: dropoff ?? empireState)
    }

    /// The decoded query, in order, for asserting on values rather than on escaped text.
    private func items(_ url: URL?) -> [(String, String)] {
        guard let url, let query = url.query(percentEncoded: true) else { return [] }
        return query.split(separator: "&").map { pair in
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            return (parts[0].removingPercentEncoding ?? "", (parts.count > 1 ? parts[1] : "").removingPercentEncoding ?? "")
        }
    }

    private func value(_ key: String, in url: URL?) -> String? {
        items(url).first { $0.0 == key }?.1
    }

    // MARK: Uber

    @Test func uberAppLinkSetsPickupToMyLocationAndFillsTheDropoff() throws {
        let url = try #require(RideLinkBuilder.appURL(for: .uber, request: request()))
        #expect(url.scheme == "uber")
        #expect(url.absoluteString.hasPrefix("uber://?action=setPickup&pickup=my_location&"))
        #expect(value("dropoff[latitude]", in: url) == "40.748817")
        #expect(value("dropoff[longitude]", in: url) == "-73.985428")
        #expect(value("dropoff[nickname]", in: url) == "Empire State Building")
        #expect(value("dropoff[formatted_address]", in: url) == "20 W 34th St, New York, NY 10001")
        // Brackets are escaped, as in Uber's own examples.
        #expect(url.absoluteString.contains("dropoff%5Blatitude%5D=40.748817"))
    }

    @Test func uberWebFallbackCarriesTheSameQuery() throws {
        let app = try #require(RideLinkBuilder.appURL(for: .uber, request: request()))
        let web = try #require(RideLinkBuilder.webURL(for: .uber, request: request()))
        #expect(web.absoluteString.hasPrefix("https://m.uber.com/ul/?action=setPickup"))
        #expect(web.query(percentEncoded: true) == app.query(percentEncoded: true))
    }

    @Test func uberSetPickupSendsCoordinatesAndNickname() throws {
        let pickup = RidePlace(latitude: 40.7527, longitude: -73.9772, name: "Grand Central")
        let url = try #require(RideLinkBuilder.appURL(for: .uber, request: request(pickup: .place(pickup))))
        #expect(value("pickup", in: url) == nil)
        #expect(value("pickup[latitude]", in: url) == "40.752700")
        #expect(value("pickup[longitude]", in: url) == "-73.977200")
        #expect(value("pickup[nickname]", in: url) == "Grand Central")
        #expect(value("pickup[formatted_address]", in: url) == nil)
    }

    // MARK: Lyft

    @Test func lyftAppLinkLeavesPickupToTheAppForMyLocation() throws {
        let url = try #require(RideLinkBuilder.appURL(for: .lyft, request: request()))
        #expect(url.absoluteString.hasPrefix("lyft://ridetype?id=lyft&"))
        #expect(value("destination[latitude]", in: url) == "40.748817")
        #expect(value("destination[longitude]", in: url) == "-73.985428")
        #expect(!items(url).contains { $0.0.hasPrefix("pickup") })
        // Lyft's links carry coordinates only.
        #expect(!items(url).contains { $0.0.contains("nickname") || $0.0.contains("address") })
    }

    @Test func lyftSendsAnExplicitPickupAndWebFallback() throws {
        let pickup = RidePlace(latitude: 37.7749, longitude: -122.4194)
        let req = request(pickup: .place(pickup))
        let app = try #require(RideLinkBuilder.appURL(for: .lyft, request: req))
        #expect(value("pickup[latitude]", in: app) == "37.774900")
        #expect(value("pickup[longitude]", in: app) == "-122.419400")
        let web = try #require(RideLinkBuilder.webURL(for: .lyft, request: req))
        #expect(web.absoluteString.hasPrefix("https://ride.lyft.com/u?id=lyft&"))
        #expect(web.query(percentEncoded: true) == app.query(percentEncoded: true))
    }

    // MARK: Escaping

    @Test func namesWithQuerySyntaxAreEscapedAndSurviveTheRoundTrip() throws {
        let tricky = "Barnes & Noble #2 = C++ 50% off? [Café] / Ünïcødé 🚕"
        let place = RidePlace(latitude: 1.5, longitude: 2.5, name: tricky, address: "1 Main St\nSpringfield")
        let url = try #require(RideLinkBuilder.appURL(for: .uber, request: request(place)))
        let query = try #require(url.query(percentEncoded: true))
        // Nothing in the name can start a new parameter, end the query, or read as a space.
        #expect(query.split(separator: "&").count == 6)
        #expect(!query.contains("#"))
        #expect(!query.contains("+"))
        #expect(!query.contains(" "))
        #expect(query.contains("Barnes%20%26%20Noble%20%232%20%3D%20C%2B%2B%2050%25%20off%3F%20%5BCaf%C3%A9%5D"))
        #expect(value("dropoff[nickname]", in: url) == tricky)
        // A multi-line address is sent as one line.
        #expect(value("dropoff[formatted_address]", in: url) == "1 Main St, Springfield")
    }

    @Test func blankLongAndControlCharacterTextIsCleaned() {
        #expect(RideLinkBuilder.cleaned(nil) == nil)
        #expect(RideLinkBuilder.cleaned("   \n  ") == nil)
        #expect(RideLinkBuilder.cleaned("  Joe's   Pizza \t") == "Joe's Pizza")
        #expect(RideLinkBuilder.cleaned("Tab\u{0007}Bell") == "TabBell")
        let long = String(repeating: "a", count: 500)
        #expect(RideLinkBuilder.cleaned(long)?.count == RideLinkBuilder.maxTextLength)
    }

    @Test func emptyNameAndDuplicateAddressAreLeftOut() throws {
        let place = RidePlace(latitude: 1, longitude: 2, name: "  ", address: nil)
        let url = try #require(RideLinkBuilder.appURL(for: .uber, request: request(place)))
        #expect(value("dropoff[nickname]", in: url) == nil)
        #expect(value("dropoff[formatted_address]", in: url) == nil)

        let same = RidePlace(latitude: 1, longitude: 2, name: "Main St", address: "Main St")
        let sameURL = try #require(RideLinkBuilder.appURL(for: .uber, request: request(same)))
        #expect(value("dropoff[nickname]", in: sameURL) == "Main St")
        #expect(value("dropoff[formatted_address]", in: sameURL) == nil)
    }

    @Test func coordinatesIgnoreThePhonesLocale() {
        // `String(format:)` without a locale always writes a full stop.
        #expect(RideLinkBuilder.coordinate(52.520008) == "52.520008")
        #expect(RideLinkBuilder.coordinate(-0.1) == "-0.100000")
    }

    @Test func noLinksForAnInvalidDropoffOrPickup() {
        let nowhere = RidePlace(latitude: 0, longitude: 0, name: "Unknown")
        let outOfRange = RidePlace(latitude: 123, longitude: 0)
        let notANumber = RidePlace(latitude: .nan, longitude: 1)
        for bad in [nowhere, outOfRange, notANumber] {
            #expect(RideLinkBuilder.appURL(for: .uber, request: request(bad)) == nil)
            #expect(RideLinkBuilder.webURL(for: .lyft, request: request(bad)) == nil)
            #expect(RideLinkBuilder.links(for: request(bad)) { _ in true }.isEmpty)
        }
        #expect(RideLinkBuilder.appURL(for: .lyft, request: request(pickup: .place(outOfRange))) == nil)
    }

    // MARK: Installed apps and fallbacks

    @Test func installedAppsOpenDirectlyWithTheWebsiteAsFallback() throws {
        let links = RideLinkBuilder.links(for: request()) { _ in true }
        #expect(links.map(\.provider) == [.uber, .lyft])
        for link in links {
            #expect(link.opensApp)
            #expect(link.url.scheme == link.provider.appScheme)
            #expect(link.fallbackURL?.scheme == "https")
            #expect(link.actionTitle == "Open in \(link.provider.name)")
        }
    }

    @Test func withNoAppsInstalledEveryRowOpensTheWebsite() throws {
        var asked: [String] = []
        let links = RideLinkBuilder.links(for: request()) { url in
            asked.append(url.scheme ?? "")
            return false
        }
        // canOpenURL is only ever asked about the two schemes listed in Info.plist.
        #expect(asked == ["uber", "lyft"])
        #expect(links.count == 2)
        #expect(links.allSatisfy { !$0.opensApp && $0.url.scheme == "https" && $0.fallbackURL == nil })
        #expect(links.map(\.actionTitle) == ["Open m.uber.com", "Open ride.lyft.com"])
    }

    @Test func onlyTheInstalledAppOpensDirectly() {
        let links = RideLinkBuilder.links(for: request()) { $0.scheme == "lyft" }
        #expect(links.first { $0.provider == .uber }?.opensApp == false)
        #expect(links.first { $0.provider == .lyft }?.opensApp == true)
    }

    @Test func refusedAppLinkFallsBackToTheWebsite() async throws {
        let link = try #require(RideLinkBuilder.links(for: request()) { _ in true }.first)
        var opened: [URL] = []
        let result = await RideLinkBuilder.open(link) { url in
            opened.append(url)
            return url.scheme == "https"
        }
        #expect(opened == [link.url, link.fallbackURL])
        #expect(result == link.fallbackURL)
    }

    @Test func openedAppLinkDoesNotAlsoOpenTheWebsite() async throws {
        let link = try #require(RideLinkBuilder.links(for: request()) { _ in true }.first)
        var opened: [URL] = []
        let result = await RideLinkBuilder.open(link) { url in
            opened.append(url)
            return true
        }
        #expect(opened == [link.url])
        #expect(result == link.url)
    }

    @Test func websiteThatFailsToOpenHasNothingElseToTry() async throws {
        let link = try #require(RideLinkBuilder.links(for: request()) { _ in false }.first)
        var opened: [URL] = []
        let result = await RideLinkBuilder.open(link) { url in
            opened.append(url)
            return false
        }
        #expect(opened == [link.url])
        #expect(result == nil)
    }

    // MARK: Mode

    @Test func rideIsATabButNeverTheSavedOpeningMode() {
        let name = "RideHailingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(DirectionsViewModel.Mode.allCases.contains(.ride))
        #expect(!DirectionsViewModel.Mode.preferable.contains(.ride))
        #expect(!DirectionsViewModel.Mode.ride.startsNavigation)
        #expect(DirectionsViewModel.Mode.ride.mkTransportType == .automobile)

        defaults.set("ride", forKey: Preferences.preferredTravelModeKey)
        #expect(DirectionsViewModel.Mode.preferred(defaults) == nil)
        defaults.set("transit", forKey: Preferences.preferredTravelModeKey)
        #expect(DirectionsViewModel.Mode.preferred(defaults) == .transit)
    }

    @Test func infoPlistListsBothSchemesForCanOpenURL() {
        let schemes = Bundle.main.object(forInfoDictionaryKey: "LSApplicationQueriesSchemes") as? [String] ?? []
        for provider in RideProvider.allCases {
            #expect(schemes.contains(provider.appScheme))
        }
    }
}
