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
/// 2. Google through `GoogleProxy`, on the day's photo budget: straight to Google with the
///    build's restricted key when `KOVA_SERVICE_ROUTE` is direct (the current default), or
///    through Kova's proxy, which holds the key, when it is `proxy`.
/// 3. Only on the proxy route, with Tower's `google.photo_endpoint` on (off by default: not
///    deployed, and Google's terms allow no shared photo cache today): the shared endpoint
///    `GET <supabase>/functions/v1/google/places/photo-cached?place=<id>&w=<400|800>` first
///    (contract: kova-web docs/photo-cache.md), each answer counted against the budget, with
///    the proxy's plain photo route as the fallback when it fails (`photo_direct_fallback`, 60 a day).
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
        /// Spends one call of `kind` as `user` (nil signed out).
        var spend: @Sendable (GoogleCallGate.Kind, String?) throws -> GoogleCallGate.Reservation
        var refund: @Sendable (GoogleCallGate.Reservation) -> Void
        /// Maps a refusal from Kova's proxy onto the gate's pauses (`GoogleProxy.check`): throws
        /// `.disabled` for one that pauses (401, 429, 503), `.requestFailed` for the rest.
        var check: @Sendable (HTTPURLResponse, GoogleCallGate.Kind, String?, Data) throws -> Void
        var config: @Sendable () -> RemoteConfig.GoogleSpend
        /// The Google transport (direct or Kova's proxy), or nil when the build has neither (no
        /// Google calls at all then).
        var proxy: GoogleProxy?
        /// Who calls go as: the signed-in session's token and account, nil signed out.
        var caller: @Sendable () async -> GoogleProxy.Caller?
        var cachedImage: @Sendable (URL) async -> UIImage?
        var generation: @Sendable () async -> Int
        /// Stores a fetched photo: bytes, decoded image, cache key, the cache generation when it was
        /// asked for, how long the source said it may be kept (nil: the cache's own lifetime), and
        /// the account generation it was asked for under.
        var store: @Sendable (Data, UIImage, URL, Int, TimeInterval?, Int) async -> UIImage
        var ids: PlaceIDStore
        /// A place the card already matched (id, first photo name), by name and position.
        var cardMatch: @Sendable (String, CLLocationCoordinate2D) async -> (id: String, photoName: String?)?
        var now: @Sendable () -> Date = { Date() }
        /// The account generation now (`AccountSession.generation`): an answer that comes back
        /// after a change is neither stored nor shown.
        var account: @Sendable () -> Int = { AccountSession.generation }

        static let live = Dependencies(
            // Credentials never follow the proxy's redirect to Google's image host.
            send: { try await PlacePhotoLoader.session.data(for: $0, delegate: RedirectCredentialStripper.shared) },
            spend: { try GoogleCallGate.spend($0, user: $1) },
            refund: { GoogleCallGate.refund($0) },
            check: { try GoogleProxy.check($0, api: .places, kind: $1, user: $2, body: $3) },
            config: { RemoteFlags.config.googleSpendOrDefault },
            proxy: GoogleProxy.shared,
            caller: { await GoogleProxy.shared?.caller() },
            cachedImage: { await PhotoCache.shared.image(for: $0) },
            generation: { await PhotoCache.shared.generation },
            store: { await PhotoCache.shared.store($0, image: $1, for: $2, startedAt: $3, maxAge: $4, account: $5) },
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
             .internationalRoamingOff, .dataNotAllowed, .callIsActive, .appTransportSecurityRequiresSecureConnection,
             // TLS refused at the handshake: the request itself never went out.
             .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
             .clientCertificateRequired:
            return true
        default:
            return false
        }
    }

    /// The longest the endpoint's "no photo" is believed.
    static let endpointNoPhotoLifetime: TimeInterval = 86_400

    /// Endpoint failures in a row before it is left alone for `endpointRest`.
    static let endpointFailureLimit = 3
    static let endpointRest: TimeInterval = 600
    static let requestTimeout: TimeInterval = 15
    /// How long a row or place whose last try failed is left alone, however often it reappears.
    static let failureBackoff: TimeInterval = 300

    private let deps: Dependencies
    /// In-flight work, shared only between callers in the same account session: a load started
    /// before a sign-out or account switch is never handed to a caller after it.
    struct Job<Key: Hashable & Sendable>: Hashable, Sendable {
        var key: Key
        var session: Int
    }
    private var running: [Job<URL>: Task<UIImage?, Never>] = [:]
    private var purchasing: [Job<URL>: Task<Answer<UIImage?>, Never>] = [:]
    private var lookingUp: [Job<String>: Task<Answer<(String, String?)?>, Never>] = [:]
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

    /// Finds an Apple row's Google id ahead of time (the free lookup), buying no photo: what the
    /// rows just below the one on screen get, so their photos come faster once they're seen.
    /// Google's photo policies say not to prefetch photos for places the user hasn't seen.
    func warm(_ url: URL) async {
        let session = deps.account()
        guard let source = PlacePhoto.source(of: url), case .match = source,
              await knownPlace(for: source) == nil, isOpen(session) else { return }
        if let until = failedUntil[url], deps.now() < until { return }
        if case .failed = await sharedLookUp(source, session: session), isOpen(session) { rest(url) }
    }

    /// Whether the account session a job started under (`AccountSession.generation` then) is
    /// still the one open. Checked after every suspension: a job that crossed a sign-out or an
    /// account switch stops there, spending, storing and showing nothing more.
    private func isOpen(_ session: Int) -> Bool { deps.account() == session }

    /// The photo, from the phone, the shared cache or (when allowed) Google. Concurrent callers
    /// for the same URL share one load; a caller that goes away doesn't cancel it once started,
    /// so a row scrolled past still lands in the cache for next time. (`GooglePhotoImage` waits
    /// for a row to stay on screen briefly before calling this, so a fling buys nothing.)
    ///
    /// Bound to the account session it starts in: it is shared only with callers in that same
    /// session, stops at the first step that finds the account changed, and hands nothing to a
    /// caller once it has.
    func load(_ url: URL) async -> UIImage? {
        let session = deps.account()
        let job = Job(key: url, session: session)
        if let task = running[job] {
            let image = await task.value
            return isOpen(session) ? image : nil
        }
        let task = Task { await self.fetch(url, session: session) }
        running[job] = task
        let image = await task.value
        running[job] = nil
        return isOpen(session) ? image : nil
    }

    /// What a Google or endpoint step came back with: an answer, a "no" from the gate (asked
    /// again next time, free), or a failure (rests `failureBackoff` before being asked again).
    enum Answer<Value: Sendable>: Sendable { case value(Value), gated, failed }

    private func fetch(_ url: URL, session: Int) async -> UIImage? {
        guard let source = PlacePhoto.source(of: url) else { return nil }
        #if DEBUG
        if UserDefaults.standard.bool(forKey: "KovaStubPhotos") { return StubPhoto.image(for: source) }
        #endif
        var known = await knownPlace(for: source)
        guard isOpen(session) else { return nil }
        if let (id, name) = known {
            let image = await cachedImage(placeID: id, photoName: name, width: source.width)
            guard isOpen(session) else { return nil }
            if let image { return image }
        }
        if let until = failedUntil[url], deps.now() < until { return nil }
        if known == nil {
            let answer = await sharedLookUp(source, session: session)
            guard isOpen(session) else { return nil }
            switch answer {
            case .value(let found?): known = found
            case .value(nil), .gated: return nil
            case .failed: rest(url); return nil
            }
        }
        guard let (id, knownName) = known else { return nil }
        // One purchase per place and width, however it was reached: a matched search row and a
        // shelf card for the same place share it.
        guard let key = PlacePhoto.cacheURL(placeID: id, width: source.width) else { return nil }
        if let until = failedUntil[key], deps.now() < until { return nil }
        let job = Job(key: key, session: session)
        if let task = purchasing[job] {
            if case .value(let image) = await task.value, isOpen(session) { return image }
            return nil
        }
        let task = Task { await self.purchase(placeID: id, knownName: knownName, width: source.width, session: session) }
        purchasing[job] = task
        let answer = await task.value
        purchasing[job] = nil
        guard isOpen(session) else { return nil }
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
    private func sharedLookUp(_ source: PlacePhoto.Source, session: Int) async -> Answer<(String, String?)?> {
        guard case .match(let name, let lat, let lng, let span, _) = source else { return .value(nil) }
        let job = Job(key: PlaceIDStore.key(name: name, latitude: lat, longitude: lng, spanMetres: span), session: session)
        if let task = lookingUp[job] {
            let answer = await task.value
            return isOpen(session) ? answer : .gated
        }
        let task = Task { await self.lookUp(source, session: session) }
        lookingUp[job] = task
        let answer = await task.value
        lookingUp[job] = nil
        return isOpen(session) ? answer : .gated
    }

    private func purchase(placeID id: String, knownName: String?, width: Int, session: Int) async -> Answer<UIImage?> {
        // Another row may have bought this place's photo while the id was being found.
        let cached = await cachedImage(placeID: id, photoName: knownName, width: width)
        guard isOpen(session) else { return .gated }
        if let cached { return .value(cached) }
        let noPhoto = await deps.ids.hasNoPhoto(id, now: deps.now())
        guard isOpen(session) else { return .gated }
        if noPhoto { return .value(nil) }
        let config = deps.config()
        guard config.enabled else { return .gated }

        // With the endpoint off (the default: it isn't deployed, see docs/google-cost.md), Google
        // directly is the way photos come, on the day's photo budget. With it on, Google directly
        // is only the fallback when it fails, and then also under the small fallback cap.
        var fallback: GoogleCallGate.Reservation?
        // A photo spend the endpoint's failed request kept (a 5xx the server may have paid for):
        // the fallback uses it instead of counting the same photo twice.
        var prepaid: GoogleCallGate.Reservation?
        // The shared endpoint is a Kova server route: a direct build never uses it.
        if config.photoEndpoint, deps.proxy?.isDirect != true {
            let endpointUp = endpointIsUp()
            if !endpointUp, endpointThrottled { return .gated }
            if endpointUp {
                switch await viaEndpoint(placeID: id, width: width, session: session) {
                case .image(let image): return .value(image)
                case .noPhoto(let keepFor):
                    // At most a day: a misconfigured deploy answering 404 can't blank places for a week.
                    await deps.ids.markNoPhoto(id, for: min(keepFor ?? Self.endpointNoPhotoLifetime, Self.endpointNoPhotoLifetime),
                                               now: deps.now(), since: session)
                    return .value(nil)
                case .gated: return .gated
                case .uncertain: return .failed
                case .failed(let kept): prepaid = kept
                }
            }
            guard config.photoDirectFallback, !endpointIsThrottled() else { return .failed }
            // The fallback cap first, before any lookup it would need: with the cap used up, a
            // nameless row costs nothing at all. Handed back on every exit that buys nothing.
            let user = await deps.caller()?.userID
            guard isOpen(session), let slot = try? deps.spend(.photoFallback, user) else { return .gated }
            fallback = slot
        }
        let refundFallback = { [deps] in fallback.map(deps.refund) }
        var photoName = knownName
        var askedDetails = false
        while true {
            if photoName == nil {
                askedDetails = true
                let details = await photoNameViaDetails(placeID: id, session: session)
                // The account changed meanwhile: nothing bought, the slot handed back.
                guard isOpen(session) else { refundFallback(); return .gated }
                switch details {
                case .value(let name?): photoName = name
                case .value(nil):
                    refundFallback()
                    await deps.ids.markNoPhoto(id, now: deps.now(), since: session)
                    return .value(nil)
                case .gated: refundFallback(); return .gated
                case .failed: refundFallback(); return .failed
                }
            }
            guard let name = photoName else { refundFallback(); return .failed }
            // Another row may have met the server's cap while this one was finding its photo.
            if endpointIsThrottled() { refundFallback(); return .gated }
            switch await direct(photoName: name, placeID: id, width: width, prepaid: prepaid, session: session) {
            case .bought(let image): return .value(image)
            case .gated: refundFallback(); return .gated
            case .unanswered: return .failed
            case .refused(let status) where (status == 400 || status == 404) && !askedDetails:
                // Photo names expire; this one did. One fresh name from the free Details call.
                photoName = nil
                prepaid = nil
            case .refused:
                // Google doesn't bill a refused request, so neither cap keeps it.
                refundFallback()
                return .failed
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
    /// The answer is remembered under the account session the job started in (`since:`), so
    /// one that lands after a sign-out or account switch is dropped, never kept for the next
    /// account.
    private func lookUp(_ source: PlacePhoto.Source, session: Int) async -> Answer<(String, String?)?> {
        guard case .match(let name, let lat, let lng, let span, _) = source else { return .value(nil) }
        let stored = await deps.ids.lookup(name: name, latitude: lat, longitude: lng, spanMetres: span, now: deps.now())
        guard isOpen(session) else { return .gated }
        if case .none = stored { return .value(nil) }
        let found = await textSearchID(name: name, latitude: lat, longitude: lng, spanMetres: span, session: session)
        guard isOpen(session) else { return .gated }
        switch found {
        case .value(let id?):
            await deps.ids.remember(id, name: name, latitude: lat, longitude: lng, verified: false, spanMetres: span,
                                    now: deps.now(), since: session)
            return .value((id, nil))
        case .value(nil):
            await deps.ids.remember(nil, name: name, latitude: lat, longitude: lng, verified: false, spanMetres: span,
                                    now: deps.now(), since: session)
            return .value(nil)
        case .gated: return .gated
        case .failed: return .failed
        }
    }

    /// Google's free id-only Text Search around the row, through the proxy (its contract takes a
    /// circle bias, the span's radius). `.value(nil)`: Google answered with nothing there.
    private func textSearchID(name: String, latitude: Double, longitude: Double, spanMetres: Int, session: Int) async -> Answer<String?> {
        // `places.id` only: Google's free "IDs Only" Text Search. Any other field is billed.
        let route = GoogleProxy.Route.textSearch(query: name, bias: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
                                                 radius: Double(spanMetres), fieldMask: "places.id")
        let data: Data
        switch await sendToGoogle(.route(route), kind: .photoLookup, session: session) {
        case .data(let answer, _): data = answer
        case .gated: return .gated
        case .refused, .unanswered: return .failed
        }
        struct Body: Decodable { struct Place: Decodable { let id: String }; let places: [Place]? }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return .failed }
        return .value(body.places?.first.map(\.id).flatMap { PlacePhoto.isSafeID($0) ? $0 : nil })
    }

    /// The first photo's name from a photos-only Place Details call: Google's free "IDs Only"
    /// Details SKU. `.value(nil)`: the place has no photo.
    private func photoNameViaDetails(placeID: String, session: Int) async -> Answer<String?> {
        guard GoogleProxy.isPlaceID(placeID) else { return .failed }
        let data: Data
        switch await sendToGoogle(.route(.placeDetails(id: placeID, fieldMask: "photos")), kind: .photoLookup, session: session) {
        case .data(let answer, _): data = answer
        case .gated: return .gated
        case .refused, .unanswered: return .failed
        }
        struct Body: Decodable { struct Photo: Decodable { let name: String }; let photos: [Photo]? }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return .failed }
        return .value(body.photos?.first?.name)
    }

    /// What one Google request came back with. Returned per call, never kept on the actor: a
    /// concurrent request's answer can't be mistaken for this one's.
    enum GoogleReply: Sendable { case data(Data, GoogleCallGate.Reservation), gated, refused(status: Int), unanswered }

    /// A request to Kova's proxy: one of its routes, or one of its own photo URLs.
    enum ProxyCall: Sendable { case route(GoogleProxy.Route), photo(URL) }

    /// Spends one `kind` (or uses `prepaid`), sends through `GoogleProxy`'s transport (straight to
    /// Google with the restricted key on a direct build, with no Kova account; otherwise through
    /// Kova's proxy as the signed-in account, signed out when there is none, or once more signed
    /// out after a 401 for a lapsed session),
    /// and hands the spend back when the request was refused (nothing billed) or never left the
    /// phone. A timeout or dropped connection keeps it: it may have been billed. The proxy's
    /// refusals pause what its budget covers (`GoogleProxy.check`); a 429 on a lookup also rests
    /// the lookups here briefly. Bound to the job's account session (`session`): nothing is sent
    /// once it has changed (the caller read may be the next account's), and an answer that
    /// arrives after a change is dropped.
    private func sendToGoogle(_ call: ProxyCall, kind: GoogleCallGate.Kind,
                              prepaid: GoogleCallGate.Reservation? = nil, session: Int) async -> GoogleReply {
        if kind == .photoLookup, let until = lookupsPausedUntil, deps.now() < until { return .gated }
        guard let proxy = deps.proxy, isOpen(session) else { return .gated }
        let started = session
        let caller = await deps.caller()
        guard isOpen(session) else { return .gated }
        var user = caller?.userID
        func build(_ bearer: String?) -> URLRequest? {
            switch call {
            case .route(let route):
                guard var request = try? proxy.request(for: route, bearer: bearer) else { return nil }
                request.timeoutInterval = Self.requestTimeout
                request.cachePolicy = .reloadIgnoringLocalCacheData
                request.httpShouldHandleCookies = false
                return request
            case .photo(let url):
                // Credentials go only on the proxy's own photo URLs.
                guard proxy.owns(url) else { return nil }
                var request = Self.request(url)
                proxy.authorize(&request, bearer: bearer)
                return request
            }
        }
        guard let first = build(caller?.token) else { return .gated }
        let reservation: GoogleCallGate.Reservation
        if let prepaid { reservation = prepaid } else {
            guard let spent = try? deps.spend(kind, user) else { return .gated }
            reservation = spent
        }
        let giveBack = { [deps] in if prepaid == nil { deps.refund(reservation) } }
        var data: Data, response: URLResponse
        do {
            (data, response) = try await deps.send(first)
            if let http = response as? HTTPURLResponse, http.statusCode == 401, user != nil, proxy.isProxyResponse(http) {
                // The session lapsed: once more signed out, unless that allowance is paused, or
                // the account changed while the first try was out (the retry would be for a job
                // that no longer belongs to anyone open).
                guard isOpen(session), (try? GoogleProxy.mayRetrySignedOut(kind)) != nil, let retry = build(nil) else {
                    giveBack()
                    return .gated
                }
                (data, response) = try await deps.send(retry)
                user = nil
            }
        } catch {
            // Never sent, or the account changed while it was out (whatever came of it is
            // dropped): handed back.
            if Self.neverSent(error) || !isOpen(session) {
                giveBack()
                return .gated
            }
            return .unanswered
        }
        // Asked for another account: nothing from it is kept or shown, and the spend is handed
        // back (a prepaid one stands for the endpoint's own request, which stays counted).
        guard deps.account() == started else {
            giveBack()
            return .gated
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? 200
        guard (200..<300).contains(status) else {
            // A prepaid spend stands for the endpoint's request, which may have been billed.
            giveBack()
            // Google's image host refusing this photo after the proxy's redirect says nothing about
            // Kova's budgets: this photo fails, nothing is paused.
            guard let http, proxy.isProxyResponse(http) else { return .refused(status: status) }
            if status == 429, kind == .photoLookup {
                lookupsPausedUntil = deps.now().addingTimeInterval(Self.lookupPause)
            }
            do {
                try deps.check(http, kind, user, data)
            } catch GooglePlacesError.disabled {
                return .gated
            } catch {}
            return .refused(status: status)
        }
        return .data(data, reservation)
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
        for candidate in Self.cacheCandidates(placeID: placeID, photoName: photoName, width: width, proxy: deps.proxy) {
            if let image = await deps.cachedImage(candidate) { return image }
        }
        return nil
    }

    /// Where a copy at least this wide may already be: the place's own entries, then the same
    /// photo the place card bought through the proxy (any width at or above).
    static func cacheCandidates(placeID: String, photoName: String?, width: Int, proxy: GoogleProxy?) -> [URL] {
        var urls = PlacePhoto.widths.filter { $0 >= width }.compactMap { PlacePhoto.cacheURL(placeID: placeID, width: $0) }
        if let photoName {
            urls += GooglePlacesService.photoWidths.filter { $0 >= width }.compactMap {
                directURL(photoName: photoName, width: $0, proxy: proxy)
            }
        }
        return urls
    }

    /// The proxy's photo URL: the same address (and cache key) the place card uses.
    static func directURL(photoName: String, width: Int, proxy: GoogleProxy?) -> URL? {
        proxy?.photoURL(photoName: photoName, maxWidth: width)
    }

    /// `.uncertain`: rest this place a while and buy nothing else for it: the request may have
    /// bought the photo upstream (a timeout, an answer that isn't an image), the endpoint refused
    /// this id, or (past the budget) the server had no cached copy.
    /// `.noPhoto`: how long the server said to keep that answer, if it did. `.failed`: the photo
    /// spend it kept (a 5xx the server may have paid for), for the fallback to use.
    enum EndpointResult { case image(UIImage), noPhoto(TimeInterval?), gated, uncertain, failed(GoogleCallGate.Reservation?) }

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
            Logger.googleGate.notice("Photo endpoint unavailable; resting it for \(Int(retryAfter ?? Self.endpointRest), privacy: .public)s")
        }
    }

    private func viaEndpoint(placeID: String, width: Int, session: Int) async -> EndpointResult {
        guard let proxy = deps.proxy else { return .failed(nil) }
        var components = URLComponents(url: Self.endpointURL(proxy: proxy), resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "place", value: placeID), URLQueryItem(name: "w", value: String(width))]
        guard let url = components?.url else { return .failed(nil) }
        let started = session
        let caller = await deps.caller()
        // The caller read may already be the next account's: nothing goes out for this job.
        guard isOpen(session) else { return .gated }
        var request = Self.request(url)
        proxy.authorize(&request, bearer: caller?.token)
        guard let reservation = try? deps.spend(.photo, caller?.userID) else { return .gated }
        let generation = await deps.generation()
        guard isOpen(session) else {
            deps.refund(reservation)
            return .gated
        }
        let data: Data, response: URLResponse
        do {
            (data, response) = try await deps.send(request)
        } catch {
            if Self.neverSent(error) || !isOpen(session) {
                // The phone is offline, not the endpoint down: nothing spent, no rest, and no
                // fallback (it couldn't reach Google either). The next appearance tries again.
                // Or the account changed while it was out: dropped, and handed back.
                deps.refund(reservation)
                return .gated
            }
            endpointFailed()
            // A timeout or dropped connection may have bought the photo upstream.
            return .uncertain
        }
        // Asked for another account: not kept, nothing else is bought for it, and the spend is
        // handed back.
        guard deps.account() == started else {
            deps.refund(reservation)
            return .gated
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
            // The endpoint's "this place has no photos": kept as long as it says, at most a day,
            // no fallback.
            deps.refund(reservation)
            endpointFailures = 0
            return .noPhoto(Self.maxAge(http))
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
            if status < 500 {
                deps.refund(reservation)
                return .failed(nil)
            }
            return .failed(reservation)
        }
        endpointFailures = 0
        // The contract has no hit signal yet; if the server adds `X-Kova-Cache: hit`, a cached
        // answer stops counting against the phone's budget.
        let cacheHit = Self.isServerCacheHit(http)
        if cacheHit { deps.refund(reservation) }
        // The server says how long this copy may be kept (`Cache-Control: max-age`); the phone
        // keeps it no longer than that, nor than its own lifetime.
        guard let key = PlacePhoto.cacheURL(placeID: placeID, width: width) else { return .gated }
        let ready = await deps.store(data, image, key, generation,
                                     Self.maxAge(http), started)
        guard deps.account() == started else {
            if !cacheHit { deps.refund(reservation) }
            return .gated
        }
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

    static func endpointURL(proxy: GoogleProxy) -> URL {
        proxy.baseURL.appending(path: "places/photo-cached")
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

    enum DirectResult { case bought(UIImage), gated, refused(status: Int), unanswered }

    /// The proxy's photo route, on the photo budget (or the endpoint's kept spend, `prepaid`). The
    /// caller holds the fallback slot.
    private func direct(photoName: String, placeID: String, width: Int,
                        prepaid: GoogleCallGate.Reservation?, session: Int) async -> DirectResult {
        guard let url = Self.directURL(photoName: photoName, width: width, proxy: deps.proxy) else { return .gated }
        let started = session
        let generation = await deps.generation()
        guard isOpen(session) else { return .gated }
        switch await sendToGoogle(.photo(url), kind: .photo, prepaid: prepaid, session: session) {
        case .gated: return .gated
        case .refused(let status): return .refused(status: status)
        case .unanswered: return .unanswered
        case .data(let data, let reservation):
            guard let image = UIImage(data: data) else { return .unanswered }
            guard let key = PlacePhoto.cacheURL(placeID: placeID, width: width) else { return .unanswered }
            let ready = await deps.store(data, image, key, generation, nil, started)
            guard deps.account() == started else {
                deps.refund(reservation)
                return .gated
            }
            return .bought(ready)
        }
    }
}

/// Google place ids found for rows Apple answered, by name and position (~11 m), plus places
/// known to have no photo. Place ids are the one Places field Google lets apps store
/// indefinitely. An id the place card matched (and checked by name and distance) is kept for
/// good; one from the photo lookup alone (`verified: false`) is asked again after 30 days, so a
/// wrong guess doesn't stick. "Nothing there" and "no photo" answers last a week.
///
/// Keys are hashed (no names or positions on disk), the file is protected until first unlock,
/// and writes are batched a couple of seconds apart. The rows belong to the account open when
/// they were found: an account change drops them (`CacheMaintenance.clearPlaceData` deletes the
/// file), and an answer that arrives after the change is not kept.
actor PlaceIDStore {
    static let shared = PlaceIDStore(fileName: "waypoint-place-ids.json")

    enum Lookup: Equatable { case found(String, photoName: String?), none, unknown }

    static let negativeLifetime: TimeInterval = 7 * 86_400
    static let unverifiedLifetime: TimeInterval = 30 * 86_400
    static let capacity = 5_000
    static let writeDelay: Duration = .seconds(2)

    private struct Entry: Codable {
        var id: String?
        /// The place's first photo name, this session only: Google's terms let apps keep place
        /// ids, not photo names, so it is never written to disk (and names expire anyway).
        var photo: String?
        var at: Date
        var verified: Bool? = nil

        enum CodingKeys: String, CodingKey { case id, at, verified }
    }

    private struct Stored: Codable {
        var rows: [String: Entry] = [:]
        /// Place id → until when it is known to have no photo.
        var noPhoto: [String: Date] = [:]
    }

    private let fileURL: URL?
    private var stored: Stored?
    private var writeScheduled = false
    /// `AccountSession.generation` the rows in memory belong to.
    private var account = AccountSession.generation

    /// After an account change nothing read for the previous account stays in memory, and the
    /// file (deleted by the change) is not read back.
    private func followAccount() {
        let current = AccountSession.generation
        guard current != account else { return }
        account = current
        stored = Stored()
        unreadable = false
    }

    /// Every row and "no photo" answer, in memory and on disk. False if the file stayed.
    func removeAll() -> Bool {
        followAccount()
        stored = Stored()
        unreadable = false
        guard let fileURL else { return true }
        return CacheMaintenance.remove(fileURL)
    }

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
        followAccount()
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
    /// `since`: the account generation the answer was found under; dropped once it changed.
    func remember(_ id: String?, photoName: String? = nil, name: String, latitude: Double, longitude: Double,
                  verified: Bool = true, spanMetres: Int = PlacePhoto.defaultMatchSpan, now: Date = Date(),
                  since generation: Int = AccountSession.generation) {
        followAccount()
        guard generation == account else { return }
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
        followAccount()
        guard let until = load().noPhoto[placeID] else { return false }
        return now < until
    }

    /// `duration`: how long the answer may be kept (the endpoint's `max-age`), a week by default.
    func markNoPhoto(_ placeID: String, for duration: TimeInterval = negativeLifetime, now: Date = Date(),
                     since generation: Int = AccountSession.generation) {
        followAccount()
        guard generation == account else { return }
        _ = load()
        stored?.noPhoto[placeID] = now.addingTimeInterval(min(duration, Self.negativeLifetime))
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
