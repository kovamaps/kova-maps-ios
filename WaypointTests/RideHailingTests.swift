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

    @Test func lyftIsOfferedOnlyWhenBothEndsAreInTheUSCanadaOrPuertoRico() throws {
        func providers(_ country: String?, pickup: RideRequest.PickupCountry = .noFix) -> [RideProvider] {
            var place = empireState
            place.countryCode = country
            var ride = request(place)
            ride.pickupCountry = pickup
            return RideLinkBuilder.links(for: ride) { _ in true }.map(\.provider)
        }
        #expect(providers("US") == [.uber, .lyft])
        #expect(providers("ca") == [.uber, .lyft])
        #expect(providers("PR") == [.uber, .lyft])
        #expect(providers("GB") == [.uber])
        #expect(providers("FR") == [.uber], "Lyft's Europe rides are for North American accounts only")
        // Both ends in the same country: no ride across any border, Canada's included.
        #expect(providers("CA", pickup: .known("ca")) == [.uber, .lyft])
        #expect(providers("CA", pickup: .known("US")) == [.uber])
        #expect(providers("US", pickup: .known("CA")) == [.uber])
        #expect(providers("US", pickup: .known("MX")) == [.uber])
        // A pickup at sea (a ferry, a pier) is no evidence of a border: the drop-off decides.
        #expect(providers("US", pickup: .known(nil)) == [.uber, .lyft])
        // The pickup's country not known yet (or its lookup failed): the drop-off decides, so
        // the row doesn't vanish under the rider's thumb, nor offline.
        #expect(providers("US", pickup: .lookingUp) == [.uber, .lyft])
        #expect(providers("FR", pickup: .lookingUp) == [.uber])
        // ...but Lyft's Open waits for it, while Uber's (no country limit) and a Get don't.
        var waiting = request()
        waiting.pickupCountry = .lookingUp
        let opens = RideLinkBuilder.links(for: waiting) { _ in true }
        #expect(opens.map(\.isPending) == [false, true])
        #expect(RideLinkBuilder.links(for: waiting) { _ in false }.map(\.isPending) == [false, false])
        // And nothing opens from a pending row, whatever was tapped.
        let lyft = try #require(opens.last)
        #expect(RideLinkBuilder.linkToOpen(lyft, tappedFor: waiting, current: waiting, rows: opens) == nil)
        // Unknown drop-off country (a dropped pin, say): Lyft waits until the card has looked it
        // up, so a pin in Paris is never offered Lyft.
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

    // MARK: Trips and Try Again

    @Test func theTripIgnoresTheCountryThatArrivesLater() {
        var unknown = empireState
        unknown.countryCode = nil
        #expect(request(unknown) != request())
        #expect(request(unknown).trip == request().trip, "A country arriving from its lookup is the same ride")
        let elsewhere = RidePlace(latitude: 40.70, longitude: -74.01, name: "Empire State Building")
        #expect(request(elsewhere).trip != request().trip)
    }

    @Test func aTapOpensTheRowAsItIsNowForTheSameTrip() throws {
        let trip = request()
        let rows = RideLinkBuilder.links(for: trip) { _ in true }
        let uber = try #require(rows.first)
        #expect(RideLinkBuilder.linkToOpen(uber, tappedFor: trip, current: trip, rows: rows) == uber)

        // The country arriving meanwhile doesn't make it another trip.
        var later = trip
        later.dropoff.countryCode = "US"
        var earlier = trip
        earlier.dropoff.countryCode = nil
        #expect(RideLinkBuilder.linkToOpen(uber, tappedFor: earlier, current: later, rows: rows) == uber)
    }

    @Test func aTryAgainForAReplacedTripOrAfterLeavingRideOpensNothing() throws {
        let trip = request()
        let elsewhere = request(RidePlace(latitude: 40.70, longitude: -74.01, name: "Battery Park", countryCode: "US"))
        // Get rows: the App Store link is the same whatever the trip, so the trip is compared,
        // not the link.
        let getA = try #require(RideLinkBuilder.links(for: trip) { _ in false }.first)
        let rowsB = RideLinkBuilder.links(for: elsewhere) { _ in false }
        #expect(getA == rowsB.first)
        #expect(RideLinkBuilder.linkToOpen(getA, tappedFor: trip, current: elsewhere, rows: rowsB) == nil)

        let openA = try #require(RideLinkBuilder.links(for: trip) { _ in true }.first)
        let openRowsB = RideLinkBuilder.links(for: elsewhere) { _ in true }
        #expect(RideLinkBuilder.linkToOpen(openA, tappedFor: trip, current: elsewhere, rows: openRowsB) == nil)
        // Ride left: the card passes no current trip.
        #expect(RideLinkBuilder.linkToOpen(openA, tappedFor: trip, current: nil, rows: []) == nil)
    }

    @Test func aGetTapNeverHandsOverTheTripEvenIfTheAppIsNowInstalled() throws {
        let trip = request()
        let get = try #require(RideLinkBuilder.links(for: trip) { _ in false }.first)
        let nowInstalled = RideLinkBuilder.links(for: trip) { _ in true }
        // The row now reads Open and waits for a tap on that: Get promises to send no trip.
        #expect(RideLinkBuilder.linkToOpen(get, tappedFor: trip, current: trip, rows: nowInstalled) == nil)
    }

    @Test func anOpenWhoseAppWasRemovedOpensTheAppStore() throws {
        let trip = request()
        let open = try #require(RideLinkBuilder.links(for: trip) { _ in true }.first)
        let nowMissing = RideLinkBuilder.links(for: trip) { _ in false }
        let link = try #require(RideLinkBuilder.linkToOpen(open, tappedFor: trip, current: trip, rows: nowMissing))
        #expect(!link.opensApp)
        #expect(link.url == RideProvider.uber.appStoreURL)
    }

    @Test func noFallbackOnceTheTripWasReplacedWhileTheFirstLinkWasHandled() async throws {
        let link = try #require(RideLinkBuilder.links(for: request()) { _ in true }.first)
        var stillCurrent = true
        var opened: [URL] = []
        let result = await RideLinkBuilder.open(link, while: { stillCurrent }) { url, _ in
            opened.append(url)
            // Siri replaces the destination while iOS is handling the app link, which then fails.
            await Task.yield()
            stillCurrent = false
            return false
        }
        #expect(opened == [link.url], "The old trip's universal link is not tried")
        #expect(result == nil)
    }

    @Test func anAttemptWhosePreviewHasMovedOnOpensNothing() async throws {
        let link = try #require(RideLinkBuilder.links(for: request()) { _ in true }.first)
        var opened: [URL] = []
        let result = await RideLinkBuilder.open(link, while: { false }) { url, _ in
            opened.append(url)
            return true
        }
        #expect(opened.isEmpty, "Not even the app link opens for a preview that has moved on")
        #expect(result == nil)
    }

    @Test func thePreviewMovesOnWithEveryTripButNotWithItsCountry() async throws {
        let directions = makeDirections()
        directions.lookUpCountry = { _ in "US" }
        let empire = place("Empire State Building", 40.748817, -73.985428)
        directions.start(destination: empire, from: nil)
        directions.mode = .ride
        let first = directions.ridePreviewID
        let firstTrip = try #require(directions.rideRequest).trip

        // The country arriving from its lookup is the same preview.
        await waitUntil { directions.rideCountryCode != nil }
        #expect(directions.ridePreviewID == first)

        // A, then B, then A again: the same trip, but not the same preview, so an attempt from
        // the first one can't come back to life.
        directions.start(destination: place("Battery Park", 40.70, -74.01), from: nil)
        directions.start(destination: empire, from: nil)
        directions.mode = .ride
        #expect(try #require(directions.rideRequest).trip == firstTrip)
        #expect(directions.ridePreviewID != first)

        // Leaving Ride and coming back is a new preview too, and so is closing the card.
        let second = directions.ridePreviewID
        directions.mode = .automobile
        directions.mode = .ride
        #expect(directions.ridePreviewID != second)
        let third = directions.ridePreviewID
        directions.stop()
        #expect(directions.ridePreviewID != third)
    }

    // MARK: Mode

    private func makeDefaults(preferred: DirectionsViewModel.Mode? = nil) -> UserDefaults {
        let name = "RideHailingTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defaults.removePersistentDomain(forName: name)
        if let preferred { defaults.set(preferred.rawValue, forKey: Preferences.preferredTravelModeKey) }
        return defaults
    }

    /// A card whose country lookups go nowhere: tests that enter Ride without caring about the
    /// country make no real geocoding requests.
    private func makeDirections(preferred: DirectionsViewModel.Mode? = nil) -> DirectionsViewModel {
        let directions = DirectionsViewModel(defaults: makeDefaults(preferred: preferred))
        directions.lookUpCountry = { _ in nil }
        // Nor routing requests: a test with a fix and a destination would otherwise ask for one.
        directions.calculatesRoutes = false
        directions.ridePickupMinInterval = 0
        // Location off unless a test says otherwise: no fix then means the drop-off decides.
        directions.locationIsAvailable = { false }
        return directions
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
        let directions = makeDirections()
        directions.mode = .ride
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        #expect(directions.mode == .automobile)
        directions.stop()
    }

    @Test func aNewTripOpensOnThePreferredModeWhenOneIsSet() {
        let directions = makeDirections(preferred: .transit)
        #expect(directions.mode == .transit)
        directions.mode = .ride
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        #expect(directions.mode == .transit)
        directions.stop()
    }

    @Test func replacingTheDestinationWithTheCardOpenLeavesRide() {
        let directions = makeDirections()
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
        let directions = makeDirections(preferred: .walking)
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        directions.stop()
        #expect(directions.mode == .walking)
        #expect(!directions.isActive)
    }

    @Test func aCarScreenDriveEndsTheRidePreview() {
        let directions = makeDirections()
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

    /// Waits for the country lookup the card started (by entering Ride, say) to finish.
    private func settle(_ directions: DirectionsViewModel) async {
        await waitUntil { !directions.isLookingUpRideCountry }
    }

    /// Waits until `condition` holds, failing the test after two seconds rather than hanging.
    private func waitUntil(_ condition: () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting", sourceLocation: sourceLocation)
                return
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func aDroppedPinGetsLyftOnlyOnceItsCountryIsKnownToBeUSOrCanada() async throws {
        for (country, expected) in [("FR", [RideProvider.uber]), ("US", [.uber, .lyft])] {
            let directions = makeDirections()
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
        let directions = makeDirections()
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
        let directions = makeDirections()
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

    /// The editor's open state lives on the trip, not the card: Add Stop swaps the card out and
    /// back, and a rebuilt card has to find the editor as it was left.
    @Test func theStopsEditorKeepsItsStateAcrossCardRebuilds() {
        let directions = makeDirections()
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        #expect(!directions.showsStopEditor, "A trip opens with the editor closed")

        directions.addStop(place("Coffee", 40.74, -73.99))
        #expect(directions.showsStopEditor, "Adding a stop opens the editor, so the new stop shows")

        // Closed with a stop in it: nothing reopens it on its own.
        directions.showsStopEditor = false
        directions.mode = .walking
        #expect(!directions.showsStopEditor)

        directions.showsStopEditor = true
        directions.stop()
        #expect(!directions.showsStopEditor, "The next trip opens with the editor closed")
    }

    @Test func rideRouteCacheKeyIgnoresStopsTimesAndAvoidances() throws {
        let directions = makeDirections()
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

    @Test func rideReusesACachedPlainDriveInsteadOfAskingAgain() throws {
        // The card's own suite of defaults: its saved toll and highway choices start off and
        // never reach the app's settings.
        let directions = makeDirections()
        let here = CLLocation(latitude: 40.70, longitude: -74.00)
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: here)
        directions.mode = .automobile
        let plainDrive = try #require(directions.routeCacheKey)

        // Ride makes exactly the request a plain drive does, whatever the card's own settings.
        directions.addStop(place("Coffee", 40.74, -73.99))
        directions.avoidFerries = true
        directions.avoidTolls = true
        directions.mode = .ride
        #expect(directions.plainDriveCacheKey == plainDrive)
        #expect(directions.routeCacheKey != plainDrive)
        directions.stop()
    }

    @Test func rideTimesTheQuickestDriveWhateverIncidentReportsDid() throws {
        func drive(_ minutes: Double, incident: Bool) -> RouteOption {
            var option = RouteOption(coordinates: [], travelTime: minutes * 60, distanceMeters: 1000,
                                     summary: "\(minutes)", transitSteps: [])
            option.passesReportedIncident = incident
            return option
        }
        // A cached plain drive, reordered by a reported incident: the clean detour comes first.
        let cached = [drive(18, incident: false), drive(12, incident: true), drive(15, incident: false)]
        let picked = try #require(DirectionsViewModel.rideRoute(from: cached))
        #expect(picked.travelTime == 12 * 60, "The quickest, as a fresh Ride request (no reports) gets")
        #expect(!picked.passesReportedIncident)
        #expect(DirectionsViewModel.rideRoute(from: []) == nil)
    }

    @Test func aLookupThatFailsWhileARouteArrivesIsRetriedAtOnce() async throws {
        let directions = makeDirections()
        var asked = 0
        var release: CheckedContinuation<Void, Never>?
        directions.lookUpCountry = { _ in
            asked += 1
            if asked == 1 {
                // Held until a route has arrived, then fails.
                await withCheckedContinuation { release = $0 }
                throw URLError(.notConnectedToInternet)
            }
            return "US"
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        await waitUntil { release != nil }
        // A live route arriving while the lookup is out queues an immediate retry.
        directions.resolveRideCountryIfNeeded(networkIsBack: true)
        release?.resume()
        await waitUntil { directions.rideCountryCode != nil }
        #expect(asked == 2)
        #expect(directions.rideCountryCode == "US")
        directions.stop()
    }

    @Test func aFailedCountryLookupIsRetriedWithoutLeavingRide() async throws {
        let directions = makeDirections()
        var asked = 0
        directions.lookUpCountry = { _ in
            asked += 1
            if asked == 1 { throw URLError(.notConnectedToInternet) }
            return "US"
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        await settle(directions)
        #expect(asked == 1)
        #expect(directions.rideCountryCode == nil, "Offline: Lyft stays hidden")

        // Back in the foreground (or a route arrived): asked again, still on Ride.
        directions.resolveRideCountryIfNeeded()
        await settle(directions)
        #expect(asked == 2)
        #expect(directions.rideCountryCode == "US")
        #expect(directions.mode == .ride)

        // Known now, so not asked a third time; and never outside Ride.
        directions.resolveRideCountryIfNeeded()
        directions.mode = .automobile
        directions.start(destination: place("Dropped Pin", 40.70, -74.01), from: nil)
        directions.resolveRideCountryIfNeeded()
        #expect(!directions.isLookingUpRideCountry, "No lookup was started")
        #expect(asked == 2)
        directions.stop()
    }

    @Test func aFailedLookupKeepsBeingRetriedWithBackoffWhileOnRide() async throws {
        let directions = makeDirections()
        directions.rideCountryRetryDelay = .milliseconds(10)
        var asked = 0
        directions.lookUpCountry = { _ in
            asked += 1
            throw URLError(.notConnectedToInternet)
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        // The first attempt, then retries 10, 20, 40 ms apart: a disabled row is never left
        // with nothing checking.
        await waitUntil { asked >= 4 }
        // Leaving Ride stops them.
        directions.mode = .automobile
        let after = asked
        try await Task.sleep(for: .milliseconds(200))
        #expect(asked == after)
        directions.stop()
    }

    @Test func thePickupsCountryIsLookedUpOnceThereIsAFix() async throws {
        let directions = makeDirections()
        var looked: [CLLocationCoordinate2D] = []
        directions.lookUpCountry = { location in
            looked.append(location.coordinate)
            return location.coordinate.latitude > 32.6 ? "US" : "MX"
        }
        // From Tijuana to a pin in San Diego.
        directions.start(destination: place("Dropped Pin", 32.72, -117.16), from: nil)
        directions.mode = .ride
        await settle(directions)
        #expect(looked.count == 1, "No fix yet: only the drop-off")
        #expect(try #require(directions.rideRequest).pickupCountry == .noFix)
        #expect(RideLinkBuilder.links(for: try #require(directions.rideRequest)) { _ in false }.map(\.provider) == [.uber, .lyft])

        directions.updateOrigin(CLLocation(latitude: 32.52, longitude: -117.03))
        #expect(try #require(directions.rideRequest).pickupCountry == .lookingUp)
        await settle(directions)
        #expect(looked.count == 2)
        let ride = try #require(directions.rideRequest)
        #expect(ride.pickupCountry == .known("MX"))
        #expect(RideLinkBuilder.links(for: ride) { _ in false }.map(\.provider) == [.uber])
        directions.stop()
    }

    @Test func aFirstFixDuringTheDropOffLookupStillGetsItsCountry() async throws {
        let directions = makeDirections()
        var looked: [CLLocationCoordinate2D] = []
        var release: CheckedContinuation<Void, Never>?
        directions.lookUpCountry = { location in
            looked.append(location.coordinate)
            if looked.count == 1 { await withCheckedContinuation { release = $0 } }
            return "US"
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        await waitUntil { release != nil }
        // The first fix lands while the drop-off is still being looked up.
        directions.updateOrigin(CLLocation(latitude: 40.70, longitude: -74.00))
        release?.resume()
        await waitUntil { directions.rideRequest?.pickupCountry == .known("US") }
        #expect(looked.count == 2)
        directions.stop()
    }

    @Test func thePickupsCountryFollowsTheRiderButNotEveryFix() async throws {
        let directions = makeDirections()
        var looked: [CLLocationCoordinate2D] = []
        directions.lookUpCountry = { location in
            looked.append(location.coordinate)
            return location.coordinate.latitude > 32.6 ? "US" : "MX"
        }
        let sanDiego = CLLocation(latitude: 32.72, longitude: -117.16)
        directions.start(destination: place("Dropped Pin", 32.75, -117.15), from: sanDiego)
        directions.mode = .ride
        await waitUntil { directions.rideRequest?.pickupCountry == .known("US") }
        #expect(looked.count == 2)

        // Fixes a few dozen metres on don't ask again.
        directions.updateOrigin(CLLocation(latitude: 32.7205, longitude: -117.1605))
        directions.updateOrigin(CLLocation(latitude: 32.7210, longitude: -117.1600))
        #expect(!directions.isLookingUpRideCountry)
        #expect(looked.count == 2)

        // Across the border, the pickup is asked about again: no Lyft.
        directions.updateOrigin(CLLocation(latitude: 32.52, longitude: -117.03))
        await settle(directions)
        let ride = try #require(directions.rideRequest)
        #expect(ride.pickupCountry == .known("MX"))
        #expect(RideLinkBuilder.links(for: ride) { _ in false }.map(\.provider) == [.uber])
        #expect(looked.count == 3)
        directions.stop()
    }

    @Test func aDropOffNoLimitedProviderServesNeverSendsThePickup() async throws {
        let directions = makeDirections()
        var looked: [CLLocationCoordinate2D] = []
        directions.lookUpCountry = { location in
            looked.append(location.coordinate)
            return "FR"
        }
        directions.start(destination: place("Dropped Pin", 48.8584, 2.2945),
                         from: CLLocation(latitude: 48.85, longitude: 2.35))
        directions.mode = .ride
        await settle(directions)
        #expect(looked.count == 1, "Only the drop-off: in France the pickup's country can't change anything")
        #expect(looked.first?.latitude == 48.8584)
        directions.stop()
    }

    @Test func aLookupForAReplacedDestinationWritesNothing() async throws {
        let directions = makeDirections()
        var release: CheckedContinuation<Void, Never>?
        directions.lookUpCountry = { location in
            // Each answer is decided by the place asked about, not by order: Paris is held.
            guard location.coordinate.latitude > 45 else { return "US" }
            await withCheckedContinuation { release = $0 }
            return "FR"
        }
        directions.start(destination: place("Dropped Pin", 48.85, 2.29), from: nil)
        directions.mode = .ride
        await waitUntil { release != nil }
        // Siri replaces the destination while the Paris lookup is out; the new one answers first.
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        await waitUntil { directions.rideCountryCode == "US" && !directions.isLookingUpRideCountry }
        // Only now does Paris answer.
        release?.resume()
        try await Task.sleep(for: .milliseconds(50))
        #expect(directions.rideCountryCode == "US", "The old pin's FR never lands on the new one")
        directions.stop()
    }

    @Test func aPendingDelayedRetryGoesWithTheTrip() async throws {
        let directions = makeDirections()
        directions.rideCountryRetryDelay = .milliseconds(30)
        var asked = 0
        directions.lookUpCountry = { _ in
            asked += 1
            throw URLError(.notConnectedToInternet)
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        await settle(directions)
        #expect(asked == 1)
        directions.stop()
        try await Task.sleep(for: .milliseconds(120))
        #expect(asked == 1, "Closing the card cancelled the retry")
    }

    @Test func onlyTheEndThatFailedIsAskedAgain() async throws {
        let directions = makeDirections()
        var asked: [Double] = []
        var pickupFails = true
        directions.lookUpCountry = { location in
            asked.append(location.coordinate.latitude)
            if location.coordinate.latitude < 40.72, pickupFails { throw URLError(.notConnectedToInternet) }
            return "US"
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98),
                         from: CLLocation(latitude: 40.70, longitude: -74.00))
        directions.mode = .ride
        await settle(directions)
        #expect(asked == [40.75, 40.70])
        #expect(directions.rideCountryCode == "US")

        pickupFails = false
        directions.resolveRideCountryIfNeeded()
        await settle(directions)
        #expect(asked == [40.75, 40.70, 40.70], "Only the pickup, which failed")
        #expect(directions.rideRequest?.pickupCountry == .known("US"))
        directions.stop()
    }

    @Test func thePickupsCountryCarriesOverToTheNextTripNearby() async throws {
        let directions = makeDirections()
        var asked: [Double] = []
        directions.lookUpCountry = { location in
            asked.append(location.coordinate.latitude)
            return "US"
        }
        let here = CLLocation(latitude: 40.70, longitude: -74.00)
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: here)
        directions.mode = .ride
        await waitUntil { directions.rideRequest?.pickupCountry == .known("US") }
        #expect(asked == [40.75, 40.70])

        // Another trip from the same spot: only the new drop-off is asked about.
        directions.start(destination: place("Dropped Pin", 40.78, -73.96), from: here)
        directions.mode = .ride
        await settle(directions)
        #expect(asked == [40.75, 40.70, 40.78])
        #expect(directions.rideRequest?.pickupCountry == .known("US"))
        directions.stop()
    }

    @Test func anAnswerForAFixTheRiderHasLeftIsDropped() async throws {
        let directions = makeDirections()
        var asked: [Double] = []
        var release: CheckedContinuation<Void, Never>?
        directions.lookUpCountry = { location in
            asked.append(location.coordinate.latitude)
            // The San Diego fix's answer is held; the drop-off and Tijuana answer at once.
            if location.coordinate.latitude == 32.72 { await withCheckedContinuation { release = $0 } }
            return location.coordinate.latitude > 32.6 ? "US" : "MX"
        }
        directions.start(destination: place("Dropped Pin", 32.75, -117.15),
                         from: CLLocation(latitude: 32.72, longitude: -117.16))
        directions.mode = .ride
        await waitUntil { release != nil }
        // Over the border before San Diego's answer comes back.
        directions.updateOrigin(CLLocation(latitude: 32.52, longitude: -117.03))
        #expect(directions.rideRequest?.pickupCountry == .lookingUp)
        release?.resume()
        await waitUntil { directions.rideRequest?.pickupCountry == .known("MX") }
        #expect(asked == [32.75, 32.72, 32.52], "San Diego's US was dropped; Tijuana asked")
        directions.stop()
    }

    @Test func aMovedRiderWhoseRefreshFailsKeepsTheLastAnswer() async throws {
        let directions = makeDirections()
        var offline = false
        directions.lookUpCountry = { _ in
            if offline { throw URLError(.notConnectedToInternet) }
            return "US"
        }
        let here = CLLocation(latitude: 40.70, longitude: -74.00)
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: here)
        directions.mode = .ride
        await waitUntil { directions.rideRequest?.pickupCountry == .known("US") }

        // A kilometre on, and the refresh fails: a refresh is asked for.
        offline = true
        directions.updateOrigin(CLLocation(latitude: 40.709, longitude: -74.00))
        await settle(directions)
        // The refresh failed: the last answer counts rather than Open waiting through retries.
        let ride = try #require(directions.rideRequest)
        #expect(ride.pickupCountry == .known("US"))
        #expect(RideLinkBuilder.links(for: ride) { _ in true }.map(\.isPending) == [false, false])
        directions.stop()
    }

    @Test func aFailedDropOffLookupIsNotResentOnEveryFix() async throws {
        let directions = makeDirections()
        var asked = 0
        directions.lookUpCountry = { _ in
            asked += 1
            throw URLError(.notConnectedToInternet)
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        await settle(directions)
        #expect(asked == 1)
        // A fix a second, for a while: none of them asks about the drop-off again.
        for step in 0..<10 {
            directions.updateOrigin(CLLocation(latitude: 40.70 + Double(step) * 0.01, longitude: -74.00))
        }
        #expect(!directions.isLookingUpRideCountry)
        #expect(asked == 1)
        directions.stop()
    }

    @Test func withLocationOnLyftWaitsForAFirstFix() throws {
        let directions = makeDirections()
        directions.locationIsAvailable = { true }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        var ride = try #require(directions.rideRequest)
        ride.dropoff.countryCode = "US"
        #expect(ride.pickupCountry == .lookingUp)
        #expect(RideLinkBuilder.links(for: ride) { _ in true }.map(\.isPending) == [false, true])
        directions.stop()
    }

    @Test func backFromTheBackgroundTheOldAnswerWaitsForAFreshFix() async throws {
        let directions = makeDirections()
        directions.lookUpCountry = { _ in "US" }
        let here = CLLocation(latitude: 40.70, longitude: -74.00)
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: here)
        directions.mode = .ride
        await waitUntil { directions.rideRequest?.pickupCountry == .known("US") }
        // A quick trip to another app (Uber, to compare) changes nothing.
        directions.appDidEnterBackground()
        directions.appDidBecomeActive()
        #expect(directions.rideRequest?.pickupCountry == .known("US"))
        // A real absence: the old answer waits for a fresh fix...
        directions.staleAfterBackground = -1
        directions.appDidEnterBackground()
        directions.appDidBecomeActive()
        #expect(directions.rideRequest?.pickupCountry == .lookingUp)
        directions.updateOrigin(here)
        #expect(directions.rideRequest?.pickupCountry == .known("US"))
        directions.stop()
    }

    @Test func withNoFixForAWhileTheDropOffDecides() async throws {
        let directions = makeDirections()
        directions.locationIsAvailable = { true }
        directions.noFixWait = .milliseconds(20)
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        #expect(directions.rideRequest?.pickupCountry == .lookingUp)
        await waitUntil { directions.rideRequest?.pickupCountry == .noFix }
        directions.stop()
    }

    @Test func aGeocoderThatKeepsFailingForThePickupGivesWay() async throws {
        let directions = makeDirections()
        directions.rideCountryRetryDelay = .milliseconds(5)
        directions.lookUpCountry = { location in
            if location.coordinate.latitude < 40.72 { throw URLError(.timedOut) }
            return "US"
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98),
                         from: CLLocation(latitude: 40.70, longitude: -74.00))
        directions.mode = .ride
        await waitUntil { directions.rideRequest?.pickupCountry == .noFix }
        let ride = try #require(directions.rideRequest)
        #expect(RideLinkBuilder.links(for: ride) { _ in true }.map(\.isPending) == [false, false])
        directions.stop()
    }

    @Test func aHungLookupTimesOutEvenIfItIgnoresCancellation() async throws {
        let directions = makeDirections()
        directions.lookupTimeout = .milliseconds(30)
        var asked = 0
        directions.lookUpCountry = { _ in
            asked += 1
            // Never answers, and ignores cancellation, like a stalled completion handler.
            await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
            return "US"
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        await waitUntil { asked == 1 && !directions.isLookingUpRideCountry }
        directions.stop()
    }

    @Test func givingWayFollowsTheRiderInAndOutOfWhereTheLookupFailed() async throws {
        let directions = makeDirections()
        var failing = false
        directions.lookUpCountry = { _ in
            if failing { throw URLError(.timedOut) }
            return "US"
        }
        let a = CLLocation(latitude: 40.70, longitude: -74.00)
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: a)
        directions.mode = .ride
        await waitUntil { directions.rideRequest?.pickupCountry == .known("US") }

        // A refresh 1 km on fails: the last answer counts there.
        failing = true
        let b = CLLocation(latitude: 40.709, longitude: -74.00)
        directions.updateOrigin(b)
        await settle(directions)
        #expect(directions.rideRequest?.pickupCountry == .known("US"))

        // Another 1 km on, away from where it failed: Open waits again.
        directions.updateOrigin(CLLocation(latitude: 40.718, longitude: -74.00))
        #expect(directions.rideRequest?.pickupCountry == .lookingUp)
        directions.stop()
    }

    @Test func aPickupLookupThatFailsAfterTheRiderMovedOnAsksAboutTheNewSpot() async throws {
        let directions = makeDirections()
        var asked: [Double] = []
        var release: CheckedContinuation<Void, Never>?
        directions.lookUpCountry = { location in
            asked.append(location.coordinate.latitude)
            if location.coordinate.latitude == 40.70 {
                await withCheckedContinuation { release = $0 }
                throw URLError(.timedOut)
            }
            return "US"
        }
        directions.start(destination: place("Dropped Pin", 40.75, -73.98),
                         from: CLLocation(latitude: 40.70, longitude: -74.00))
        directions.mode = .ride
        await waitUntil { release != nil }
        // A kilometre on while that lookup is out; then it fails.
        directions.updateOrigin(CLLocation(latitude: 40.709, longitude: -74.00))
        release?.resume()
        // The new spot is asked about straight away, not after the retry delay.
        await waitUntil { directions.rideRequest?.pickupCountry == .known("US") }
        #expect(asked == [40.75, 40.70, 40.709])
        directions.stop()
    }

    @Test func aTimedRaceReturnsAtOnceWhenItsCallerIsCancelled() async throws {
        var operationSawCancel = false
        let caller = Task { @MainActor in
            try await DirectionsViewModel.withTimeout(.seconds(60)) {
                // Answers only if cancelled.
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                operationSawCancel = true
                return "late"
            }
        }
        try await Task.sleep(for: .milliseconds(30))
        let start = ContinuousClock.now
        caller.cancel()
        let result = await caller.result
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(throws: CancellationError.self) { try result.get() }
        await waitUntil { operationSawCancel }
    }

    @Test func aTimedRaceThatTheOperationWinsReturnsItsValue() async throws {
        let value = try await DirectionsViewModel.withTimeout(.seconds(60)) { "US" }
        #expect(value == "US")
    }

    @Test func aDestinationWithNoCountryIsAskedAboutOnlyOnce() async throws {
        let directions = makeDirections()
        var asked = 0
        directions.lookUpCountry = { _ in
            asked += 1
            return nil  // A pin in the sea: definitely no country.
        }
        directions.start(destination: place("Dropped Pin", 30.0, -40.0), from: nil)
        directions.mode = .ride
        await settle(directions)
        #expect(asked == 1)

        // Routes arriving and returns to the app don't ask again.
        directions.resolveRideCountryIfNeeded()
        directions.resolveRideCountryIfNeeded()
        #expect(!directions.isLookingUpRideCountry, "No lookup was started")
        #expect(asked == 1)
        #expect(directions.rideCountryCode == nil)

        // A new destination is asked about afresh.
        directions.start(destination: place("Dropped Pin", 31.0, -41.0), from: nil)
        directions.mode = .ride
        await settle(directions)
        #expect(asked == 2)
        directions.stop()
    }

    // The map skips flattening only for the close a car-screen trip causes (its follow camera is
    // being set up); every other close, a phone Go included, flattens as before.
    @Test func onlyACarTripEndingARidePreviewSkipsTheFlatten() {
        let directions = makeDirections()
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        directions.endRidePreviewForCarTrip()
        #expect(!directions.isActive)
        #expect(directions.consumeEndedForCarTrip(), "The car trip's close skips the flatten")
        #expect(!directions.consumeEndedForCarTrip(), "Once only")

        // A drive previewed on the phone isn't ended by a car trip, and a phone close flattens.
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .automobile
        directions.endRidePreviewForCarTrip()
        #expect(directions.isActive)
        directions.stop()
        #expect(!directions.consumeEndedForCarTrip())

        // A card reopened before the map saw the car-trip close doesn't carry the skip over.
        directions.start(destination: place("Dropped Pin", 40.75, -73.98), from: nil)
        directions.mode = .ride
        directions.endRidePreviewForCarTrip()
        directions.start(destination: place("Dropped Pin", 40.70, -74.01), from: nil)
        directions.stop()
        #expect(!directions.consumeEndedForCarTrip())
    }

    /// The schemes are added by a Debug-only build script, with the Ride tab; a Release build
    /// (where `FeatureFlags.rideHailing` is off) declares neither.
    @Test func infoPlistListsBothSchemesOnlyWhileRideIsOn() {
        let schemes = Bundle.main.object(forInfoDictionaryKey: "LSApplicationQueriesSchemes") as? [String] ?? []
        for provider in RideProvider.allCases {
            #expect(schemes.contains(provider.appScheme) == FeatureFlags.rideHailing)
        }
    }
}
