import CoreLocation
import CryptoKit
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
        /// Google allowed and switched on, budgets aside (`GoogleCallGate.isSwitchedOn`): when
        /// the photo budget is spent, the endpoint may still be asked for copies it has cached.
        var switchedOn: @Sendable () -> Bool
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
            switchedOn: { GoogleCallGate.isSwitchedOn },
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
    /// How long a row or place whose last try failed is left alone, however often it reappears.
    static let failureBackoff: TimeInterval = 300

    private let deps: Dependencies
    private var running: [URL: Task<UIImage?, Never>] = [:]
    private var purchasing: [URL: Task<Answer<UIImage?>, Never>] = [:]
    /// Rows and places whose last try failed, resting until then (in memory).
    private var failedUntil: [URL: Date] = [:]
    private var endpointFailures = 0
    private var endpointRestingUntil: Date?
    /// The rest is the server's own cap (429), not an outage: nothing is bought from Google
    /// until it ends either.
    private var endpointThrottled = false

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
    /// for the same URL share one load; a caller that goes away doesn't cancel it once started,
    /// so a row scrolled past still lands in the cache for next time. (`GooglePhotoImage` waits
    /// for a row to stay on screen briefly before calling this, so a fling buys nothing.)
    func load(_ url: URL) async -> UIImage? {
        if let task = running[url] { return await task.value }
        let task = Task { await self.fetch(url) }
        running[url] = task
        let image = await task.value
        running[url] = nil
        return image
    }

    /// What a Google or endpoint step came back with: an answer, a "no" from the gate (asked
    /// again next time, free), or a failure (rests `failureBackoff` before being asked again).
    enum Answer<Value: Sendable>: Sendable { case value(Value), gated, failed }

    private func fetch(_ url: URL) async -> UIImage? {
        guard let source = PlacePhoto.source(of: url) else { return nil }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "KovaStubPhotos") { return StubPhoto.image(for: source) }
        #endif
        var known = await knownPlace(for: source)
        if let (id, name) = known, let image = await cachedImage(placeID: id, photoName: name, width: source.width) {
            return image
        }
        if let until = failedUntil[url], deps.now() < until { return nil }
        if known == nil {
            switch await lookUp(source) {
            case .value(let found?): known = found
            case .value(nil), .gated: return nil
            case .failed: failedUntil[url] = deps.now().addingTimeInterval(Self.failureBackoff); return nil
            }
        }
        guard let (id, knownName) = known else { return nil }
        // One purchase per place and width, however it was reached: a matched search row and a
        // shelf card for the same place share it.
        let key = PlacePhoto.cacheURL(placeID: id, width: source.width)
        if let until = failedUntil[key], deps.now() < until { return nil }
        if let task = purchasing[key] {
            if case .value(let image) = await task.value { return image }
            return nil
        }
        let task = Task { await self.purchase(placeID: id, knownName: knownName, width: source.width) }
        purchasing[key] = task
        let answer = await task.value
        purchasing[key] = nil
        switch answer {
        case .value(let image): return image
        case .gated: return nil
        case .failed:
            failedUntil[key] = deps.now().addingTimeInterval(Self.failureBackoff)
            return nil
        }
    }

    private func purchase(placeID id: String, knownName: String?, width: Int) async -> Answer<UIImage?> {
        // Another row may have bought this place's photo while the id was being found.
        if let image = await cachedImage(placeID: id, photoName: knownName, width: width) { return .value(image) }
        if await deps.ids.hasNoPhoto(id, now: deps.now()) { return .value(nil) }
        let config = deps.config()
        guard config.enabled else { return .gated }

        let endpointUp = endpointIsUp()
        if config.photoEndpoint, !endpointUp, endpointThrottled { return .gated }
        if config.photoEndpoint, endpointUp {
            switch await viaEndpoint(placeID: id, width: width) {
            case .image(let image): return .value(image)
            case .noPhoto:
                await deps.ids.markNoPhoto(id, now: deps.now())
                return .value(nil)
            case .gated: return .gated
            case .failed: break
            }
        }
        guard config.photoDirectFallback else { return .failed }
        var photoName = knownName
        if photoName == nil {
            switch await photoNameViaDetails(placeID: id) {
            case .value(let name?): photoName = name
            case .value(nil):
                await deps.ids.markNoPhoto(id, now: deps.now())
                return .value(nil)
            case .gated: return .gated
            case .failed: return .failed
            }
        }
        guard let photoName else { return .failed }
        return await direct(photoName: photoName, placeID: id, width: width)
    }

    // MARK: - Ids

    /// The place id (and first photo, when known) without asking Google.
    private func knownPlace(for source: PlacePhoto.Source) async -> (String, String?)? {
        switch source {
        case .place(let id, let photoName, _):
            return (id, photoName)
        case .match(let name, let lat, let lng, _, _):
            let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lng)
            if let card = await deps.cardMatch(name, coordinate) { return (card.id, card.photoName) }
            if case .found(let id, let photoName) = await deps.ids.lookup(name: name, latitude: lat, longitude: lng, now: deps.now()) {
                return (id, photoName)
            }
            return nil
        }
    }

    /// Finds an Apple row's Google id with the free lookup. `.value(nil)`: nothing there.
    private func lookUp(_ source: PlacePhoto.Source) async -> Answer<(String, String?)?> {
        guard case .match(let name, let lat, let lng, let span, _) = source else { return .value(nil) }
        if case .none = await deps.ids.lookup(name: name, latitude: lat, longitude: lng, now: deps.now()) { return .value(nil) }
        switch await textSearchID(name: name, latitude: lat, longitude: lng, spanMetres: span) {
        case .value(let id?):
            await deps.ids.remember(id, name: name, latitude: lat, longitude: lng, verified: false, now: deps.now())
            return .value((id, nil))
        case .value(nil):
            await deps.ids.remember(nil, name: name, latitude: lat, longitude: lng, verified: false, now: deps.now())
            return .value(nil)
        case .gated: return .gated
        case .failed: return .failed
        }
    }

    /// Google's free id-only Text Search, restricted to the row's surroundings.
    /// `.value(nil)`: Google answered with nothing there.
    private func textSearchID(name: String, latitude: Double, longitude: Double, spanMetres: Int) async -> Answer<String?> {
        let key = deps.googleKey()
        guard !key.isEmpty, let url = URL(string: "https://places.googleapis.com/v1/places:searchText") else { return .gated }
        let latSpan = Double(spanMetres) / 111_000
        let lngSpan = latSpan / max(cos(latitude * .pi / 180), 0.1)
        var request = Self.request(url)
        request.httpMethod = "POST"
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
        guard let data = await sendToGoogle(request, kind: .photoLookup) else { return .failed }
        guard let data = data else { return .gated }
        struct Body: Decodable { struct Place: Decodable { let id: String }; let places: [Place]? }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return .failed }
        return .value(body.places?.first.map(\.id).flatMap { PlacePhoto.isSafeID($0) ? $0 : nil })
    }

    /// The first photo's name from a photos-only Place Details call: Google's free "IDs Only"
    /// Details SKU. `.value(nil)`: the place has no photo.
    private func photoNameViaDetails(placeID: String) async -> Answer<String?> {
        let key = deps.googleKey()
        guard !key.isEmpty, let url = URL(string: "https://places.googleapis.com/v1/places/\(placeID)") else { return .gated }
        var request = Self.request(url)
        GoogleAPIRequest.authorize(&request, key: key)
        request.setValue("photos", forHTTPHeaderField: "X-Goog-FieldMask")
        guard let data = await sendToGoogle(request, kind: .photoLookup) else { return .failed }
        guard let data = data else { return .gated }
        struct Body: Decodable { struct Photo: Decodable { let name: String }; let photos: [Photo]? }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return .failed }
        return .value(body.photos?.first?.name)
    }

    /// Spends one `kind`, sends, and hands the spend back when Google didn't answer with a 2xx
    /// (an unanswered or refused request isn't billed). `nil`: failed; `.some(nil)`: the gate
    /// said no; `.some(data)`: the answer. A 429 pauses Places for everyone (`GoogleCallGate`).
    private func sendToGoogle(_ request: URLRequest, kind: GoogleCallGate.Kind) async -> Data?? {
        guard (try? deps.spend(kind)) != nil else { return .some(nil) }
        guard let (data, response) = try? await deps.send(request) else {
            deps.refund(kind)
            return nil
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        guard (200..<300).contains(status) else {
            deps.refund(kind)
            if GoogleCallGate.isQuotaError(status: status) {
                deps.reportQuotaExceeded()
                return .some(nil)
            }
            return nil
        }
        return .some(data)
    }

    /// Every request here: a short timeout, and never `URLCache`, so the only copy on the phone
    /// is the one `PhotoCache` keeps and expires.
    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: requestTimeout)
        request.httpShouldHandleCookies = false
        return request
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
        endpointThrottled = false
        endpointFailures = 0
        return true
    }

    private func endpointFailed(throttled: Bool = false) {
        endpointFailures += 1
        if throttled { endpointThrottled = true }
        if throttled || endpointFailures >= Self.endpointFailureLimit {
            endpointRestingUntil = deps.now().addingTimeInterval(Self.endpointRest)
            Logger.googleGate.notice("Photo endpoint unavailable; resting it for \(Int(Self.endpointRest), privacy: .public)s")
        }
    }

    private func viaEndpoint(placeID: String, width: Int) async -> EndpointResult {
        guard let (base, anonKey) = deps.endpoint() else { return .failed }
        var components = URLComponents(string: Self.endpointPath(base: base))
        components?.queryItems = [URLQueryItem(name: "place", value: placeID), URLQueryItem(name: "w", value: String(width))]
        guard let url = components?.url else { return .failed }
        var request = Self.request(url)
        request.setValue(anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(anonKey)", forHTTPHeaderField: "Authorization")
        // Today's photo budget spent: the server's cached copies still cost nothing, so ask for
        // those only (`X-Kova-Cache-Only: 1`). A miss then shows a placeholder, never a purchase.
        var cacheOnly = false
        do { try deps.spend(.photo) } catch {
            guard deps.switchedOn() else { return .gated }
            cacheOnly = true
            request.setValue("1", forHTTPHeaderField: "X-Kova-Cache-Only")
        }
        let generation = await deps.generation()
        guard let (data, response) = try? await deps.send(request) else {
            if !cacheOnly { deps.refund(.photo) }
            endpointFailed()
            return cacheOnly ? .gated : .failed
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        let image = (200..<300).contains(status) && status != 204 ? UIImage(data: data) : nil
        if cacheOnly {
            guard let image else { return .gated }
            return .image(await deps.store(data, image, PlacePhoto.cacheURL(placeID: placeID, width: width), generation))
        }
        if Self.saysNoPhoto(status: status, response: http) || Self.rejectsThisPlace(status: status) {
            // About this place, not the endpoint: no fallback, and not an outage.
            deps.refund(.photo)
            endpointFailures = 0
            return .noPhoto
        }
        guard let image else {
            deps.refund(.photo)
            if status == 429 {
                // The server's own cap or rate limit: respected, not routed around. It rests a
                // while, and nothing is bought from Google meanwhile.
                endpointFailed(throttled: true)
                return .gated
            }
            endpointFailed()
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

    /// 400 or 422: the endpoint refused this place id (malformed, unknown). Asking Google
    /// directly would be refused the same way, or buy a photo for the wrong thing.
    static func rejectsThisPlace(status: Int) -> Bool { status == 400 || status == 422 }

    /// Whether the server answered from its own cache (no Google call): `X-Kova-Cache: hit`, or a
    /// CDN's `X-Cache`/`CF-Cache-Status` saying HIT.
    static func isServerCacheHit(_ response: HTTPURLResponse?) -> Bool {
        guard let response else { return false }
        for header in ["X-Kova-Cache", "X-Cache", "CF-Cache-Status"] {
            if let value = response.value(forHTTPHeaderField: header)?.lowercased(), value.hasPrefix("hit") { return true }
        }
        return false
    }

    private func direct(photoName: String, placeID: String, width: Int) async -> Answer<UIImage?> {
        let key = deps.googleKey()
        guard !key.isEmpty, let url = Self.directURL(photoName: photoName, width: width) else { return .gated }
        var request = Self.request(url)
        GoogleAPIRequest.authorize(&request, key: key)
        // Both allowances: the small fallback cap, and the photo budget it is part of.
        guard (try? deps.spend(.photoFallback)) != nil else { return .gated }
        let generation = await deps.generation()
        guard let answer = await sendToGoogle(request, kind: .photo) else {
            deps.refund(.photoFallback)
            return .failed
        }
        guard let data = answer else { deps.refund(.photoFallback); return .gated }
        guard let image = UIImage(data: data) else { return .failed }
        return .value(await deps.store(data, image, PlacePhoto.cacheURL(placeID: placeID, width: width), generation))
    }
}

/// Google place ids found for rows Apple answered, by name and position (~11 m), plus places
/// known to have no photo. Place ids are the one Places field Google lets apps store
/// indefinitely. An id the place card matched (and checked by name and distance) is kept for
/// good; one from the photo lookup alone (`verified: false`) is asked again after 30 days, so a
/// wrong guess doesn't stick. "Nothing there" and "no photo" answers last a week.
///
/// Keys are hashed (no names or positions on disk), the file is protected until first unlock,
/// and writes are batched a couple of seconds apart.
actor PlaceIDStore {
    static let shared = PlaceIDStore(fileName: "waypoint-place-ids.json")

    enum Lookup: Equatable { case found(String, photoName: String?), none, unknown }

    static let negativeLifetime: TimeInterval = 7 * 86_400
    static let unverifiedLifetime: TimeInterval = 30 * 86_400
    static let capacity = 5_000
    static let writeDelay: Duration = .seconds(2)

    private struct Entry: Codable {
        var id: String?
        var photo: String?
        var at: Date
        var verified: Bool? = nil
    }

    private struct Stored: Codable {
        var rows: [String: Entry] = [:]
        /// Place id → when Google (or the endpoint) said it has no photo.
        var noPhoto: [String: Date] = [:]
    }

    private let fileURL: URL?
    private var stored: Stored?
    private var writeScheduled = false

    /// `fileName` nil keeps it in memory only (tests).
    init(fileName: String?) {
        fileURL = fileName.flatMap { name in
            FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent(name)
        }
    }

    static func key(name: String, latitude: Double, longitude: Double) -> String {
        let lat = (latitude * 10_000).rounded() / 10_000
        let lng = (longitude * 10_000).rounded() / 10_000
        let digest = SHA256.hash(data: Data("\(name.lowercased())|\(lat)|\(lng)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func lookup(name: String, latitude: Double, longitude: Double, now: Date = Date()) -> Lookup {
        guard let entry = load().rows[Self.key(name: name, latitude: latitude, longitude: longitude)] else { return .unknown }
        let age = now.timeIntervalSince(entry.at)
        if let id = entry.id {
            if entry.verified == false, age >= Self.unverifiedLifetime { return .unknown }
            return .found(id, photoName: entry.photo)
        }
        return age < Self.negativeLifetime ? .none : .unknown
    }

    /// `photoName`: the place's first photo when known (the place card's match), so the copy the
    /// card bought straight from Google serves the row too. `verified`: the card checked the
    /// match; a lookup guess passes false.
    func remember(_ id: String?, photoName: String? = nil, name: String, latitude: Double, longitude: Double,
                  verified: Bool = true, now: Date = Date()) {
        var all = load()
        all.rows[Self.key(name: name, latitude: latitude, longitude: longitude)] =
            Entry(id: id, photo: photoName, at: now, verified: id == nil ? nil : verified)
        if all.rows.count > Self.capacity {
            for (key, _) in all.rows.sorted(by: { $0.value.at < $1.value.at }).prefix(all.rows.count - Self.capacity) {
                all.rows[key] = nil
            }
        }
        stored = all
        scheduleWrite()
    }

    func hasNoPhoto(_ placeID: String, now: Date = Date()) -> Bool {
        guard let at = load().noPhoto[placeID] else { return false }
        return now.timeIntervalSince(at) < Self.negativeLifetime
    }

    func markNoPhoto(_ placeID: String, now: Date = Date()) {
        var all = load()
        all.noPhoto[placeID] = now
        if all.noPhoto.count > Self.capacity {
            for (key, _) in all.noPhoto.sorted(by: { $0.value < $1.value }).prefix(all.noPhoto.count - Self.capacity) {
                all.noPhoto[key] = nil
            }
        }
        stored = all
        scheduleWrite()
    }

    /// Writes now (tests, and the batched write itself).
    func flush() {
        writeScheduled = false
        guard let fileURL, let stored, let data = try? JSONEncoder().encode(stored) else { return }
        try? data.write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func scheduleWrite() {
        guard fileURL != nil, !writeScheduled else { return }
        writeScheduled = true
        Task {
            try? await Task.sleep(for: Self.writeDelay)
            self.flush()
        }
    }

    private func load() -> Stored {
        if let stored { return stored }
        let loaded = fileURL.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode(Stored.self, from: $0) } ?? Stored()
        stored = loaded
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
        case .match(let name, _, _, _, _):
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
