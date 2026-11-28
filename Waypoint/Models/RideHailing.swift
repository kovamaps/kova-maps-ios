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
    /// `LSApplicationQueriesSchemes` in Info.plist, or `canOpenURL` always says no.
    var appScheme: String { rawValue }

    /// Shown on the row when the app isn't installed and the link opens the provider's website.
    var webName: String {
        switch self {
        case .uber: "m.uber.com"
        case .lyft: "ride.lyft.com"
        }
    }
}

/// One end of a ride. Coordinates are kept as plain numbers so the type stays `Equatable`.
struct RidePlace: Equatable, Sendable {
    var latitude: Double
    var longitude: Double
    /// What the provider shows as the stop's title, e.g. "Empire State Building".
    var name: String?
    /// One line of address under the title.
    var address: String?

    init(latitude: Double, longitude: Double, name: String? = nil, address: String? = nil) {
        self.latitude = latitude
        self.longitude = longitude
        self.name = name
        self.address = address
    }

    init(coordinate: CLLocationCoordinate2D, name: String? = nil, address: String? = nil) {
        self.init(latitude: coordinate.latitude, longitude: coordinate.longitude, name: name, address: address)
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
}

/// How a provider row opens: straight into the app when it's installed, otherwise its website.
struct RideLink: Equatable, Sendable {
    let provider: RideProvider
    /// The link the row opens first.
    let url: URL
    /// Tried if opening `url` fails (the app was removed after the row was drawn, say). nil when
    /// `url` is already the website.
    let fallbackURL: URL?
    /// True when `url` goes to the installed app rather than a website.
    let opensApp: Bool

    var actionTitle: String {
        opensApp ? "Open in \(provider.name)" : "Open \(provider.webName)"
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

    /// Six decimals (about 10 cm), always with a full stop: `String(format:)` ignores the phone's
    /// locale, so a German phone doesn't send "40,748817".
    static func coordinate(_ value: Double) -> String {
        String(format: "%.6f", value)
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
        // Control characters have no business in a title.
        joined.unicodeScalars.removeAll { CharacterSet.controlCharacters.contains($0) }
        guard !joined.isEmpty else { return nil }
        if joined.count > maxTextLength {
            joined = String(joined.prefix(maxTextLength)).trimmingCharacters(in: .whitespaces)
        }
        return joined
    }

    static func query(_ items: [(String, String)]) -> String {
        items.map { "\(percentEncode($0.0))=\(percentEncode($0.1))" }.joined(separator: "&")
    }

    /// The query both of a provider's links share. nil when the drop-off (or a set pickup) isn't a
    /// real coordinate, so no row offers a ride to nowhere.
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
        if let nameKey, let name = cleaned(place.name) { items.append(("\(prefix)[\(nameKey)]", name)) }
        if let addressKey, let address = cleaned(place.address), address != cleaned(place.name) {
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

    /// The website version of the same link, for a phone without the app. Uber's universal link
    /// opens the app if it turns out to be there, and otherwise Uber's mobile site; Lyft's is the
    /// web address Lyft's own iOS SDK opens when it isn't using the app (`ride.lyft.com/u`).
    static func webURL(for provider: RideProvider, request: RideRequest) -> URL? {
        guard let items = queryItems(for: provider, request: request) else { return nil }
        switch provider {
        case .uber: return URL(string: "https://m.uber.com/ul/?" + query(items))
        case .lyft: return URL(string: "https://ride.lyft.com/u?" + query(items))
        }
    }

    /// One row per provider, in the order shown, each opening the app when `canOpenApp` says it's
    /// installed and the website otherwise. Empty only when the trip has no usable drop-off.
    static func links(for request: RideRequest, canOpenApp: (URL) -> Bool) -> [RideLink] {
        RideProvider.allCases.compactMap { provider in
            guard let web = webURL(for: provider, request: request),
                  let app = appURL(for: provider, request: request) else { return nil }
            if canOpenApp(app) {
                return RideLink(provider: provider, url: app, fallbackURL: web, opensApp: true)
            }
            return RideLink(provider: provider, url: web, fallbackURL: nil, opensApp: false)
        }
    }

    /// Opens a row's link, and its website if the app link is refused. `open` is
    /// `UIApplication.open` in the app and a recorder in tests. Returns the link that opened, or
    /// nil when neither did.
    @MainActor
    @discardableResult
    static func open(_ link: RideLink, using open: @MainActor (URL) async -> Bool) async -> URL? {
        if await open(link.url) { return link.url }
        if let fallback = link.fallbackURL, await open(fallback) { return fallback }
        return nil
    }
}
