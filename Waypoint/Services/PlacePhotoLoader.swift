import CoreLocation
import Foundation
import OSLog
import UIKit

/// Loads the cover photos of `PlacePhoto` URLs: list rows, cards and thumbnails.
///
/// In order, stopping at the first that answers:
/// 1. The phone's photo cache (`PhotoCache`), at this width or a larger one, including a copy the
///    place card already downloaded straight from Google. Free; never asks the gate.
/// 2. The shared cached endpoint, `GET <supabase>/functions/v1/google/places/photo-cached?place=<id>&w=<400|800>`
///    (contract: kova-web docs/photo-cache.md). One fetch there serves every phone, so most
///    answers come from its cache. It draws one photo from the day's budget, which is handed
///    back when the server says the answer was a cache hit.
/// 3. Only when the endpoint fails and Tower's `google.photo_direct_fallback` allows it: Google
///    directly, as `GooglePhotoLoader` always did.
///
/// A row Apple answered has no Google id, so one is found first with the free id-only Text
/// Search and kept for good (`PlaceIDStore`); the place card's own match is reused when the
/// card was already opened.
///
/// Every step that could reach Google, the endpoint included (a server miss is a Google call),
/// asks `GoogleCallGate` first, so Debug builds, simulators and tests make none.
actor PlacePhotoLoader {
    struct Dependencies: Sendable {
        var send: @Sendable (URLRequest) async throws -> (Data, URLResponse)
        var spend: @Sendable (GoogleCallGate.Kind) throws -> Void
        var refund: @Sendable (GoogleCallGate.Kind) -> Void
        var reportQuotaExceeded: @Sendable () -> Void
        var config: @Sendable () -> RemoteConfig.GoogleSpend
        /// The Supabase project URL and anon key, or nil when the build has none.
        var endpoint: @Sendable () -> (base: URL, anonKey: String)?
        var googleKey: @Sendable () -> String
        var cachedImage: @Sendable (URL) async -> UIImage?
        var generation: @Sendable () async -> Int
        var store: @Sendable (Data, UIImage, URL, Int) async -> UIImage
        var ids: PlaceIDStore
        /// A place the card already matched (id, first photo name), by name and position.
        var cardMatch: @Sendable (String, CLLocationCoordinate2D) async -> (id: String, photoName: String?)?
        var now: @Sendable () -> Date = { Date() }

        static let live = Dependencies(
            send: { try await URLSession.shared.data(for: $0) },
            spend: { try GoogleCallGate.spend($0) },
            refund: { GoogleCallGate.refund($0) },
            reportQuotaExceeded: { GoogleCallGate.reportQuotaExceeded(.places) },
            config: { RemoteFlags.config.googleSpendOrDefault },
            endpoint: {
                guard let raw = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_URL") as? String,
                      let key = Bundle.main.object(forInfoDictionaryKey: "SUPABASE_ANON_KEY") as? String,
                      !key.isEmpty, key != "YOUR_SUPABASE_ANON_KEY",
                      let base = SupabaseBackend.projectURL(from: raw) else { return nil }
                return (base, key)
            },
            googleKey: { GoogleAPIRequest.apiKey },
            cachedImage: { await PhotoCache.shared.image(for: $0) },
            generation: { await PhotoCache.shared.generation },
            store: { await PhotoCache.shared.store($0, image: $1, for: $2, startedAt: $3) },
            ids: .shared,
            cardMatch: { name, coordinate in
                guard let place = await GooglePlacesService.cachedCardPlace(name: name, coordinate: coordinate) else { return nil }
                return (place.id, place.photos?.first?.name)
            })
    }

    static let shared = PlacePhotoLoader(.live)

    /// Endpoint failures in a row before it is left alone for `endpointRest`.
    static let endpointFailureLimit = 3
    static let endpointRest: TimeInterval = 600
    static let requestTimeout: TimeInterval = 15
    /// How far around an Apple row's position the id lookup may match, in degrees of latitude
    /// (~280 m). A restriction, not a bias: a nameless match a block away is worse than none.
    static let matchSpan = 0.0025

    private let deps: Dependencies
    private var running: [URL: Task<UIImage?, Never>] = [:]
    /// Places Google (or the endpoint) said have no photo, for this session.
    private var noPhoto: Set<String> = []
    private var endpointFailures = 0
    private var endpointRestingUntil: Date?

    init(_ deps: Dependencies) { self.deps = deps }

    // MARK: - Reading

    /// The photo if it's already on the phone; never touches the network or the budget.
    func cached(_ url: URL) async -> UIImage? {
        guard let source = PlacePhoto.source(of: url) else { return nil }
        #if DEBUG
        // Screenshots on a simulator, where Google is off: `-KovaStubPhotos YES`.
        if UserDefaults.standard.bool(forKey: "KovaStubPhotos") { return StubPhoto.image(for: source) }
        #endif
        guard let (id, photoName) = await knownPlace(for: source) else { return nil }
        return await cachedImage(placeID: id, photoName: photoName, width: source.width)
    }

    /// The photo, from the phone, the shared cache or (when allowed) Google. Concurrent callers
    /// for the same URL share one load; a caller that goes away doesn't cancel it, so a row
    /// scrolled past still lands in the cache for next time.
    func load(_ url: URL) async -> UIImage? {
        if let task = running[url] { return await task.value }
        let task = Task { await self.fetch(url) }
        running[url] = task
        let image = await task.value
        running[url] = nil
        return image
    }

    private func fetch(_ url: URL) async -> UIImage? {
        guard let source = PlacePhoto.source(of: url) else { return nil }
        if let image = await cached(url) { return image }
        guard let (id, knownName) = await resolve(source) else { return nil }
        // Another row may have bought this place's photo while the id was being found.
        if let image = await cachedImage(placeID: id, photoName: knownName, width: source.width) { return image }
        if noPhoto.contains(id) { return nil }
        let config = deps.config()
        guard config.enabled else { return nil }

        if config.photoEndpoint, endpointIsUp() {
            switch await viaEndpoint(placeID: id, width: source.width) {
            case .image(let image): return image
            case .noPhoto: noPhoto.insert(id); return nil
            case .gated: return nil
            case .failed: break
            }
        }
        guard config.photoDirectFallback else { return nil }
        var photoName = knownName
        if photoName == nil {
            switch await photoNameViaDetails(placeID: id) {
            case .some(let name?): photoName = name
            case .some(nil): noPhoto.insert(id); return nil
            case nil: return nil
            }
        }
        guard let photoName else { return nil }
        return await direct(photoName: photoName, placeID: id, width: source.width)
    }

    // MARK: - Ids

    /// The place id (and first photo, when known) without asking Google.
    private func knownPlace(for source: PlacePhoto.Source) async -> (String, String?)? {
        switch source {
        case .place(let id, let photoName, _):
            return (id, photoName)
        case .match(let name, let lat, let lng, _):
            let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lng)
            if let card = await deps.cardMatch(name, coordinate) { return (card.id, card.photoName) }
            if case .found(let id) = await deps.ids.lookup(name: name, latitude: lat, longitude: lng, now: deps.now()) {
                return (id, nil)
            }
            return nil
        }
    }

    private func resolve(_ source: PlacePhoto.Source) async -> (String, String?)? {
        if let known = await knownPlace(for: source) { return known }
        guard case .match(let name, let lat, let lng, _) = source else { return nil }
        if case .none = await deps.ids.lookup(name: name, latitude: lat, longitude: lng, now: deps.now()) { return nil }
        switch await textSearchID(name: name, latitude: lat, longitude: lng) {
        case .some(let id?):
            await deps.ids.remember(id, name: name, latitude: lat, longitude: lng, now: deps.now())
            return (id, nil)
        case .some(nil):
            await deps.ids.remember(nil, name: name, latitude: lat, longitude: lng, now: deps.now())
            return nil
        case nil:
            return nil
        }
    }

    /// Google's free id-only Text Search, restricted to the row's surroundings. `.some(nil)`:
    /// Google answered with nothing there (remembered); `nil`: no answer (gated, failed).
    private func textSearchID(name: String, latitude: Double, longitude: Double) async -> String?? {
        let key = deps.googleKey()
        guard !key.isEmpty, let url = URL(string: "https://places.googleapis.com/v1/places:searchText") else { return nil }
        let latSpan = Self.matchSpan
        let lngSpan = Self.matchSpan / max(cos(latitude * .pi / 180), 0.1)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = Self.requestTimeout
        GoogleAPIRequest.authorize(&request, key: key)
        // `places.id` only: Google's free "IDs Only" Text Search. Any other field is billed.
        request.setValue("places.id", forHTTPHeaderField: "X-Goog-FieldMask")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "textQuery": name,
            "pageSize": 1,
            "locationRestriction": ["rectangle": [
                "low": ["latitude": latitude - latSpan, "longitude": longitude - lngSpan],
                "high": ["latitude": latitude + latSpan, "longitude": longitude + lngSpan],
            ]],
        ] as [String: Any])
        guard (try? deps.spend(.photoLookup)) != nil else { return nil }
        guard let (data, response) = try? await deps.send(request) else { return nil }
        guard checkGoogle(response) else { return nil }
        struct Body: Decodable { struct Place: Decodable { let id: String }; let places: [Place]? }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        return .some(body.places?.first.map(\.id).flatMap { PlacePhoto.isSafeID($0) ? $0 : nil })
    }

    /// The first photo's name from a photos-only Place Details call: Google's free "IDs Only"
    /// Details SKU. `.some(nil)`: the place has no photo; `nil`: no answer.
    private func photoNameViaDetails(placeID: String) async -> String?? {
        let key = deps.googleKey()
        guard !key.isEmpty, let url = URL(string: "https://places.googleapis.com/v1/places/\(placeID)") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.requestTimeout
        GoogleAPIRequest.authorize(&request, key: key)
        request.setValue("photos", forHTTPHeaderField: "X-Goog-FieldMask")
        guard (try? deps.spend(.photoLookup)) != nil else { return nil }
        guard let (data, response) = try? await deps.send(request) else { return nil }
        guard checkGoogle(response) else { return nil }
        struct Body: Decodable { struct Photo: Decodable { let name: String }; let photos: [Photo]? }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        return .some(body.photos?.first?.name)
    }

    /// True for a 2xx answer; a 429 pauses Places for everyone (`GoogleCallGate`).
    private func checkGoogle(_ response: URLResponse) -> Bool {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        if GoogleCallGate.isQuotaError(status: status) { deps.reportQuotaExceeded() }
        return (200..<300).contains(status)
    }

    // MARK: - Images

    private func cachedImage(placeID: String, photoName: String?, width: Int) async -> UIImage? {
        for candidate in Self.cacheCandidates(placeID: placeID, photoName: photoName, width: width) {
            if let image = await deps.cachedImage(candidate) { return image }
        }
        return nil
    }

    /// Where a copy at least this wide may already be: the place's own entries, then the same
    /// photo bought straight from Google by the place card (any width at or above).
    static func cacheCandidates(placeID: String, photoName: String?, width: Int) -> [URL] {
        var urls = PlacePhoto.widths.filter { $0 >= width }.map { PlacePhoto.cacheURL(placeID: placeID, width: $0) }
        if let photoName {
            urls += GooglePlacesService.photoWidths.filter { $0 >= width }.compactMap { directURL(photoName: photoName, width: $0) }
        }
        return urls
    }

    static func directURL(photoName: String, width: Int) -> URL? {
        var components = URLComponents(string: "https://places.googleapis.com/v1/\(photoName)/media")
        components?.queryItems = [URLQueryItem(name: "maxWidthPx", value: String(width))]
        return components?.url
    }

    enum EndpointResult { case image(UIImage), noPhoto, gated, failed }

    private func endpointIsUp() -> Bool {
        guard let until = endpointRestingUntil else { return true }
        if deps.now() < until { return false }
        endpointRestingUntil = nil
        endpointFailures = 0
        return true
    }

    private func endpointFailed(resting: Bool = false) {
        endpointFailures += 1
        if resting || endpointFailures >= Self.endpointFailureLimit {
            endpointRestingUntil = deps.now().addingTimeInterval(Self.endpointRest)
            Logger.googleGate.notice("Photo endpoint unavailable; resting it for \(Int(Self.endpointRest), privacy: .public)s")
        }
    }

    private func viaEndpoint(placeID: String, width: Int) async -> EndpointResult {
        guard let (base, anonKey) = deps.endpoint() else { return .failed }
        var components = URLComponents(string: Self.endpointPath(base: base))
        components?.queryItems = [URLQueryItem(name: "place", value: placeID), URLQueryItem(name: "w", value: String(width))]
        guard let url = components?.url else { return .failed }
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.requestTimeout
        request.setValue(anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(anonKey)", forHTTPHeaderField: "Authorization")
        do { try deps.spend(.photo) } catch { return .gated }
        let generation = await deps.generation()
        guard let (data, response) = try? await deps.send(request) else {
            deps.refund(.photo)
            endpointFailed()
            return .failed
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        if Self.saysNoPhoto(status: status, response: http) {
            deps.refund(.photo)
            endpointFailures = 0
            return .noPhoto
        }
        guard (200..<300).contains(status), let image = UIImage(data: data) else {
            deps.refund(.photo)
            // 429: the server's own cap or rate limit. Leave it alone for a while rather than
            // knocking every visible row.
            endpointFailed(resting: status == 429)
            return .failed
        }
        endpointFailures = 0
        if Self.isServerCacheHit(http) { deps.refund(.photo) }
        let ready = await deps.store(data, image, PlacePhoto.cacheURL(placeID: placeID, width: width), generation)
        return .image(ready)
    }

    static func endpointPath(base: URL) -> String {
        base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/functions/v1/google/places/photo-cached"
    }

    /// The endpoint's "this place has no photo": 204, or 404 marked `X-Kova-Photo: none`. A bare
    /// 404 is a missing route (an older deploy) and counts as a failure.
    static func saysNoPhoto(status: Int, response: HTTPURLResponse?) -> Bool {
        if status == 204 { return true }
        return status == 404 && response?.value(forHTTPHeaderField: "X-Kova-Photo")?.lowercased() == "none"
    }

    /// Whether the server answered from its own cache (no Google call): `X-Kova-Cache: hit`, or a
    /// CDN's `X-Cache`/`CF-Cache-Status` saying HIT.
    static func isServerCacheHit(_ response: HTTPURLResponse?) -> Bool {
        guard let response else { return false }
        for header in ["X-Kova-Cache", "X-Cache", "CF-Cache-Status"] {
            if let value = response.value(forHTTPHeaderField: header)?.lowercased(), value.hasPrefix("hit") { return true }
        }
        return false
    }

    private func direct(photoName: String, placeID: String, width: Int) async -> UIImage? {
        let key = deps.googleKey()
        guard !key.isEmpty, let url = Self.directURL(photoName: photoName, width: width) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = Self.requestTimeout
        GoogleAPIRequest.authorize(&request, key: key)
        guard (try? deps.spend(.photo)) != nil else { return nil }
        let generation = await deps.generation()
        guard let (data, response) = try? await deps.send(request) else { return nil }
        guard checkGoogle(response), let image = UIImage(data: data) else { return nil }
        return await deps.store(data, image, PlacePhoto.cacheURL(placeID: placeID, width: width), generation)
    }
}

/// Google place ids found for rows Apple answered, by name and position (~11 m). Place ids are
/// the one Places field Google lets apps store indefinitely, so a row's id is looked up once per
/// phone, ever. "Nothing there" answers are kept for a week, then asked again.
actor PlaceIDStore {
    static let shared = PlaceIDStore(fileName: "waypoint-place-ids.json")

    enum Lookup: Equatable { case found(String), none, unknown }

    static let negativeLifetime: TimeInterval = 7 * 86_400
    static let capacity = 5_000

    private struct Entry: Codable { var id: String?; var at: Date }

    private let fileURL: URL?
    private var entries: [String: Entry]?

    /// `fileName` nil keeps it in memory only (tests).
    init(fileName: String?) {
        fileURL = fileName.flatMap { name in
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent(name)
        }
    }

    static func key(name: String, latitude: Double, longitude: Double) -> String {
        let lat = (latitude * 10_000).rounded() / 10_000
        let lng = (longitude * 10_000).rounded() / 10_000
        return "\(name.lowercased())|\(lat)|\(lng)"
    }

    func lookup(name: String, latitude: Double, longitude: Double, now: Date = Date()) -> Lookup {
        guard let entry = load()[Self.key(name: name, latitude: latitude, longitude: longitude)] else { return .unknown }
        if let id = entry.id { return .found(id) }
        return now.timeIntervalSince(entry.at) < Self.negativeLifetime ? .none : .unknown
    }

    func remember(_ id: String?, name: String, latitude: Double, longitude: Double, now: Date = Date()) {
        var all = load()
        all[Self.key(name: name, latitude: latitude, longitude: longitude)] = Entry(id: id, at: now)
        if all.count > Self.capacity {
            for (key, _) in all.sorted(by: { $0.value.at < $1.value.at }).prefix(all.count - Self.capacity) { all[key] = nil }
        }
        entries = all
        guard let fileURL, let data = try? JSONEncoder().encode(all) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func load() -> [String: Entry] {
        if let entries { return entries }
        let loaded = fileURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        entries = loaded
        return loaded
    }
}

#if DEBUG
/// A drawn stand-in photo for Debug screenshots (`-KovaStubPhotos YES`): a colour from the place
/// and its initials. Never in Release, never a request.
enum StubPhoto {
    static func image(for source: PlacePhoto.Source) -> UIImage {
        let seed: String
        let label: String
        switch source {
        case .place(let id, _, _): seed = id; label = String(id.suffix(2)).uppercased()
        case .match(let name, _, _, _):
            seed = name
            label = name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
        }
        let hue = CGFloat(abs(seed.hashValue % 360)) / 360
        let size = CGSize(width: 400, height: 300)
        return UIGraphicsImageRenderer(size: size).image { ctx in
            let colors = [UIColor(hue: hue, saturation: 0.55, brightness: 0.85, alpha: 1).cgColor,
                          UIColor(hue: hue, saturation: 0.75, brightness: 0.45, alpha: 1).cgColor]
            if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 1]) {
                ctx.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            }
            let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 110, weight: .bold),
                                                             .foregroundColor: UIColor.white.withAlphaComponent(0.9)]
            let text = label as NSString
            let box = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: (size.width - box.width) / 2, y: (size.height - box.height) / 2), withAttributes: attributes)
        }
    }
}
#endif
