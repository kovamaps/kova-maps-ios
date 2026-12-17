import CoreLocation
import Foundation

/// Handing a trip to a ride-hailing app, the way Apple Maps' and Google Maps' Ride tab does.
///
/// There is nothing to book in Kova Maps itself: each provider row opens Uber or Lyft with the
/// pickup and drop-off already filled in, and the provider shows its own prices and pickup times.
///
/// Why no fares here: Uber's price and time estimates (`GET /v1.2/estimates/price`) need Uber's
/// approval, and its terms forbid using them to compare against other services, which is exactly
/// what a Ride tab does. Lyft's public API is closed to new developers. So the card shows only what
/// Kova Maps worked out itself (the drive time and distance), labelled as such, and never a price.
///
/// Why "Get" rather than a website when the app is missing: neither provider has a web booking
/// page a link can fill in. Uber's `m.uber.com` links and Lyft's `ride.lyft.com/u` both end on a
/// "download the app" page (Uber's by way of an attribution redirect that is handed the
/// destination), so a row without the app goes straight to the App Store and sends no trip.
enum RideProvider: String, CaseIterable, Identifiable, Sendable {
    case uber, lyft

    var id: String { rawValue }

    var name: String {
        switch self {
        case .uber: "Uber"
        case .lyft: "Lyft"
        }
    }

    /// The URL scheme the installed app answers to. Both are listed under
    /// `LSApplicationQueriesSchemes`, or `canOpenURL` always says no. A Debug-only build script in
    /// project.yml adds them, with the Ride tab (`FeatureFlags.rideHailing`); Release has neither.
    var appScheme: String { rawValue }

    /// The app's App Store page, for a phone without it. Carries nothing about the trip.
    var appStoreURL: URL {
        switch self {
        case .uber: URL(string: "https://apps.apple.com/app/id368677368")!
        case .lyft: URL(string: "https://apps.apple.com/app/id529379082")!
        }
    }

    /// ISO 3166 country codes the provider takes rides in, or nil for "nearly everywhere". Lyft
    /// runs in the United States, Canada and Puerto Rico (since July 2025; the geocoder files
    /// Puerto Rico under its own code, PR, not US). Its app also books rides in parts of Europe,
    /// but only for North American accounts, which the app can't tell, so it isn't offered
    /// there. Uber's list is too long and changes too often
    /// to keep here, and its app says so itself where it doesn't operate.
    var countries: Set<String>? {
        switch self {
        case .uber: nil
        case .lyft: ["US", "CA", "PR"]
        }
    }

    /// Whether to offer the provider for a ride from `pickup` to a drop-off in `dropoffCountry`.
    /// Both ends must be in the same country, one it serves: Lyft takes no ride across a border
    /// (help.lyft.com: international trips aren't supported), so not Tijuana to San Diego, nor
    /// Detroit to Windsor.
    /// A provider limited to a few countries is left out until the drop-off's country is known:
    /// a dropped pin in Paris arrives with no country, and must not be offered Lyft before it is.
    /// The pickup only takes it away once its country is known to differ.
    /// The card works countries out from coordinates (`DirectionsViewModel.rideCountryCode`).
    func serves(dropoffCountry: String?, pickup: RideRequest.PickupCountry) -> Bool {
        guard let countries else { return true }
        func served(_ code: String?) -> Bool {
            guard let code = code?.uppercased(), !code.isEmpty else { return false }
            return countries.contains(code)
        }
        guard served(dropoffCountry) else { return false }
        switch pickup {
        // Not known (yet, or the lookup failed): the drop-off decides whether the row is shown,
        // so it isn't pulled from under the rider's thumb, but an Open row stays disabled until
        // the answer is in (`RideLink.isPending`).
        case .noFix, .lookingUp: return true
        // Nowhere (a ferry, a pier): no evidence of a border, so the drop-off decides.
        case .known(nil): return true
        case .known(let code?): return code.uppercased() == dropoffCountry?.uppercased()
        }
    }
}

/// One end of a ride. Coordinates are kept as plain numbers so the type stays `Equatable`.
struct RidePlace: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    /// What the provider shows as the stop's title, e.g. "Empire State Building", or the label a
    /// saved place was given.
    var name: String?
    /// One line of address under the title.
    var address: String?
    /// ISO 3166 code of the country the place is in, when known. Decides which providers are
    /// offered; never sent.
    var countryCode: String?

    init(latitude: Double, longitude: Double, name: String? = nil, address: String? = nil, countryCode: String? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.name = name
        self.address = address
        self.countryCode = countryCode
    }

    init(coordinate: CLLocationCoordinate2D, name: String? = nil, address: String? = nil, countryCode: String? = nil) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude, name: name, address: address,
                  countryCode: countryCode)
    }

    var isValid: Bool {
        latitude.isFinite && longitude.isFinite
            && CLLocationCoordinate2DIsValid(CLLocationCoordinate2D(latitude: latitude, longitude: longitude))
            // (0, 0) is what an unresolved map item reports; nobody is getting a ride there.
            && !(latitude == 0 && longitude == 0)
    }
}

struct RideRequest: Equatable, Sendable {
    enum Pickup: Equatable, Sendable {
        /// "My Location". The provider app locates the rider itself, which is fresher than the fix
        /// the route was planned from and lets it snap to a spot a car can actually stop at.
        case currentLocation
        case place(RidePlace)
    }

    var pickup: Pickup
    var dropoff: RidePlace
    /// The country the rider is being picked up in. Like the drop-off's, it only decides which
    /// providers are offered and is never sent.
    var pickupCountry: PickupCountry = .noFix

    enum PickupCountry: Equatable, Sendable {
        /// The phone has no fix yet, so there's nothing to look up: the provider app finds the
        /// rider itself, and the drop-off alone decides.
        case noFix
        /// There's a fix whose country isn't known yet, its lookup failed, or the rider has moved
        /// on from where it was looked up. The row stays but its Open waits (`RideLink.isPending`);
        /// only a definite answer for another country takes a provider away.
        case lookingUp
        /// The geocoder's answer: an ISO code, or nil for nowhere (a ferry, a pier), which leaves
        /// the drop-off to decide.
        case known(String?)
    }

    /// The ride itself, without what only decides which providers are offered: the drop-off's
    /// country arriving from a lookup changes the request but not the trip being booked.
    var trip: RideRequest {
        var trip = self
        trip.dropoff.countryCode = nil
        trip.pickupCountry = .noFix
        return trip
    }
}

/// How a provider row opens: straight into the installed app with the trip filled in, or the
/// App Store page when it isn't installed.
struct RideLink: Equatable, Sendable {
    let provider: RideProvider
    /// The link the row opens first.
    let url: URL
    /// Tried if opening `url` fails: the provider's universal link, which iOS hands to the app
    /// itself (the app was updated or its scheme refused, say). nil for an App Store row.
    let fallbackURL: URL?
    /// True when `url` goes to the installed app; false when it's the App Store page.
    let opensApp: Bool
    /// An Open row that can't be used yet: the provider only serves some countries and where
    /// the rider is hasn't been confirmed (or has moved on since). Shown, so it doesn't vanish
    /// and come back under the rider's thumb, but disabled, so the trip is never handed to a
    /// provider that turns out not to serve it. A Get row is never pending: it sends nothing.
    var isPending = false

    /// The row's short button: "Open" or "Get", as on the App Store.
    var actionTitle: String { opensApp ? "Open" : "Get" }

    /// What VoiceOver reads for the row.
    var accessibilityTitle: String {
        opensApp ? "Open in \(provider.name)" : "Get \(provider.name) on the App Store"
    }
}

enum RideLinkBuilder {
    /// Characters left as they are in a query: RFC 3986's unreserved set, nothing else.
    /// `URLQueryItem` leaves `+`, `;` and `=` unencoded inside values, and web servers read `+` as
    /// a space, so names like "Barnes & Noble" or "C++ Café #2" are encoded by hand. Brackets in
    /// keys become `%5B`/`%5D`, as in Uber's own examples.
    private static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// The longest name or address passed on. Providers truncate long titles anyway, and a
    /// pasted paragraph shouldn't make a multi-kilobyte URL.
    static let maxTextLength = 120

    static func percentEncode(_ text: String) -> String {
        text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }

    /// Six decimals (about 10 cm), always with a full stop and no grouping, whatever the phone's
    /// region: a German phone must not send "40,748817".
    static let coordinateStyle = FloatingPointFormatStyle<Double>(locale: Locale(identifier: "en_US_POSIX"))
        .precision(.fractionLength(6))
        .grouping(.never)

    static func coordinate(_ value: Double) -> String {
        value.formatted(coordinateStyle)
    }

    /// Newlines from multi-line addresses become ", ", runs of spaces collapse, and the result is
    /// trimmed and capped. An empty result means "leave the field out".
    static func cleaned(_ text: String?) -> String? {
        guard let text else { return nil }
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var joined = lines.joined(separator: ", ")
            .components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
        // Control characters (Cc) have no business in a title. Only those: format characters
        // such as the zero-width joiner hold emoji and some scripts together.
        joined.unicodeScalars.removeAll { $0.properties.generalCategory == .control }
        guard !joined.isEmpty else { return nil }
        if joined.count > maxTextLength {
            joined = String(joined.prefix(maxTextLength)).trimmingCharacters(in: .whitespaces)
        }
        return joined
    }

    static func query(_ items: [(String, String)]) -> String {
        items.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&")
    }

    /// What Uber titles a place with no name or address of its own (a long-pressed spot on the
    /// map, say). Uber's sheet shows the nickname as the stop's title, and a blank one reads as a
    /// missing destination, so there's always something there.
    static let unnamedPlaceTitle = "Dropped Pin"

    /// The stop's title as sent: its name, else its address, else `unnamedPlaceTitle`.
    static func title(for place: RidePlace) -> String {
        cleaned(place.name) ?? cleaned(place.address) ?? unnamedPlaceTitle
    }

    /// The query a provider's links share. nil when the drop-off (or a set pickup) isn't a real
    /// coordinate, so no row offers a ride to nowhere.
    static func queryItems(for provider: RideProvider, request: RideRequest) -> [(String, String)]? {
        guard request.dropoff.isValid else { return nil }
        if case .place(let pickup) = request.pickup, !pickup.isValid { return nil }

        switch provider {
        case .uber:
            // https://developer.uber.com/docs/riders/ride-requests/tutorials/deep-links/introduction
            var items: [(String, String)] = [("action", "setPickup")]
            switch request.pickup {
            case .currentLocation:
                items.append(("pickup", "my_location"))
            case .place(let pickup):
                items += place("pickup", pickup, nameKey: "nickname", addressKey: "formatted_address")
            }
            items += place("dropoff", request.dropoff, nameKey: "nickname", addressKey: "formatted_address")
            return items
        case .lyft:
            // Lyft's own iOS SDK (`LyftDeepLink`) sends coordinates only; it has no fields for a
            // name. With no pickup, the Lyft app starts from the rider's current location.
            var items: [(String, String)] = [("id", "lyft")]
            if case .place(let pickup) = request.pickup {
                items += place("pickup", pickup, nameKey: nil, addressKey: nil)
            }
            items += place("destination", request.dropoff, nameKey: nil, addressKey: nil)
            return items
        }
    }

    private static func place(_ prefix: String, _ place: RidePlace, nameKey: String?, addressKey: String?) -> [(String, String)] {
        var items = [
            ("\(prefix)[latitude]", coordinate(place.latitude)),
            ("\(prefix)[longitude]", coordinate(place.longitude)),
        ]
        let title = title(for: place)
        if let nameKey { items.append(("\(prefix)[\(nameKey)]", title)) }
        // The address only when it adds something to the title.
        if let addressKey, let address = cleaned(place.address), address != title {
            items.append(("\(prefix)[\(addressKey)]", address))
        }
        return items
    }

    /// `uber://?action=setPickup&…` or `lyft://ridetype?id=lyft&…`.
    static func appURL(for provider: RideProvider, request: RideRequest) -> URL? {
        guard let items = queryItems(for: provider, request: request) else { return nil }
        switch provider {
        case .uber: return URL(string: "uber://?" + query(items))
        case .lyft: return URL(string: "lyft://ridetype?" + query(items))
        }
    }

    /// The same link as a universal link, which iOS opens in the installed app: Uber's
    /// `m.uber.com/ul` and Lyft's `www.lyft.com/ride`, the exact paths the two apps claim in
    /// their `apple-app-site-association` files (Uber's lists `/ul` with no trailing slash;
    /// Lyft's, served on both `lyft.com` and `www.lyft.com`, lists `/ride` for its rider app,
    /// `com.zimride.instant`; both checked November 2026).
    /// Only used to reopen an installed app, never as a website: without the app, both end on
    /// a download or marketing page.
    static func universalURL(for provider: RideProvider, request: RideRequest) -> URL? {
        guard let items = queryItems(for: provider, request: request) else { return nil }
        switch provider {
        case .uber: return URL(string: "https://m.uber.com/ul?" + query(items))
        case .lyft: return URL(string: "https://www.lyft.com/ride?" + query(items))
        }
    }

    /// One row per provider that serves the drop-off's country, in the order shown: the app
    /// with the trip filled in when `canOpenApp` says it's installed, its App Store page
    /// otherwise. Empty when the trip has no usable drop-off.
    static func links(for request: RideRequest, canOpenApp: (URL) -> Bool) -> [RideLink] {
        RideProvider.allCases.compactMap { provider in
            guard provider.serves(dropoffCountry: request.dropoff.countryCode, pickup: request.pickupCountry),
                  let app = appURL(for: provider, request: request),
                  let universal = universalURL(for: provider, request: request) else { return nil }
            if canOpenApp(app) {
                return RideLink(provider: provider, url: app, fallbackURL: universal, opensApp: true,
                                isPending: provider.countries != nil && request.pickupCountry == .lookingUp)
            }
            return RideLink(provider: provider, url: provider.appStoreURL, fallbackURL: nil, opensApp: false)
        }
    }

    /// The providers whose app is installed, as `canOpenURL` reports them for the bare schemes.
    /// Asked once when the card appears and again whenever the app comes back to the
    /// foreground, rather than on every redraw.
    @MainActor
    static func installedProviders(canOpen: (URL) -> Bool) -> Set<RideProvider> {
        Set(RideProvider.allCases.filter { provider in
            URL(string: "\(provider.appScheme)://").map(canOpen) ?? false
        })
    }

    /// `links(for:canOpenApp:)` for a set already worked out by `installedProviders`.
    static func links(for request: RideRequest, installed: Set<RideProvider>) -> [RideLink] {
        links(for: request) { url in installed.contains { $0.appScheme == url.scheme } }
    }

    /// What a tap on `tapped` (or a Try Again for it), made while the card showed `trip`, opens
    /// now that the card shows `current` with `rows`. nil means nothing opens:
    /// - The trip changed or Ride was left (`current` is nil) since: a Try Again left up while
    ///   Siri replaced the destination must not book the old trip.
    /// - The row was tapped as Get and its app has been installed since. Get promises to send no
    ///   trip, so the row, which now reads Open, waits for a tap on that.
    /// An Open whose app has since been removed opens the App Store page, which carries no trip.
    static func linkToOpen(_ tapped: RideLink, tappedFor trip: RideRequest,
                           current: RideRequest?, rows: [RideLink]) -> RideLink? {
        guard let current, current.trip == trip.trip,
              let row = rows.first(where: { $0.provider == tapped.provider }), !row.isPending else { return nil }
        if row.opensApp && !tapped.opensApp { return nil }
        return row
    }

    /// Opens a row's link, and its fallback if that is refused. `open` is `UIApplication.open`
    /// in the app and a recorder in tests; its second argument asks for the link to open only in
    /// the app that claims it (`universalLinksOnly`), never Safari. The fallback is always asked
    /// for that way: it carries the trip, and a website would only offer the app's download page
    /// after being handed the destination. Each link is only tried while `isCurrent` still
    /// holds: the preview may have moved on before the task ran, or while iOS handled the first
    /// link. Returns the link
    /// that opened, or nil when none did, which the card reports with a Try Again.
    @MainActor
    @discardableResult
    static func open(_ link: RideLink, while isCurrent: @MainActor () -> Bool = { true },
                     using open: @MainActor (_ url: URL, _ appOnly: Bool) async -> Bool) async -> URL? {
        guard isCurrent() else { return nil }
        if await open(link.url, false) { return link.url }
        guard isCurrent() else { return nil }
        if let fallback = link.fallbackURL, await open(fallback, true) { return fallback }
        return nil
    }
}
