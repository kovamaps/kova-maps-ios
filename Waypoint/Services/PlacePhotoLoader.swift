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
        var spend: @Sendable (GoogleCallGate.Kind) throws -> GoogleCallGate.Reservation
        var refund: @Sendable (GoogleCallGate.Reservation) -> Void
        var reportQuotaExceeded: @Sendable () -> Void
        var config: @Sendable () -> RemoteConfig.GoogleSpend
        /// The Supabase project URL and anon key, or nil when the build has none.
        var endpoint: @Sendable () -> (base: URL, anonKey: String)?
        var googleKey: @Sendable () -> String
        var cachedImage: @Sendable (URL) async -> UIImage?
        var generation: @Sendable () async -> Int
        /// Stores a fetched photo: bytes, decoded image, cache key, the cache generation when it was
        /// asked for, and how long the source said it may be kept (nil: the cache's own lifetime).
        var store: @Sendable (Data, UIImage, URL, Int, TimeInterval?) async -> UIImage
        var ids: PlaceIDStore
        /// A place the card already matched (id, first photo name), by name and position.
        var cardMatch: @Sendable (String, CLLocationCoordinate2D) async -> (id: String, photoName: String?)?
        var now: @Sendable () -> Date = { Date() }

        static let live = Dependencies(
            send: { try await PlacePhotoLoader.session.data(for: $0) },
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
            store: { await PhotoCache.shared.store($0, image: $1, for: $2, startedAt: $3, maxAge: $4) },
            ids: .shared,
            cardMatch: { name, coordinate in
                guard let place = await GooglePlacesService.cachedCardPlace(name: name, coordinate: coordinate) else { return nil }
                return (place.id, place.photos?.first?.name)
            })
    }

    static let shared = PlacePhotoLoader(.live)

    /// No `URLCache` at all: the only copy of a photo on the phone is the one `PhotoCache` keeps
    /// and expires.
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration)
    }()

    /// Errors that mean the request never left the phone, so nothing can have been billed.
    /// Anything else (a timeout, a dropped connection) may have reached Google: the spend is
    /// kept and nothing else is bought for that photo for a while.
    static func neverSent(_ error: Error) -> Bool {
        guard let error = error as? URLError else { return false }
        switch error.code {
        case .notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
             .internationalRoamingOff, .dataNotAllowed, .callIsActive, .appTransportSecurityRequiresSecureConnection:
            return true
        default:
            return false
        }
    }

    /// Endpoint failures in a row before it is left alone for `endpointRest`.
    static let endpointFailureLimit = 3
    static let endpointRest: TimeInterval = 600
    static let requestTimeout: TimeInterval = 15
    /// How long a row or place whose last try failed is left alone, however often it reappears.
    static let failureBackoff: TimeInterval = 300

    private let deps: Dependencies
    private var running: [URL: Task<UIImage?, Never>] = [:]
    private var purchasing: [URL: Task<Answer<UIImage?>, Never>] = [:]
    private var lookingUp: [String: Task<Answer<(String, String?)?>, Never>] = [:]
    /// A 429 on the free lookups rests only them, briefly: it mustn't take place cards away.
    private var lookupsPausedUntil: Date?
    static let lookupPause: TimeInterval = 300
    /// Rows and places whose last try failed, resting until then (in memory).
    private var failedUntil: [URL: Date] = [:]
    private var endpointFailures = 0
    private var endpointRestingUntil: Date?
    /// The rest is the server's own cap (429), not an outage: nothing is bought from Google
    /// until it ends either.
    private var endpointThrottled = false
    /// The status of the last Google answer `sendToGoogle` got (nil: none). Read right after it.
    private var lastGoogleStatus: Int?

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
            switch await sharedLookUp(source) {
            case .value(let found?): known = found
            case .value(nil), .gated: return nil
            case .failed: rest(url); return nil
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
            rest(key)
            return nil
        }
    }

    private func rest(_ key: URL) {
        let now = deps.now()
        if failedUntil.count > 500 { failedUntil = failedUntil.filter { $0.value > now } }
        failedUntil[key] = now.addingTimeInterval(Self.failureBackoff)
    }

    /// One lookup per row, whatever width its views ask for.
    private func sharedLookUp(_ source: PlacePhoto.Source) async -> Answer<(String, String?)?> {
        guard case .match(let name, let lat, let lng, let span, _) = source else { return .value(nil) }
        let key = PlaceIDStore.key(name: name, latitude: lat, longitude: lng, spanMetres: span)
        if let task = lookingUp[key] { return await task.value }
        let task = Task { await self.lookUp(source) }
        lookingUp[key] = task
        let answer = await task.value
        lookingUp[key] = nil
        return answer
    }

    private func purchase(placeID id: String, knownName: String?, width: Int) async -> Answer<UIImage?> {
        // Another row may have bought this place's photo while the id was being found.
        if let image = await cachedImage(placeID: id, photoName: knownName, width: width) { return .value(image) }
        if await deps.ids.hasNoPhoto(id, now: deps.now()) { return .value(nil) }
        let config = deps.config()
        guard config.enabled else { return .gated }

        // With the endpoint off (the default: it isn't deployed, see docs/google-cost.md), Google
        // directly is the way photos come, on the day's photo budget. With it on, Google directly
        // is only the fallback when it fails, and then also under the small fallback cap.
        var fallback: GoogleCallGate.Reservation?
        if config.photoEndpoint {
            let endpointUp = endpointIsUp()
            if !endpointUp, endpointThrottled { return .gated }
            if endpointUp {
                switch await viaEndpoint(placeID: id, width: width) {
                case .image(let image): return .value(image)
                case .noPhoto:
                    await deps.ids.markNoPhoto(id, now: deps.now())
                    return .value(nil)
                case .gated: return .gated
                case .uncertain: return .failed
                case .failed: break
                }
            }
            guard config.photoDirectFallback, !endpointIsThrottled() else { return .failed }
            // The fallback cap first, before any lookup it would need: with the cap used up, a
            // nameless row costs nothing at all. Handed back on every exit that buys nothing.
            guard let slot = try? deps.spend(.photoFallback) else { return .gated }
            fallback = slot
        }
        let refundFallback = { [deps] in fallback.map(deps.refund) }
        var photoName = knownName
        var askedDetails = false
        while true {
            if photoName == nil {
                askedDetails = true
                switch await photoNameViaDetails(placeID: id) {
                case .value(let name?): photoName = name
                case .value(nil):
                    refundFallback()
                    await deps.ids.markNoPhoto(id, now: deps.now())
                    return .value(nil)
                case .gated: refundFallback(); return .gated
                case .failed: refundFallback(); return .failed
                }
            }
            guard let name = photoName else { refundFallback(); return .failed }
            // Another row may have met the server's cap while this one was finding its photo.
            if endpointIsThrottled() { refundFallback(); return .gated }
            switch await direct(photoName: name, placeID: id, width: width) {
            case .bought(let image): return .value(image)
            case .gated: refundFallback(); return .gated
            case .failed: return .failed
            case .staleName where !askedDetails:
                // Photo names expire; a stored one did. One fresh name from the free Details call.
                photoName = nil
            case .staleName: return .failed
            }
        }
    }

    // MARK: - Ids

    /// The place id (and first photo, when known) without asking Google.
    private func knownPlace(for source: PlacePhoto.Source) async -> (String, String?)? {
        switch source {
        case .place(let id, let photoName, _):
            return (id, photoName)
        case .match(let name, let lat, let lng, let span, _):
            let coordinate = CLLocationCoordinate2D(latitude: lat, longitude: lng)
            if let card = await deps.cardMatch(name, coordinate), PlacePhoto.isSafeID(card.id) { return (card.id, card.photoName) }
            if case .found(let id, let photoName) = await deps.ids.lookup(name: name, latitude: lat, longitude: lng,
                                                                           spanMetres: span, now: deps.now()),
               PlacePhoto.isSafeID(id) {
                return (id, photoName)
            }
            return nil
        }
    }

    /// Finds an Apple row's Google id with the free lookup. `.value(nil)`: nothing there.
    private func lookUp(_ source: PlacePhoto.Source) async -> Answer<(String, String?)?> {
        guard case .match(let name, let lat, let lng, let span, _) = source else { return .value(nil) }
        if case .none = await deps.ids.lookup(name: name, latitude: lat, longitude: lng, spanMetres: span, now: deps.now()) {
            return .value(nil)
        }
        switch await textSearchID(name: name, latitude: lat, longitude: lng, spanMetres: span) {
        case .value(let id?):
            await deps.ids.remember(id, name: name, latitude: lat, longitude: lng, verified: false, spanMetres: span, now: deps.now())
            return .value((id, nil))
        case .value(nil):
            await deps.ids.remember(nil, name: name, latitude: lat, longitude: lng, verified: false, spanMetres: span, now: deps.now())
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
        if kind == .photoLookup, let until = lookupsPausedUntil, deps.now() < until { return .some(nil) }
        guard let reservation = try? deps.spend(kind) else { return .some(nil) }
        lastGoogleStatus = nil
        let data: Data, response: URLResponse
        do {
            (data, response) = try await deps.send(request)
        } catch {
            if Self.neverSent(error) { deps.refund(reservation) }
            return nil
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        lastGoogleStatus = status
        guard (200..<300).contains(status) else {
            // Google doesn't bill a refused request.
            deps.refund(reservation)
            lastGoogleStatus = status
            if GoogleCallGate.isQuotaError(status: status) {
                if kind == .photoLookup {
                    lookupsPausedUntil = deps.now().addingTimeInterval(Self.lookupPause)
                } else {
                    deps.reportQuotaExceeded()
                }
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

    /// `.uncertain`: rest this place a while and buy nothing else for it: the request may have
    /// bought the photo upstream (a timeout, an answer that isn't an image), the endpoint refused
    /// this id, or (past the budget) the server had no cached copy.
    enum EndpointResult { case image(UIImage), noPhoto, gated, uncertain, failed }

    private func endpointIsThrottled() -> Bool {
        guard endpointThrottled, let until = endpointRestingUntil else { return false }
        return deps.now() < until
    }

    private func endpointIsUp() -> Bool {
        guard let until = endpointRestingUntil else { return true }
        if deps.now() < until { return false }
        endpointRestingUntil = nil
        endpointThrottled = false
        endpointFailures = 0
        return true
    }

    private func endpointFailed(throttled: Bool = false, retryAfter: TimeInterval? = nil) {
        endpointFailures += 1
        if throttled { endpointThrottled = true }
        if throttled || endpointFailures >= Self.endpointFailureLimit {
            endpointRestingUntil = deps.now().addingTimeInterval(retryAfter ?? Self.endpointRest)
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
        guard let reservation = try? deps.spend(.photo) else { return .gated }
        let generation = await deps.generation()
        let data: Data, response: URLResponse
        do {
            (data, response) = try await deps.send(request)
        } catch {
            if Self.neverSent(error) {
                // The phone is offline, not the endpoint down: nothing spent, no rest, and no
                // fallback (it couldn't reach Google either). The next appearance tries again.
                deps.refund(reservation)
                return .gated
            }
            endpointFailed()
            // A timeout or dropped connection may have bought the photo upstream.
            return .uncertain
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        if status == 429 || status == 503 {
            // The server's daily cap or kill switch: respected, not routed around. It rests for
            // its `Retry-After` (or 10 minutes), and nothing is bought from Google meanwhile.
            deps.refund(reservation)
            endpointFailed(throttled: true, retryAfter: Self.retryAfter(http))
            return .gated
        }
        let image = (200..<300).contains(status) && status != 204 ? UIImage(data: data) : nil
        if Self.saysNoPhoto(status: status) {
            // The endpoint's "this place has no photos": kept a week, no fallback.
            deps.refund(reservation)
            endpointFailures = 0
            return .noPhoto
        }
        if Self.rejectsThisPlace(status: status) {
            // The endpoint refused this id. Not an outage and not a week-long "no photo" (a bad
            // deploy answering 400 must not blank every place): this place rests, no fallback.
            deps.refund(reservation)
            endpointFailures = 0
            return .uncertain
        }
        if (200..<300).contains(status), image == nil {
            // Answered, but not with a photo: it may have been bought upstream.
            return .uncertain
        }
        guard let image else {
            endpointFailed()
            // A 5xx may come after the server already paid Google, so it stays counted; an auth
            // error never got that far.
            if status < 500 { deps.refund(reservation) }
            return .failed
        }
        endpointFailures = 0
        if Self.isServerCacheHit(http) { deps.refund(reservation) }
        // The server says how long this copy may be kept (`Cache-Control: max-age`); the phone
        // keeps it no longer than that, nor than its own lifetime.
        let ready = await deps.store(data, image, PlacePhoto.cacheURL(placeID: placeID, width: width), generation,
                                     Self.maxAge(http))
        return .image(ready)
    }

    /// `Retry-After` in seconds, capped at an hour.
    static func retryAfter(_ response: HTTPURLResponse?) -> TimeInterval? {
        guard let raw = response?.value(forHTTPHeaderField: "Retry-After"), let seconds = TimeInterval(raw.trimmingCharacters(in: .whitespaces)),
              seconds > 0 else { return nil }
        return min(seconds, 3600)
    }

    /// `Cache-Control: max-age=<seconds>`, if given.
    static func maxAge(_ response: HTTPURLResponse?) -> TimeInterval? {
        guard let header = response?.value(forHTTPHeaderField: "Cache-Control") else { return nil }
        for part in header.split(separator: ",") {
            let item = part.trimmingCharacters(in: .whitespaces).lowercased()
            if item.hasPrefix("max-age="), let seconds = TimeInterval(item.dropFirst("max-age=".count)) { return max(seconds, 0) }
        }
        return nil
    }

    static func endpointPath(base: URL) -> String {
        base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/functions/v1/google/places/photo-cached"
    }

    /// The endpoint's "this place has no photos" (kova-web docs/photo-cache.md): 404, or 204.
    /// Only meaningful once the route is deployed, which is when Tower's `photo_endpoint` is
    /// switched on.
    static func saysNoPhoto(status: Int) -> Bool { status == 404 || status == 204 }

    /// 400 or 422: the endpoint refused this place id (malformed, unknown). Asking Google
    /// directly would be refused the same way, or buy a photo for the wrong thing.
    static func rejectsThisPlace(status: Int) -> Bool { status == 400 || status == 422 }

    /// Whether the endpoint itself answered from its cache (no Google call): `X-Kova-Cache: hit`.
    /// Only the endpoint's own header counts: a CDN in front saying HIT says nothing about
    /// whether the endpoint paid Google when it first filled that CDN entry.
    static func isServerCacheHit(_ response: HTTPURLResponse?) -> Bool {
        response?.value(forHTTPHeaderField: "X-Kova-Cache")?.lowercased().hasPrefix("hit") == true
    }

    enum DirectResult { case bought(UIImage), gated, failed, staleName }

    /// Google directly, on the photo budget. The caller holds the fallback slot.
    private func direct(photoName: String, placeID: String, width: Int) async -> DirectResult {
        let key = deps.googleKey()
        guard !key.isEmpty, let url = Self.directURL(photoName: photoName, width: width) else { return .gated }
        var request = Self.request(url)
        GoogleAPIRequest.authorize(&request, key: key)
        let generation = await deps.generation()
        guard let answer = await sendToGoogle(request, kind: .photo) else {
            // 400/404 on a known name: the name expired. Otherwise unanswered: `sendToGoogle`
            // kept or gave back the photo spend as appropriate.
            if let status = lastGoogleStatus, status == 400 || status == 404 { return .staleName }
            return .failed
        }
        guard let data = answer else { return .gated }
        guard let image = UIImage(data: data) else { return .failed }
        return .bought(await deps.store(data, image, PlacePhoto.cacheURL(placeID: placeID, width: width), generation, nil))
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

    /// `spanMetres` nil: the card's checked match, good for any search box. A lookup's guess or
    /// "nothing there" is only good for the box it was made in, so a wider search's guess can't
    /// answer a tighter venue lookup.
    static func key(name: String, latitude: Double, longitude: Double, spanMetres: Int? = nil) -> String {
        let lat = (latitude * 10_000).rounded() / 10_000
        let lng = (longitude * 10_000).rounded() / 10_000
        let scope = spanMetres.map { "|\($0)" } ?? ""
        let normalized = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let digest = SHA256.hash(data: Data("\(normalized)|\(lat)|\(lng)\(scope)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func lookup(name: String, latitude: Double, longitude: Double,
                spanMetres: Int = PlacePhoto.defaultMatchSpan, now: Date = Date()) -> Lookup {
        let rows = load().rows
        if let checked = rows[Self.key(name: name, latitude: latitude, longitude: longitude)] {
            let age = now.timeIntervalSince(checked.at)
            if let id = checked.id {
                // Photo names expire; the id doesn't. An old name is dropped, not trusted.
                return .found(id, photoName: age < Self.unverifiedLifetime ? checked.photo : nil)
            }
            // The card looked and Google has no such place here: don't guess one.
            if age < Self.negativeLifetime { return .none }
        }
        guard let entry = rows[Self.key(name: name, latitude: latitude, longitude: longitude, spanMetres: spanMetres)] else {
            return .unknown
        }
        let age = now.timeIntervalSince(entry.at)
        if let id = entry.id {
            if age >= Self.unverifiedLifetime { return .unknown }
            return .found(id, photoName: entry.photo)
        }
        return age < Self.negativeLifetime ? .none : .unknown
    }

    /// `photoName`: the place's first photo when known (the place card's match), so the copy the
    /// card bought straight from Google serves the row too. `verified`: the card checked the
    /// match (or, with a nil id, found none); a lookup guess passes false and is scoped to its box.
    func remember(_ id: String?, photoName: String? = nil, name: String, latitude: Double, longitude: Double,
                  verified: Bool = true, spanMetres: Int = PlacePhoto.defaultMatchSpan, now: Date = Date()) {
        _ = load()
        // A checked answer has its own key, so a late guess or miss can never overwrite it.
        let key = verified
            ? Self.key(name: name, latitude: latitude, longitude: longitude)
            : Self.key(name: name, latitude: latitude, longitude: longitude, spanMetres: spanMetres)
        stored?.rows[key] = Entry(id: id, photo: photoName, at: now, verified: id == nil ? nil : verified)
        if let count = stored?.rows.count, count > Self.capacity {
            // Down to 90% in one pass, so a full store doesn't sort on every insert.
            let drop = count - Self.capacity * 9 / 10
            for (key, _) in (stored?.rows ?? [:]).sorted(by: { $0.value.at < $1.value.at }).prefix(drop) { stored?.rows[key] = nil }
        }
        scheduleWrite()
    }

    func hasNoPhoto(_ placeID: String, now: Date = Date()) -> Bool {
        guard let at = load().noPhoto[placeID] else { return false }
        return now.timeIntervalSince(at) < Self.negativeLifetime
    }

    func markNoPhoto(_ placeID: String, now: Date = Date()) {
        _ = load()
        stored?.noPhoto[placeID] = now
        if let count = stored?.noPhoto.count, count > Self.capacity {
            let drop = count - Self.capacity * 9 / 10
            for (key, _) in (stored?.noPhoto ?? [:]).sorted(by: { $0.value < $1.value }).prefix(drop) { stored?.noPhoto[key] = nil }
        }
        scheduleWrite()
    }

    /// Writes now (tests, and the batched write itself). Never over a file that couldn't be read
    /// (a launch before first unlock): that would replace everything with this session's rows.
    func flush() {
        writeScheduled = false
        guard !unreadable, let fileURL, let stored, let data = try? JSONEncoder().encode(stored) else { return }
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

    /// True when the file exists but couldn't be read (protected before first unlock, or
    /// damaged): this session keeps its rows in memory and leaves the file alone.
    private var unreadable = false

    @discardableResult
    private func load() -> Stored {
        if let stored { return stored }
        var loaded = Stored()
        if let fileURL, FileManager.default.fileExists(atPath: fileURL.path) {
            if let data = try? Data(contentsOf: fileURL), let decoded = try? JSONDecoder().decode(Stored.self, from: data) {
                loaded = decoded
            } else {
                unreadable = true
            }
        }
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
