import CoreLocation
import Foundation

/// A place's cover photo, written as a `kova-photo:` URL so every view that already takes a photo
/// `URL` (`GooglePhotoImage`, `PlaceThumbnail`, the shelf cards) can show it unchanged.
///
/// Two kinds:
/// - `kova-photo://place/<placeID>?w=400&photo=<photo name>`: a Google place already known (a
///   shelf, guide or nearby result). Read through the shared cached endpoint
///   `/places/photo-cached?place=<id>&w=<400|800>`. The photo name, when known, is only for the
///   direct fallback.
/// - `kova-photo://match?name=<name>&lat=<lat>&lng=<lng>&w=400`: a row Apple answered (search
///   results, category chips, Around me, venue directories), which carries no Google id. Its id
///   is found once with Google's free id-only Text Search and kept (place ids may be stored
///   indefinitely), then it is read like the first kind.
///
/// Only the two endpoint widths exist, 400 and 800: list rows and cards never need more, and
/// one shared size per place is what lets the server cache answer most requests.
enum PlacePhoto {
    static let scheme = "kova-photo"
    static let widths = [400, 800]

    enum Source: Equatable, Sendable {
        case place(id: String, photoName: String?, width: Int)
        /// `spanMetres`: how far from the row's position its Google match may be.
        case match(name: String, latitude: Double, longitude: Double, spanMetres: Int, width: Int)

        var width: Int {
            switch self {
            case .place(_, _, let w), .match(_, _, _, _, let w): w
            }
        }
    }

    /// The endpoint width for what a view asks: 400 for thumbnails and rows, 800 for cards.
    static func width(for wanted: Int) -> Int {
        widths.first { wanted <= $0 } ?? widths[widths.count - 1]
    }

    /// The cover photo of a place as a list or card shows it, or nil when there is none to try.
    ///
    /// A Google record with photos uses its id (and first photo for the fallback). A Google
    /// record without photos has none, so nothing is asked. Anything else came from Apple and is
    /// matched by name and position.
    static func url(for place: DetailedPlace, maxWidthPx: Int) -> URL? {
        if let photo = place.photos?.first {
            return url(placeID: place.id, photoName: photo.name, maxWidthPx: maxWidthPx)
        }
        if place.isFromGoogle || place.photos != nil { return nil }
        if looksLikeGooglePlaceID(place.id) {
            return url(placeID: place.id, photoName: nil, maxWidthPx: maxWidthPx)
        }
        guard let name = place.displayName?.text, let location = place.location else { return nil }
        return url(matching: name, at: CLLocationCoordinate2D(latitude: location.latitude, longitude: location.longitude),
                   maxWidthPx: maxWidthPx)
    }

    /// Google place ids are at least this long (the endpoint contract's `{10,300}`).
    static let minimumIDLength = 10

    static func url(placeID: String, photoName: String?, maxWidthPx: Int) -> URL? {
        guard isSafeID(placeID), placeID.count >= minimumIDLength else { return nil }
        var c = URLComponents()
        c.scheme = scheme
        c.host = "place"
        c.path = "/" + placeID
        var items = [URLQueryItem(name: "w", value: String(width(for: maxWidthPx)))]
        if let photoName, !photoName.isEmpty { items.append(URLQueryItem(name: "photo", value: photoName)) }
        c.queryItems = items
        return c.url
    }

    /// How far around an Apple row's position its id lookup may match, by default (~a block). A
    /// restriction, not a bias: a namesake down the street is worse than no photo.
    static let defaultMatchSpan = 150
    /// Inside a mall or terminal, where the same chain can sit a few hundred metres apart.
    static let venueMatchSpan = 80

    static func url(matching name: String, at coordinate: CLLocationCoordinate2D, maxWidthPx: Int,
                    spanMetres: Int = defaultMatchSpan) -> URL? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, CLLocationCoordinate2DIsValid(coordinate),
              coordinate.latitude != 0 || coordinate.longitude != 0 else { return nil }
        var c = URLComponents()
        c.scheme = scheme
        c.host = "match"
        // Rounded to ~11 m: the same row from two searches is the same photo and cache entry.
        c.queryItems = [
            URLQueryItem(name: "name", value: trimmed),
            URLQueryItem(name: "lat", value: String(format: "%.4f", coordinate.latitude)),
            URLQueryItem(name: "lng", value: String(format: "%.4f", coordinate.longitude)),
            URLQueryItem(name: "w", value: String(width(for: maxWidthPx))),
        ]
        if spanMetres != defaultMatchSpan {
            c.queryItems?.append(URLQueryItem(name: "r", value: String(spanMetres)))
        }
        return c.url
    }

    static func source(of url: URL) -> Source? {
        guard url.scheme == scheme, let c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let items = c.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        let width = PlacePhoto.width(for: value("w").flatMap(Int.init) ?? widths[0])
        switch c.host {
        case "place":
            let id = String(c.path.dropFirst())
            guard isSafeID(id), id.count >= minimumIDLength else { return nil }
            return .place(id: id, photoName: value("photo"), width: width)
        case "match":
            guard let name = value("name"), !name.isEmpty,
                  let lat = value("lat").flatMap(Double.init), let lng = value("lng").flatMap(Double.init) else { return nil }
            let span = value("r").flatMap(Int.init).map { min(max($0, 20), 1_000) } ?? defaultMatchSpan
            return .match(name: name, latitude: lat, longitude: lng, spanMetres: span, width: width)
        default:
            return nil
        }
    }

    /// The cache key for a place's photo at a width. The photo name is left out, so the same
    /// photo reached from a shelf (with a name) and from a matched search row (without) is one
    /// entry and one purchase.
    static func cacheURL(placeID: String, width: Int) -> URL? {
        guard isSafeID(placeID) else { return nil }
        return URL(string: "\(scheme)://place/\(placeID)?w=\(width)")
    }

    /// Google place ids are long URL-safe tokens ("ChIJ…"). An Apple-built place uses its name
    /// or a UUID as its id, which never fits: names have spaces or are short, UUIDs have dashes
    /// in fixed places.
    static func looksLikeGooglePlaceID(_ id: String) -> Bool {
        guard id.count >= 20, isSafeID(id) else { return false }
        return UUID(uuidString: id) == nil
    }

    static func isSafeID(_ id: String) -> Bool {
        !id.isEmpty && id.count <= 300 && id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
    }
}
