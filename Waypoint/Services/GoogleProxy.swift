import CoreLocation
import Foundation
import OSLog
import Synchronization

/// Every Google Maps Platform call goes through Kova's Supabase edge function
/// (`{SUPABASE_URL}/functions/v1/google/<route>`, owned by kova-web, see its
/// `docs/google-proxy.md`). The Google key lives only on the server: the app never holds one,
/// so it can't be pulled out of the binary and spent from somewhere else.
///
/// Each request carries the contract's headers:
/// - `apikey: <anon key>`
/// - `Authorization: Bearer <user JWT when signed in, else the anon key>`
/// - `x-kova-install: <install id>` (left out while Share Install Count is off) and `x-kova-platform: ios`
///
/// The server keeps per-user, per-install and per-IP budgets (a smaller one when signed out)
/// and allowlists the field masks, so a client can't ask for fields Kova doesn't pay for.
/// `GoogleCallGate` still runs first on this side, as a soft per-device guard.
///
/// Route shapes live here (the field masks stay with the service that reads the reply), so
/// matching a change in the server's contract touches this file. See `docs/google-proxy-ios.md`.
struct GoogleProxy: Sendable {
    /// `{SUPABASE_URL}/functions/v1/google`, no trailing slash.
    let baseURL: URL
    let anonKey: String
    /// The signed-in user's access token, or nil signed out.
    let accessToken: @Sendable () async -> String?
    /// This install's id, or nil to send none: Share Install Count off (`InstallIdentity.proxyID`).
    let installID: @Sendable () -> String?
    /// The signed-in session's token and user id together (`SupabaseBackend.caller`). Without
    /// one, the id is read from the token's `sub` (tests).
    var session: (@Sendable () async -> Caller?)? = nil

    /// Who a call goes as: the token it carries and the account that token is for.
    struct Caller: Sendable, Equatable {
        let token: String
        let userID: String
    }

    /// The caller for the next request, nil signed out.
    func caller() async -> Caller? {
        if let session { return await session() }
        return await accessToken().map { Caller(token: $0, userID: Self.caller(of: $0)) }
    }

    static let platform = "ios"

    /// The app's proxy, or nil when `SUPABASE_URL`/`SUPABASE_ANON_KEY` aren't set (Google
    /// features then stay off, and every caller falls back to MapKit/Apple routing).
    static let shared: GoogleProxy? = {
        guard let project = SupabaseBackend.configuredProjectURL,
              let anon = SupabaseBackend.configuredAnonKey else { return nil }
        return GoogleProxy(
            baseURL: functionURL(project: project),
            anonKey: anon,
            accessToken: { await SupabaseBackend.shared.accessToken() },
            installID: { InstallIdentity.proxyID(in: .standard) },
            session: { await SupabaseBackend.shared.caller() }
        )
    }()

    static func functionURL(project: URL) -> URL {
        project.appending(path: "functions/v1/google")
    }

    // MARK: - Routes

    /// The mobile routes of the contract. Bodies are the subset of Google's request bodies the
    /// function accepts (it rebuilds the Google request and refuses unknown fields), and the
    /// field mask travels in the body; every field must be on the route's server allowlist.
    enum Route: Sendable {
        /// `POST /places/textsearch`. With `fieldMask: "places.id"` it's the free id-only search.
        case textSearch(query: String, bias: CLLocationCoordinate2D, radius: Double, fieldMask: String)
        /// `POST /places/details`. `languageCode`: the language names come back in (BCP-47),
        /// nil for Google's default.
        case placeDetails(id: String, fieldMask: String, languageCode: String? = nil)
        /// `POST /places/nearbysearch`, ranked by popularity.
        case nearby(types: [String], center: CLLocationCoordinate2D, radius: Double, maxResults: Int,
                    primaryTypesOnly: Bool, fieldMask: String)
        /// `POST /routes`.
        case routes(Directions)

        var api: GoogleCallGate.API {
            switch self {
            case .routes: .routes
            case .textSearch, .placeDetails, .nearby: .places
            }
        }
    }

    /// A Routes API request (`POST /routes`).
    struct Directions: Sendable {
        enum Mode: String, Sendable { case transit = "TRANSIT", bicycle = "BICYCLE" }
        var mode: Mode
        var origin: CLLocationCoordinate2D
        var destination: CLLocationCoordinate2D
        var stops: [CLLocationCoordinate2D] = []
        var fieldMask: String
        var alternatives: Bool
        var highQualityPolyline = false
        /// Only one is sent (arrival wins); `arrival` only for transit.
        var departure: Date?
        var arrival: Date?
    }

    /// A photo's address on the proxy. Deliberately a plain URL with no credentials: it is
    /// passed around and used as a cache key; the headers go on at fetch time
    /// (`GooglePhotoLoader`, through `authorize(_:)`). The proxy answers with a redirect to
    /// Google's short-lived image URL.
    func photoURL(photoName: String, maxWidth: Int) -> URL? {
        guard Self.isPhotoName(photoName) else { return nil }
        var components = URLComponents(url: baseURL.appending(path: "places/photo"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "name", value: photoName),
            URLQueryItem(name: Self.photoWidthParameter, value: String(maxWidth)),
        ]
        return components?.url
    }

    static let photoWidthParameter = "maxWidth"

    /// The most intermediate waypoints a Routes request may carry.
    static let maxIntermediates = 10

    /// `places/<id>/photos/<ref>`: anything else is refused here rather than sent on.
    static func isPhotoName(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "places", parts[2] == "photos",
              (1...300).contains(parts[1].count), (1...2000).contains(parts[3].count) else { return false }
        return [parts[1], parts[3]].allSatisfy { $0.unicodeScalars.allSatisfy(asciiToken.contains) }
    }

    /// The request for a route, with the contract's headers.
    func request(for route: Route, bearer: String?) throws -> URLRequest {
        var request: URLRequest
        switch route {
        case .textSearch(let query, let bias, let radius, let fieldMask):
            request = try post("places/textsearch", [
                "textQuery": query,
                "fieldMask": fieldMask,
                "locationBias": Self.circle(bias, radius: radius),
            ])
        case .placeDetails(let id, let fieldMask, let languageCode):
            guard Self.isPlaceID(id) else { throw URLError(.badURL) }
            var body: [String: Any] = ["placeId": id, "fieldMask": fieldMask]
            if let languageCode = languageCode.flatMap(Self.languageTag) { body["languageCode"] = languageCode }
            request = try post("places/details", body)
        case .nearby(let types, let center, let radius, let maxResults, let primaryTypesOnly, let fieldMask):
            request = try post("places/nearbysearch", [
                (primaryTypesOnly ? "includedPrimaryTypes" : "includedTypes"): types,
                "fieldMask": fieldMask,
                "maxResultCount": max(1, min(20, maxResults)),
                "rankPreference": "POPULARITY",
                "locationRestriction": Self.circle(center, radius: radius),
            ])
        case .routes(let d):
            var body: [String: Any] = [
                "origin": Self.waypoint(d.origin),
                "destination": Self.waypoint(d.destination),
                "travelMode": d.mode.rawValue,
                "fieldMask": d.fieldMask,
                "computeAlternativeRoutes": d.alternatives,
            ]
            // Routes takes at most this many; dropping the extras would route past stops the
            // person asked for, so a longer list is refused (callers check first).
            guard d.stops.count <= Self.maxIntermediates else { throw GoogleProxyError.tooManyStops(Self.maxIntermediates) }
            if !d.stops.isEmpty { body["intermediates"] = d.stops.map(Self.waypoint) }
            if d.highQualityPolyline { body["polylineQuality"] = "HIGH_QUALITY" }
            if let arrival = d.arrival, d.mode == .transit {
                body["arrivalTime"] = Formatters.iso8601.string(from: arrival)
            } else if let departure = d.departure {
                body["departureTime"] = Formatters.iso8601.string(from: departure)
            }
            request = try post("routes", body)
        }
        authorize(&request, bearer: bearer)
        return request
    }

    /// The contract's headers. `bearer` nil sends the anon key (signed out).
    func authorize(_ request: inout URLRequest, bearer: String?) {
        request.setValue(anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(bearer ?? anonKey)", forHTTPHeaderField: "Authorization")
        // Share Install Count off: no install header at all. The proxy budgets the call by network.
        request.setValue(installID(), forHTTPHeaderField: "x-kova-install")
        request.setValue(Self.platform, forHTTPHeaderField: "x-kova-platform")
    }

    /// Whether a URL is this proxy's photo endpoint, exactly: the proxy's own https origin
    /// (scheme, host and port), no credentials or fragment, the path `<function>/places/photo`
    /// and nothing else, and only the `name` and `maxWidth` the app sends. Photo URLs come out
    /// of a cache, so this is checked before credentials go on a request for one.
    func owns(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              Self.sameOrigin(url, baseURL), c.user == nil, c.password == nil, c.fragment == nil,
              c.percentEncodedPath == baseURL.appending(path: "places/photo").path(percentEncoded: true),
              let items = c.queryItems, items.count == 2,
              let name = items.first(where: { $0.name == "name" })?.value, Self.isPhotoName(name),
              let width = items.first(where: { $0.name == Self.photoWidthParameter })?.value,
              let pixels = Int(width), (1...4800).contains(pixels)
        else { return false }
        return true
    }

    /// Same scheme (https), host and port (an absent port is the scheme's default).
    static func sameOrigin(_ a: URL, _ b: URL) -> Bool {
        guard a.scheme?.lowercased() == "https", b.scheme?.lowercased() == "https",
              let hostA = a.host()?.lowercased(), let hostB = b.host()?.lowercased(), hostA == hostB else { return false }
        return (a.port ?? 443) == (b.port ?? 443)
    }

    /// Whether a reply came from this proxy (not from where it redirected to).
    func isProxyResponse(_ http: HTTPURLResponse) -> Bool {
        http.url.map { Self.sameOrigin($0, baseURL) } ?? false
    }

    private func post(_ path: String, _ body: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: baseURL.appending(path: path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    private static func point(_ c: CLLocationCoordinate2D) -> [String: Double] {
        ["latitude": c.latitude, "longitude": c.longitude]
    }

    private static func waypoint(_ c: CLLocationCoordinate2D) -> [String: Any] {
        ["location": ["latLng": point(c)]]
    }

    /// The contract's `Circle`; the radius is kept within its 0 < r ≤ 50 km.
    private static func circle(_ c: CLLocationCoordinate2D, radius: Double) -> [String: Any] {
        ["circle": ["center": point(c), "radius": max(1, min(50_000, radius))]]
    }

    /// A BCP-47 tag the server takes (its `languageTag`): language, then script, region and
    /// variants, with extensions (`-u-…`) dropped. Nil when it isn't one, so nothing the server
    /// would refuse is sent.
    static func languageTag(_ raw: String) -> String? {
        let parts = raw.replacingOccurrences(of: "_", with: "-").split(separator: "-", omittingEmptySubsequences: false)
        guard let first = parts.first, (2...3).contains(first.count), first.allSatisfy({ $0.isASCII && $0.isLetter }) else { return nil }
        var kept = [String(first)]
        for part in parts.dropFirst() {
            if part.count == 1 { break }
            guard (2...8).contains(part.count), part.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
            kept.append(String(part))
        }
        let tag = kept.joined(separator: "-")
        return tag.count <= 35 ? tag : nil
    }

    /// The server's rule (`[A-Za-z0-9_-]{10,300}`): anything else is refused here, not sent.
    static func isPlaceID(_ id: String) -> Bool {
        (10...300).contains(id.count) && id.unicodeScalars.allSatisfy(asciiToken.contains)
    }

    private static let asciiToken = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")

    // MARK: - Sending

    /// `POST /gemini` (Ask Kova): one question, only ever signed in. Never retried signed out,
    /// never followed across a redirect, and refused without a request while the route is known
    /// to be missing. A refusal from Kova's server gives the device budget back: Google wasn't
    /// paid for it.
    func gemini(question: String, instruction: String, gated: Bool, session: URLSession) async throws -> Data {
        guard !Self.geminiRouteMissing() else { throw AskFailure.unavailable }
        let started = AccountSession.generation
        guard let caller = await caller(), !caller.token.isEmpty else { throw AskFailure.signIn }
        try Self.stillSameAccount(since: started)
        try Task.checkCancellation()
        var request = try post("gemini", [
            "model": "gemini-3.1-flash-lite",
            "systemInstruction": ["parts": [["text": instruction]]],
            "contents": [["role": "user", "parts": [["text": question]]]],
            "generationConfig": ["temperature": 0, "maxOutputTokens": 80]
        ])
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 35
        authorize(&request, bearer: caller.token)
        var reservation: GoogleCallGate.Reservation?
        if gated {
            do { reservation = try GoogleCallGate.spend(.gemini, user: caller.userID) }
            catch { throw Self.gateRefusal(user: caller.userID) }
        }
        let (data, response) = try await session.data(for: request, delegate: NoRedirect())
        try Task.checkCancellation()
        // Only this proxy's own answer counts; the account check (generation) drops a reply to
        // a request made before a sign-out or switch.
        guard let http = response as? HTTPURLResponse, isProxyResponse(http) else {
            if let reservation { GoogleCallGate.refund(reservation) }
            throw AskFailure.unavailable
        }
        try Self.stillSameAccount(since: started)
        do {
            try Self.check(http, api: .gemini, kind: .gemini, user: caller.userID, body: data)
        } catch {
            if let reservation { GoogleCallGate.refund(reservation) }
            switch http.statusCode {
            case 401, 403: throw AskFailure.signIn
            case 429, 503: throw AskFailure.busy
            case 404:
                // No `/gemini` on this deployment: stop asking for an hour.
                Self.markGeminiRouteMissing()
                throw AskFailure.unavailable
            default: throw AskFailure.unavailable
            }
        }
        return data
    }

    /// Why the device gate said no: a pause the server set or today's budget spent read as
    /// "busy"; Google switched off here (tests, Debug or simulator builds, Tower's kill switch)
    /// as "unavailable".
    static func gateRefusal(user: String) -> AskFailure {
        if GoogleCallGate.isPaused(.gemini, user: user) { return .busy }
        let open = GoogleCallGate.environmentAllowsGoogle && RemoteFlags.config.googleSpendOrDefault.enabled
        return open ? .busy : .unavailable
    }

    /// Until when `/gemini` is treated as not deployed (a 404 from the proxy), this launch.
    private static let geminiMissingUntil = Mutex<Date>(.distantPast)
    static let geminiMissingBackoff: TimeInterval = 3600

    static func geminiRouteMissing(now: Date = Date()) -> Bool {
        geminiMissingUntil.withLock { now < $0 }
    }

    static func markGeminiRouteMissing(now: Date = Date()) {
        geminiMissingUntil.withLock { $0 = now.addingTimeInterval(geminiMissingBackoff) }
    }

    /// Forgets a missing route (tests).
    static func resetGeminiRoute() {
        geminiMissingUntil.withLock { $0 = .distantPast }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    /// Sends a route through the gate and the proxy, and returns the body of a 2xx reply.
    ///
    /// Degrades rather than fails loudly: a 401 with a user token is retried once signed out
    /// (an expired session shouldn't take Google features away), and a 401/429/503 that
    /// remains pauses that API for the server's `Retry-After` (see `GoogleCallGate`) and
    /// throws `.disabled`, which every caller already treats as "use the free fallback".
    func send(_ route: Route, kind: GoogleCallGate.Kind, gated: Bool = true, session: URLSession = .shared) async throws -> Data {
        let started = AccountSession.generation
        let caller = await caller()
        var user = caller?.userID
        if gated { try GoogleCallGate.spend(kind, user: user) }
        var (data, http) = try await perform(try request(for: route, bearer: caller?.token), session: session)
        if http.statusCode == 401, user != nil {
            // The session lapsed: try again signed out, unless the signed-out allowance is
            // itself paused.
            try Self.mayRetrySignedOut(kind)
            (data, http) = try await perform(try request(for: route, bearer: nil), session: session)
            user = nil
        }
        try Self.check(http, api: route.api, kind: kind, user: user, body: data)
        try Self.stillSameAccount(since: started)
        return data
    }

    /// A reply to a request made before the account changed is dropped, so nothing caches the
    /// previous person's place cards, lists, routes or photos for the next one
    /// (`CacheMaintenance.clearPlaceData` runs at the change). Callers treat it like any
    /// failure: the free fallback, nothing stored.
    static func stillSameAccount(since generation: Int) throws {
        guard AccountSession.generation == generation else { throw CancellationError() }
    }

    // MARK: - MTA Bus Time

    /// `POST /mta/bus-arrivals`: live arrivals for one route at one stop, from MTA Bus Time
    /// through the proxy, which holds the MTA key (the app has none). Not a Google call: no
    /// budget is spent and no Google pause is set; anything but a 200 is just "no live times".
    func busArrivalsRequest(line: String, stopID: String, bearer: String?) throws -> URLRequest {
        var request = try post("mta/bus-arrivals", ["line": line, "stopId": stopID, "maxVisits": 4])
        authorize(&request, bearer: bearer)
        return request
    }

    func busArrivals(line: String, stopID: String, session: URLSession = .shared) async throws -> Data {
        let (data, http) = try await perform(try busArrivalsRequest(line: line, stopID: stopID, bearer: await caller()?.token),
                                             session: session)
        guard http.statusCode == 200, isProxyResponse(http) else { throw GooglePlacesError.requestFailed(http.statusCode) }
        return data
    }

    /// Throws `.disabled` when a signed-out retry would go against a pause the proxy set.
    static func mayRetrySignedOut(_ kind: GoogleCallGate.Kind) throws {
        if GoogleCallGate.isPaused(kind, user: nil) { throw GooglePlacesError.disabled }
    }

    /// Who a token is for, as the proxy budgets it: its `sub` (the account id). A token that
    /// can't be read still counts as signed in, under one shared name.
    static func caller(of token: String) -> String {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return "unknown" }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = claims["sub"] as? String, !sub.isEmpty else { return "unknown" }
        return sub.lowercased()
    }

    /// Fetches a proxy URL (a photo) with the contract's headers. Same degradation as `send`.
    func fetch(_ url: URL, session: URLSession = .shared) async throws -> Data {
        guard owns(url) else { throw URLError(.badURL) }
        let started = AccountSession.generation
        return try await fetch(url, caller: await caller(), since: started, session: session)
    }

    func fetch(_ url: URL, caller: Caller?, since started: Int, session: URLSession) async throws -> Data {
        guard owns(url) else { throw URLError(.badURL) }
        try Self.stillSameAccount(since: started)
        var user = caller?.userID
        var request = URLRequest(url: url)
        authorize(&request, bearer: caller?.token)
        var (data, http) = try await perform(request, session: session)
        try Self.stillSameAccount(since: started)
        if http.statusCode == 401, user != nil, isProxyResponse(http) {
            try Self.mayRetrySignedOut(.photo)
            authorize(&request, bearer: nil)
            (data, http) = try await perform(request, session: session)
            user = nil
            try Self.stillSameAccount(since: started)
        }
        // The image itself comes from wherever the proxy redirected (Google's image host): a
        // refusal there says nothing about Kova's budgets, so it fails this photo only.
        guard isProxyResponse(http) else {
            guard (200..<300).contains(http.statusCode) else { throw GooglePlacesError.requestFailed(http.statusCode) }
            try Self.stillSameAccount(since: started)
            return data
        }
        try Self.check(http, api: .places, kind: .photo, user: user, body: data)
        try Self.stillSameAccount(since: started)
        return data
    }

    private func perform(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request, delegate: RedirectCredentialStripper.shared)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    /// Maps the proxy's refusals onto the app's degradation path.
    /// `kind` and `user` describe the call that got this answer (`user` nil: signed out), so a
    /// refusal of the anonymous budgets pauses only signed-out calls (and `anonx` only that kind
    /// of call), and a refusal of one account's budget only that account.
    static func check(_ http: HTTPURLResponse, api: GoogleCallGate.API, kind: GoogleCallGate.Kind? = nil,
                      user: String? = nil, body: Data) throws {
        let status = http.statusCode
        if (200..<300).contains(status) { return }
        let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        switch status {
        case 401:
            // Not accepted even signed out: a stale anon key in this build, or the server
            // refusing this install. Back off rather than ask on every card.
            GoogleCallGate.pause(api, scope: user.map { .user($0) } ?? .everyone, for: 10 * 60, reason: "401")
            throw GooglePlacesError.disabled
        case 429:
            GoogleCallGate.reportQuotaExceeded(api, kind: kind, limit: limitName(in: body), user: user, retryAfter: retryAfter)
            throw GooglePlacesError.disabled
        case 503:
            GoogleCallGate.pause(api, for: retryAfter ?? 60, reason: "503")
            throw GooglePlacesError.disabled
        default:
            let detail = String(data: body.prefix(300), encoding: .utf8) ?? ""
            Logger.places.error("Google proxy \(api.rawValue, privacy: .public) failed (\(status, privacy: .public)): \(detail, privacy: .private)")
            throw GooglePlacesError.requestFailed(status)
        }
    }
}

enum GoogleProxyError: Error, Equatable {
    /// More stops than a Routes request takes.
    case tooManyStops(Int)
}

extension GoogleProxy {
    /// The `limit` a 429's body names (`global`, `anon`, `anonx`, `ip`, `user`, `install`), if any.
    static func limitName(in body: Data) -> String? {
        guard body.count <= 4096,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return object["limit"] as? String
    }
}

/// Keeps Kova's credentials on Kova's host. A photo request is answered with a redirect to
/// Google's image host, and URLSession carries the original headers across a redirect; the
/// user's access token and the anon key have no business reaching another host.
final class RedirectCredentialStripper: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = RedirectCredentialStripper()
    static let strippedHeaders = ["Authorization", "apikey", "x-kova-install", "x-kova-platform"]

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        Self.redirect(request, from: task.originalRequest?.url)
    }

    /// The redirected request, without credentials unless it stays on the original origin
    /// (scheme, host and port: the same host on another port is another server), and refused
    /// outright when it would drop to plain http.
    static func redirect(_ request: URLRequest, from original: URL?) -> URLRequest? {
        guard let target = request.url, target.scheme?.lowercased() == "https" else { return nil }
        if let original, GoogleProxy.sameOrigin(target, original) { return request }
        var stripped = request
        for header in strippedHeaders { stripped.setValue(nil, forHTTPHeaderField: header) }
        return stripped
    }
}

/// A random id for this install, kept across launches. Tower counts installs per version with
/// it, and the Google proxy budgets per install with it. Not tied to the person or the device.
enum InstallIdentity {
    static let key = "remoteConfig.installID"

    static var id: UUID { id(in: .standard) }

    /// The id the Google proxy sends, lower-cased. Nil while Settings → Privacy & Data → Share
    /// Install Count is off, and then no id is made for it either.
    static func proxyID(in defaults: UserDefaults) -> String? {
        guard Preferences.sharesUsageCount(defaults) else { return nil }
        return id(in: defaults).uuidString.lowercased()
    }

    static func id(in defaults: UserDefaults) -> UUID {
        lock.lock()
        defer { lock.unlock() }
        if let s = defaults.string(forKey: key), let id = UUID(uuidString: s) { return id }
        let id = UUID()
        defaults.set(id.uuidString, forKey: key)
        return id
    }

    private static let lock = NSLock()
}
