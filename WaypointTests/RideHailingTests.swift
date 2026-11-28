import Foundation
import MapKit
import Testing
@testable import Waypoint

/// The Ride tab's links: what each provider is sent, how names are escaped, which link a row
/// opens with and without the app installed, and how the Ride mode behaves in the card.
@MainActor
struct RideHailingTests {
    private let empireState = RidePlace(latitude: 40.748817, longitude: -73.985428,
                                        name: "Empire State Building", address: "20 W 34th St, New York, NY 10001",
                                        countryCode: "US")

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

    @Test func uberUniversalLinkUsesThePathItsAppClaims() throws {
        let app = try #require(RideLinkBuilder.appURL(for: .uber, request: request()))
        let universal = try #require(RideLinkBuilder.universalURL(for: .uber, request: request()))
        // Uber's apple-app-site-association lists "/ul", without a trailing slash.
        #expect(universal.absoluteString.hasPrefix("https://m.uber.com/ul?action=setPickup"))
        #expect(universal.query(percentEncoded: true) == app.query(percentEncoded: true))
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

    @Test func coordinateOnlyDropoffStillHasATitle() throws {
        let pin = RidePlace(latitude: 40.7, longitude: -74.0)
        let url = try #require(RideLinkBuilder.appURL(for: .uber, request: request(pin)))
        #expect(value("dropoff[nickname]", in: url) == "Dropped Pin")
        #expect(value("dropoff[formatted_address]", in: url) == nil)
        #expect(value("dropoff[latitude]", in: url) == "40.700000")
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

    @Test func lyftSendsAnExplicitPickupAndItsUniversalLink() throws {
        let pickup = RidePlace(latitude: 37.7749, longitude: -122.4194)
        let req = request(pickup: .place(pickup))
        let app = try #require(RideLinkBuilder.appURL(for: .lyft, request: req))
        #expect(value("pickup[latitude]", in: app) == "37.774900")
        #expect(value("pickup[longitude]", in: app) == "-122.419400")
        let universal = try #require(RideLinkBuilder.universalURL(for: .lyft, request: req))
        // `/ride` on www.lyft.com is in Lyft's apple-app-site-association.
        #expect(universal.absoluteString.hasPrefix("https://www.lyft.com/ride?id=lyft&"))
        #expect(universal.query(percentEncoded: true) == app.query(percentEncoded: true))
    }

    @Test func lyftIsOfferedOnlyInTheUnitedStatesAndCanada() {
        func providers(_ country: String?) -> [RideProvider] {
            var place = empireState
            place.countryCode = country
            return RideLinkBuilder.links(for: request(place)) { _ in true }.map(\.provider)
        }
        #expect(providers("US") == [.uber, .lyft])
        #expect(providers("ca") == [.uber, .lyft])
        #expect(providers("GB") == [.uber])
        #expect(providers("FR") == [.uber])
        // Unknown country (a dropped pin, say): Lyft waits until the card has looked it up, so a
        // pin in Paris is never offered Lyft.
        #expect(providers(nil) == [.uber])
        #expect(providers("") == [.uber])
    }

    // MARK: Escaping and text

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

    @Test func formatCharactersLikeTheZeroWidthJoinerSurvive() {
        // 👩‍💻 is three scalars held together by U+200D; a Hindi conjunct uses U+200C/D too.
        let family = "Café 👩\u{200D}💻 Lab"
        #expect(RideLinkBuilder.cleaned(family) == family)
        #expect(RideLinkBuilder.cleaned("क्\u{200D}ष") == "क्\u{200D}ष")
    }

    @Test func titleFallsBackFromNameToAddressToDroppedPin() throws {
        #expect(RideLinkBuilder.title(for: RidePlace(latitude: 1, longitude: 2, name: "Home")) == "Home")
        #expect(RideLinkBuilder.title(for: RidePlace(latitude: 1, longitude: 2, name: "  ", address: "5 Elm St")) == "5 Elm St")
        #expect(RideLinkBuilder.title(for: RidePlace(latitude: 1, longitude: 2)) == "Dropped Pin")

        // An address that only repeats the title isn't sent twice.
        let addressOnly = RidePlace(latitude: 1, longitude: 2, name: nil, address: "5 Elm St")
        let url = try #require(RideLinkBuilder.appURL(for: .uber, request: request(addressOnly)))
        #expect(value("dropoff[nickname]", in: url) == "5 Elm St")
        #expect(value("dropoff[formatted_address]", in: url) == nil)

        let same = RidePlace(latitude: 1, longitude: 2, name: "Main St", address: "Main St")
        let sameURL = try #require(RideLinkBuilder.appURL(for: .uber, request: request(same)))
        #expect(value("dropoff[nickname]", in: sameURL) == "Main St")
        #expect(value("dropoff[formatted_address]", in: sameURL) == nil)
    }

    @Test func coordinatesUseAFullStopEvenInACommaDecimalLocale() throws {
        let german = Locale(identifier: "de_DE")
        // The trap: the same style in German writes a decimal comma…
        #expect(52.520008.formatted(RideLinkBuilder.coordinateStyle.locale(german)) == "52,520008")
        #expect(String(format: "%.6f", locale: german, 52.520008) == "52,520008")
        // …and the builder's own doesn't, because its locale is fixed, not the phone's.
        #expect(RideLinkBuilder.coordinateStyle.locale.identifier == "en_US_POSIX")
        #expect(RideLinkBuilder.coordinate(52.520008) == "52.520008")
        #expect(RideLinkBuilder.coordinate(-0.1) == "-0.100000")
        #expect(RideLinkBuilder.coordinate(-122.4194) == "-122.419400")
        let url = try #require(RideLinkBuilder.appURL(for: .uber, request: request()))
        for (key, value) in items(url) where key.hasSuffix("tude]") {
            #expect(!value.contains(","), "\(key) = \(value)")
        }
    }

    @Test func noLinksForAnInvalidDropoffOrPickup() {
        let nowhere = RidePlace(latitude: 0, longitude: 0, name: "Unknown")
        let outOfRange = RidePlace(latitude: 123, longitude: 0)
        let notANumber = RidePlace(latitude: .nan, longitude: 1)
        for bad in [nowhere, outOfRange, notANumber] {
            #expect(RideLinkBuilder.appURL(for: .uber, request: request(bad)) == nil)
            #expect(RideLinkBuilder.universalURL(for: .lyft, request: request(bad)) == nil)
            #expect(RideLinkBuilder.links(for: request(bad)) { _ in true }.isEmpty)
        }
        #expect(RideLinkBuilder.appURL(for: .lyft, request: request(pickup: .place(outOfRange))) == nil)
    }

    // MARK: Installed apps and fallbacks

    @Test func installedAppsOpenDirectlyWithTheirUniversalLinkAsFallback() throws {
        let links = RideLinkBuilder.links(for: request()) { _ in true }
        #expect(links.map(\.provider) == [.uber, .lyft])
        for link in links {
            #expect(link.opensApp)
            #expect(link.url.scheme == link.provider.appScheme)
            #expect(link.fallbackURL?.scheme == "https")
            #expect(link.actionTitle == "Open")
            #expect(link.accessibilityTitle == "Open in \(link.provider.name)")
        }
    }

    @Test func withNoAppsInstalledEveryRowIsAGetToTheAppStoreAndSendsNoTrip() throws {
        var asked: [String] = []
        let links = RideLinkBuilder.links(for: request()) { url in
            asked.append(url.scheme ?? "")
            return false
        }
        // canOpenURL is only ever asked about the two schemes listed in Info.plist.
        #expect(asked == ["uber", "lyft"])
        #expect(links.count == 2)
        for link in links {
            #expect(!link.opensApp)
            #expect(link.url == link.provider.appStoreURL)
            #expect(link.url.host == "apps.apple.com")
            #expect(link.url.query == nil, "The App Store link carries nothing about the trip")
            #expect(link.fallbackURL == nil)
        }
        #expect(links.map(\.actionTitle) == ["Get", "Get"])
        #expect(links.map(\.accessibilityTitle) == ["Get Uber on the App Store", "Get Lyft on the App Store"])
    }

    @Test func onlyTheInstalledAppOpensDirectly() {
        let links = RideLinkBuilder.links(for: request()) { $0.scheme == "lyft" }
        #expect(links.first { $0.provider == .uber }?.opensApp == false)
        #expect(links.first { $0.provider == .lyft }?.opensApp == true)
    }

    @Test func installedSetIsAskedOncePerSchemeAndDrivesTheRows() {
        var asked: [URL] = []
        let installed = RideLinkBuilder.installedProviders { url in
            asked.append(url)
            return url.scheme == "uber"
        }
        #expect(asked.map(\.absoluteString) == ["uber://", "lyft://"])
        #expect(installed == [.uber])
        let links = RideLinkBuilder.links(for: request(), installed: installed)
        #expect(links.map(\.opensApp) == [true, false])
    }

    @Test func refusedAppLinkFallsBackToTheUniversalLink() async throws {
        let link = try #require(RideLinkBuilder.links(for: request()) { _ in true }.first)
        var opened: [URL] = []
        var appOnly: [Bool] = []
        let result = await RideLinkBuilder.open(link) { url, onlyInApp in
            opened.append(url)
            appOnly.append(onlyInApp)
            return url.scheme == "https"
        }
        #expect(opened == [link.url, link.fallbackURL])
        // The universal link carries the trip, so it may only open the app, never Safari.
        #expect(appOnly == [false, true])
        #expect(result == link.fallbackURL)
    }

    @Test func openedAppLinkDoesNotAlsoOpenTheFallback() async throws {
        let link = try #require(RideLinkBuilder.links(for: request()) { _ in true }.first)
        var opened: [URL] = []
        let result = await RideLinkBuilder.open(link) { url, _ in
            opened.append(url)
            return true
        }
        #expect(opened == [link.url])
        #expect(result == link.url)
    }

    @Test func twoFailedOpensReportFailure() async throws {
        let link = try #require(RideLinkBuilder.links(for: request()) { _ in true }.first)
        var opened: [URL] = []
        let result = await RideLinkBuilder.open(link) { url, _ in
            opened.append(url)
            return false
        }
        // Both the app link and its universal link were tried, and the card is told nothing
        // opened, so it can offer Try Again.
        #expect(opened == [link.url, link.fallbackURL])
        #expect(result == nil)
    }

    @Test func appStoreRowThatFailsHasNothingElseToTry() async throws {
        let link = try #require(RideLinkBuilder.links(for: request()) { _ in false }.first)
        var opened: [URL] = []
        let result = await RideLinkBuilder.open(link) { url, _ in
            opened.append(url)
            return false
        }
        #expect(opened == [link.url])
        #expect(result == nil)
    }

    // MARK: Mode

    private func makeDefaults(preferred: DirectionsViewModel.Mode? = nil) -> UserDefaults {
        let name = "RideHailingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        if let preferred { defaults.set(preferred.rawValue, forKey: Preferences.preferredTravelModeKey) }
        return defaults
    }

    private func place(_ name: String, _ latitude: Double, _ longitude: Double) -> MKMapItem {
        let item = MKMapItem(location: CLLocation(latitude: latitude, longitude: longitude), address: nil)
        item.name = name
        return item
    }

    @Test func rideIsATabButNeverTheSavedOpeningMode() {
        let defaults = makeDefaults()
        #expect(DirectionsViewModel.Mode.allCases.contains(.ride))
        #expect(!DirectionsViewModel.Mode.preferable.contains(.ride))
        #expect(!DirectionsViewModel.Mode.ride.startsNavigation)
        #expect(DirectionsViewModel.Mode.ride.mkTransportType == .automobile)

        defaults.set("ride", forKey: Preferences.preferredTravelModeKey)
        #expect(DirectionsViewModel.Mode.preferred(defaults) == nil)
        defaults.set("transit", forKey: Preferences.preferredTravelModeKey)
        #expect(DirectionsViewModel.Mode.preferred(defaults) == .transit)
    }

    @Test func savedTripsNeverResumeAsARide() {
        #expect(DirectionsViewModel.Mode.restoring("ride") == .automobile)
        // Records from before the field existed were all drives.
        #expect(DirectionsViewModel.Mode.restoring(nil) == .automobile)
        #expect(DirectionsViewModel.Mode.restoring("hovercraft") == .automobile)
        #expect(DirectionsViewModel.Mode.restoring("walking") == .walking)
        #expect(DirectionsViewModel.Mode.restoring("transit") == .transit)
        #expect(DirectionsViewModel.Mode.restoring("cycling") == .cycling)
    }

    @Test func aNewTripWithTheCardClosedOpensOnDriveNotRide() {
        let directions = DirectionsViewModel(defaults: makeDefaults())
        directions.mode = .ride
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        #expect(directions.mode == .automobile)
        directions.stop()
    }

    @Test func aNewTripOpensOnThePreferredModeWhenOneIsSet() {
        let directions = DirectionsViewModel(defaults: makeDefaults(preferred: .transit))
        #expect(directions.mode == .transit)
        directions.mode = .ride
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        #expect(directions.mode == .transit)
        directions.stop()
    }

    @Test func replacingTheDestinationWithTheCardOpenLeavesRide() {
        let directions = DirectionsViewModel(defaults: makeDefaults())
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        #expect(directions.rideRequest?.dropoff.latitude == 40.75)
        // Siri, a widget or a new search replaces the destination while Ride is showing.
        directions.start(destination: place("Dropped Pin", 40.70, -74.01), from: nil)
        #expect(directions.mode == .automobile)
        #expect(directions.rideRequest?.dropoff.latitude == 40.70)

        // A walk on the card stays a walk when the destination changes.
        directions.mode = .walking
        directions.start(destination: place("Dropped Pin", 40.71, -74.00), from: nil)
        #expect(directions.mode == .walking)
        directions.stop()
    }

    @Test func closingTheCardLeavesRide() {
        let directions = DirectionsViewModel(defaults: makeDefaults(preferred: .walking))
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        directions.stop()
        #expect(directions.mode == .walking)
        #expect(!directions.isActive)
    }

    @Test func aCarScreenDriveEndsTheRidePreview() {
        let directions = DirectionsViewModel(defaults: makeDefaults())
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        directions.endRidePreviewForCarTrip()
        #expect(!directions.isActive)
        #expect(directions.mode == .automobile)

        // Any other preview is the phone's business and stays.
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .walking
        directions.endRidePreviewForCarTrip()
        #expect(directions.isActive)
        #expect(directions.mode == .walking)
        directions.stop()
    }

    @Test func aTripCanNeverNavigateAsARide() {
        // CarPlay starts navigation without a mode, so the trip's own mode is a drive even
        // with the phone's card on Ride; MapScreen keys driving-only behaviour on it.
        let navigation = NavigationViewModel()
        let route = DebugNavigationFixture.route
        navigation.start(route: route, destinationName: "Car trip",
                         destinationCoordinate: route.coordinates.last!, origin: .carPlay)
        #expect(navigation.travelMode == .automobile)
        navigation.end()

        // Every caller blocks it, but driving-only behaviour keys on the trip's mode, so a ride
        // handed in by mistake is navigated as a drive.
        navigation.start(route: route, destinationName: "Car trip",
                         destinationCoordinate: route.coordinates.last!, origin: .phone, mode: .ride)
        #expect(navigation.travelMode == .automobile)
        navigation.end()
    }

    /// Lets the country lookup started by entering Ride finish.
    private func settle(_ directions: DirectionsViewModel) async {
        for _ in 0..<50 where directions.rideCountryCode == nil { await Task.yield() }
    }

    @Test func aDroppedPinGetsLyftOnlyOnceItsCountryIsKnownToBeUSOrCanada() async throws {
        for (country, expected) in [("FR", [RideProvider.uber]), ("US", [.uber, .lyft])] {
            let directions = DirectionsViewModel(defaults: makeDefaults())
            var looked: [CLLocation] = []
            directions.lookUpCountry = { location in
                looked.append(location)
                return country
            }
            directions.start(destination: place("Dropped Pin", 48.8584, 2.2945), from: nil)
            let before = try #require(directions.rideRequest)
            #expect(RideLinkBuilder.links(for: before) { _ in false }.map(\.provider) == [.uber])
            #expect(looked.isEmpty, "Nothing is looked up until Ride is picked")

            directions.mode = .ride
            await settle(directions)
            #expect(looked.count == 1)
            let after = try #require(directions.rideRequest)
            #expect(after.dropoff.countryCode == country)
            #expect(RideLinkBuilder.links(for: after) { _ in false }.map(\.provider) == expected)

            // A new destination forgets the old one's country.
            directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
            #expect(directions.rideCountryCode == nil)
            directions.stop()
        }
    }

    @Test func rideRequestPicksUpHereAndDropsOffAtTheDestination() throws {
        let directions = DirectionsViewModel(defaults: makeDefaults())
        #expect(directions.rideRequest == nil)
        directions.start(destination: place("Empire State Building", 40.748817, -73.985428), from: nil)
        let ride = try #require(directions.rideRequest)
        #expect(ride.pickup == .currentLocation)
        #expect(ride.dropoff.latitude == 40.748817)
        #expect(ride.dropoff.longitude == -73.985428)
        #expect(ride.dropoff.name == "Empire State Building")
        directions.stop()
        #expect(directions.rideRequest == nil)
    }

    @Test func switchingToRideKeepsTheStopsForDrive() {
        let directions = DirectionsViewModel(defaults: makeDefaults())
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.addStop(place("Coffee", 40.74, -73.99))
        directions.addStop(place("Pharmacy", 40.73, -73.99))
        #expect(directions.routedStops.count == 2)

        directions.mode = .ride
        #expect(directions.stops.count == 2, "The stops are kept")
        #expect(directions.routedStops.isEmpty, "…but a ride neither routes through nor pins them")

        directions.mode = .automobile
        #expect(directions.routedStops.map(\.title) == ["Coffee", "Pharmacy"])
        directions.stop()
    }

    @Test func rideRouteCacheKeyIgnoresStopsTimesAndAvoidances() throws {
        let directions = DirectionsViewModel(defaults: makeDefaults())
        let here = CLLocation(latitude: 40.70, longitude: -74.00)
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: here)
        directions.mode = .ride
        let plain = try #require(directions.routeCacheKey)

        directions.addStop(place("Coffee", 40.74, -73.99))
        directions.departureDate = Date().addingTimeInterval(7200)
        directions.avoidFerries = true
        #expect(directions.routeCacheKey == plain, "A ride leaves now, straight there, by the driver's roads")

        // A drive's key does change with them.
        directions.mode = .automobile
        let drive = try #require(directions.routeCacheKey)
        directions.avoidFerries = false
        #expect(directions.routeCacheKey != drive)
        directions.stop()
    }

    @Test func infoPlistListsBothSchemesForCanOpenURL() {
        let schemes = Bundle.main.object(forInfoDictionaryKey: "LSApplicationQueriesSchemes") as? [String] ?? []
        for provider in RideProvider.allCases {
            #expect(schemes.contains(provider.appScheme))
        }
    }
}
