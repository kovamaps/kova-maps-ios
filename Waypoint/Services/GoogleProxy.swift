import CoreLocation
import Foundation
import OSLog
import Synchronization

/// Every Google Maps Platform and MTA Bus Time call goes out through here, by one of two
/// transports (`Transport`, chosen by `KOVA_SERVICE_ROUTE` in `Secrets.xcconfig`):
///
/// - `.direct`: straight to Google (`places.googleapis.com`, `routes.googleapis.com`) and MTA
///   Bus Time with keys in the app, as builds up to 87 did. The Google key is restricted in Cloud
///   Console to this app's bundle IDs (sent as `X-Ios-Bundle-Identifier`) and to Places + Routes.
///   No Kova credential ever goes to Google or MTA.
/// - `.kova`: through Kova's Supabase edge function (`{SUPABASE_URL}/functions/v1/google/<route>`,
///   owned by kova-web, see its `docs/google-proxy.md`), which holds the keys server-side. The
///   app holds none, so they can't be pulled out of the binary. The rest of this comment is
///   about this transport.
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
    /// Where requests go: Kova's proxy (the default) or Google and MTA directly.
    var transport: Transport = .kova

    /// How requests reach Google and MTA. See the type's comment.
    enum Transport: Sendable, Equatable {
        case kova
        case direct(DirectKeys)
    }

    /// The keys a direct build carries, and the bundle id Google's iOS restriction checks.
    struct DirectKeys: Sendable, Equatable {
        let google: String
        /// MTA Bus Time. Nil: no live bus times (rides keep their scheduled times).
        let mta: String?
        let bundleID: String
    }

    var directKeys: DirectKeys? {
        if case .direct(let keys) = transport { return keys }
        return nil
    }

    var isDirect: Bool { directKeys != nil }

    /// Who a call goes as: the token it carries and the account that token is for.
    struct Caller: Sendable, Equatable {
        let token: String
        let userID: String
    }

    /// The caller for the next request, nil signed out.
    func caller() async -> Caller? {
        // Direct calls go to Google and MTA, never as a Kova account: no token is read or sent.
        if isDirect { return nil }
        if let session { return await session() }
        return await accessToken().map { Caller(token: $0, userID: Self.caller(of: $0)) }
    }

    static let platform = "ios"

    /// The app's transport, or nil when neither is configured (Google features then stay off,
    /// and every caller falls back to MapKit/Apple routing).
    static let shared: GoogleProxy? = {
        let info = Bundle.main.infoDictionary ?? [:]
        let kova: () -> GoogleProxy? = {
            guard let project = SupabaseBackend.configuredProjectURL,
                  let anon = SupabaseBackend.configuredAnonKey else { return nil }
            return GoogleProxy(
                baseURL: functionURL(project: project),
                anonKey: anon,
                accessToken: { await SupabaseBackend.shared.accessToken() },
                installID: { InstallIdentity.proxyID(in: .standard) },
                session: { await SupabaseBackend.shared.caller() }
            )
        }
        switch route(info: info) {
        case .direct(let keys): return direct(keys)
        case .kova: return kova()
        }
    }()

    static let routeSetting = "KOVA_SERVICE_ROUTE"
    static let knownRoutes: Set<String> = ["direct", "proxy"]
    static let googleKeySetting = "GOOGLE_PLACES_API_KEY"
    static let mtaKeySetting = "MTA_BUS_TIME_API_KEY"

    /// `KOVA_SERVICE_ROUTE`: `proxy` sends everything through Kova's server; `direct` (or blank,
    /// when a Google key is set) calls Google and MTA with the build's own keys. `direct` without
    /// a Google key falls back to the proxy rather than turning Google features off, and logs an
    /// error; a Release build can't get there (`Scripts/check-release-secrets.sh` refuses it, and
    /// any route other than direct, proxy or blank). An unknown value is read as blank and logged
    /// as a fault.
    static func route(info: [String: Any], bundleID: String? = Bundle.main.bundleIdentifier) -> Transport {
        func value(_ key: String) -> String? {
            guard let raw = (info[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty, !raw.hasPrefix("$("), !raw.hasPrefix("YOUR_") else { return nil }
            return raw
        }
        let setting = value(routeSetting)?.lowercased()
        if let setting, !knownRoutes.contains(setting) {
            Logger.places.fault("\(routeSetting, privacy: .public) = \(setting, privacy: .public) is not direct or proxy; read as blank")
        }
        if setting == "proxy" { return .kova }
        guard let google = value(googleKeySetting), let bundleID, !bundleID.isEmpty else {
            if setting == "direct" {
                Logger.places.error("\(routeSetting, privacy: .public) = direct without \(googleKeySetting, privacy: .public) or a bundle id: using Kova's proxy")
            }
            return .kova
        }
        return .direct(DirectKeys(google: google, mta: value(mtaKeySetting), bundleID: bundleID))
    }

    static let placesBase = URL(string: "https://places.googleapis.com/v1")!
    static let routesURL = URL(string: "https://routes.googleapis.com/directions/v2:computeRoutes")!
    static let busTimeURL = URL(string: "https://bustime.mta.info/api/siri/stop-monitoring.json")!

    /// A transport straight to Google and MTA with the build's keys.
    static func direct(_ keys: DirectKeys) -> GoogleProxy {
        GoogleProxy(baseURL: placesBase, anonKey: "", accessToken: { nil }, installID: { nil },
                    session: { nil }, transport: .direct(keys))
    }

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
        if isDirect {
            // Google's own media URL, also with no key in it: the key goes on as a header.
            var components = URLComponents(url: Self.placesBase.appending(path: photoName).appending(path: "media"),
                                           resolvingAgainstBaseURL: false)
            components?.queryItems = [URLQueryItem(name: Self.directPhotoWidthParameter, value: String(maxWidth))]
            return components?.url
        }
        var components = URLComponents(url: baseURL.appending(path: "places/photo"), resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "name", value: photoName),
            URLQueryItem(name: Self.photoWidthParameter, value: String(maxWidth)),
        ]
        return components?.url
    }

    static let photoWidthParameter = "maxWidth"
    /// Google's own name for it, on a direct photo URL.
    static let directPhotoWidthParameter = "maxWidthPx"
    static let photoWidthParameters: Set<String> = [photoWidthParameter, directPhotoWidthParameter]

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
        if isDirect { return try directRequest(for: route) }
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

    /// The contract's headers. `bearer` nil sends the anon key (signed out). Direct: Google's
    /// key and bundle-id headers instead, and never a Kova credential.
    func authorize(_ request: inout URLRequest, bearer: String?) {
        if let keys = directKeys {
            request.setValue(keys.google, forHTTPHeaderField: "X-Goog-Api-Key")
            request.setValue(keys.bundleID, forHTTPHeaderField: "X-Ios-Bundle-Identifier")
            return
        }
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
        if isDirect { return Self.isDirectPhotoURL(url) }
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

    /// Whether a reply came from this proxy (not from where it redirected to). Direct: from
    /// Google's Places or Routes API itself (not its image host).
    func isProxyResponse(_ http: HTTPURLResponse) -> Bool {
        guard let url = http.url else { return false }
        if isDirect { return Self.sameOrigin(url, Self.placesBase) || Self.sameOrigin(url, Self.routesURL) }
        return Self.sameOrigin(url, baseURL)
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
    /// budget is spent and no Google pause is set; anything but a 200 is just "no live times",
    /// and its `Retry-After` is waited out (`busWaits`).
    func busArrivalsRequest(line: String, stopID: String, maxVisits: Int = 4, bearer: String?) throws -> URLRequest {
        // The server refuses more than ten.
        var request = try post("mta/bus-arrivals", ["line": line, "stopId": stopID, "maxVisits": max(1, min(maxVisits, 10))])
        authorize(&request, bearer: bearer)
        return request
    }

    struct BusAnswer: Equatable, Sendable {
        let data: Data
        /// Seconds until asking again gets something newer.
        var freshFor: TimeInterval = Self.interval

        /// The MTA asks not to be polled more than every 30 s; the last second is the caller's margin.
        static let interval: TimeInterval = 29

        /// The proxy shares each answer for 30 s, and `max-age` is what is left of them;
        /// `no-store` when that is under a second.
        static func freshFor(cacheControl: String?) -> TimeInterval {
            let directives = (cacheControl ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            if directives.contains("no-store") { return 0 }
            let age = directives.first { $0.hasPrefix("max-age=") }.flatMap { TimeInterval($0.dropFirst(8)) }
            guard let age, age.isFinite else { return interval }
            return max(0, min(age, 30))
        }
    }

    /// Until when the proxy asked not to be sent bus requests, by stop; `everyStop` for all of
    /// them. Kept here, where every screen's request passes, so the trip card, its sheet and the
    /// Departures board wait together: a poll that comes round early sends nothing. Direct calls
    /// never set or read it.
    private static let busWaits = Mutex<[String: Date]>([:])
    private static let everyStop = ""

    /// One name for a stop however it is asked about: the Departures board passes the bare code
    /// ("401921"), the trip card and its sheet "MTA_401921".
    private static func busWaitKey(line: String, stopID: String) -> String {
        "\(line)|\(bareStop(stopID))"
    }

    static func isBusWaiting(line: String, stopID: String, now: Date = Date()) -> Bool {
        busWaits.withLock { waits in
            waits = waits.filter { now < $0.value }
            return waits[everyStop] != nil || waits[busWaitKey(line: line, stopID: stopID)] != nil
        }
    }

    /// Takes the wait from a refusal's `Retry-After`: at most an hour, which is what the server
    /// asks while it has no MTA key, and none without a usable header. A 429 (this address) and a
    /// 503 (the shared Bus Time limit, no key) hold for every stop; anything else, such as the 502
    /// for one failed request, only for the stop asked about.
    static func holdBuses(line: String, stopID: String, after http: HTTPURLResponse, now: Date = Date()) {
        guard let seconds = PlacePhotoLoader.retryAfter(http) else { return }
        let key = [429, 503].contains(http.statusCode) ? everyStop : busWaitKey(line: line, stopID: stopID)
        let until = now.addingTimeInterval(seconds)
        // A request already on its way can be refused with less left: the longer wait stands.
        busWaits.withLock { $0[key] = max($0[key] ?? .distantPast, until) }
    }

    /// Forgets the waits (tests).
    static func resetBusWaits() {
        busWaits.withLock { $0 = [:] }
    }

    /// `session` nil: `.shared` for the proxy, `busTimeSession` for a direct call.
    func busArrivals(line: String, stopID: String, maxVisits: Int = 4, session: URLSession? = nil) async throws -> BusAnswer {
        if isDirect {
            let (data, http) = try await perform(try directBusArrivalsRequest(line: line, stopID: stopID, maxVisits: maxVisits),
                                                 session: session ?? Self.busTimeSession)
            guard http.statusCode == 200, http.url.map({ Self.sameOrigin($0, Self.busTimeURL) }) == true else {
                throw GooglePlacesError.requestFailed(http.statusCode)
            }
            return BusAnswer(data: data)
        }
        // Nothing to send, so no token to refresh for it.
        if Self.isBusWaiting(line: line, stopID: stopID) { throw GooglePlacesError.disabled }
        let request = try busArrivalsRequest(line: line, stopID: stopID, maxVisits: maxVisits, bearer: await caller()?.token)
        // Again, right before sending: reading the token can take a while (a refresh), and another
        // screen may have been refused meanwhile.
        if Self.isBusWaiting(line: line, stopID: stopID) { throw GooglePlacesError.disabled }
        let (data, http) = try await perform(request, session: session ?? .shared)
        guard http.statusCode == 200, isProxyResponse(http) else {
            if http.statusCode != 200, isProxyResponse(http) { Self.holdBuses(line: line, stopID: stopID, after: http) }
            throw GooglePlacesError.requestFailed(http.statusCode)
        }
        return BusAnswer(data: data, freshFor: BusAnswer.freshFor(cacheControl: http.value(forHTTPHeaderField: "Cache-Control")))
    }

    /// Direct Bus Time calls carry the key in the URL, so they go through a session that keeps
    /// nothing: ephemeral (no disk cache, cookies or credentials stored) and with no URL cache at
    /// all, so the keyed URL isn't held even in memory as a cache key.
    static let busTimeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        return URLSession(configuration: configuration)
    }()

    /// MTA Bus Time's stop monitoring, as build 87 called it and as the proxy builds it: the
    /// line namespaced by operator, the stop as its bare code. Bus Time takes its key only as a
    /// query parameter, so this URL is never logged or cached (`busTimeSession`).
    func directBusArrivalsRequest(line: String, stopID: String, maxVisits: Int = 4) throws -> URLRequest {
        guard let keys = directKeys, let mta = keys.mta else { throw GooglePlacesError.missingAPIKey }
        let stop = Self.bareStop(stopID)
        guard !line.isEmpty, line.count <= 12, !stop.isEmpty, stop.count <= 12,
              stop.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw URLError(.badURL) }
        var components = URLComponents(url: Self.busTimeURL, resolvingAgainstBaseURL: false)
        components?.queryItems = [
            URLQueryItem(name: "key", value: mta),
            URLQueryItem(name: "version", value: "2"),
            URLQueryItem(name: "MonitoringRef", value: stop),
            URLQueryItem(name: "LineRef", value: "MTA NYCT_\(Self.busTimeLine(line))"),
            URLQueryItem(name: "MaximumStopVisits", value: String(max(1, min(maxVisits, 12)))),
        ]
        // `URLComponents` leaves a plus as it is, and the server reads one as a space.
        let query = components?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        components?.percentEncodedQuery = query
        guard let url = components?.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        return request
    }

    /// A stop's code without its agency: "401921" of "MTA_401921".
    private static func bareStop(_ stopID: String) -> String {
        stopID.hasPrefix("MTA_") ? String(stopID.dropFirst(4)) : stopID
    }

    /// Bus Time's name for a line: Select Bus Service is "M15+" there, "M15-SBS" in the bundled
    /// stops and on the bus. Asked for as "M15-SBS" it answers that there is no such route.
    static func busTimeLine(_ line: String) -> String {
        line.hasSuffix("-SBS") ? line.dropLast(4) + "+" : line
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
        let caller = isDirect ? nil : caller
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

// MARK: - Direct requests

extension GoogleProxy {
    /// A route as Google's own API takes it: the body the proxy would have built, with the field
    /// mask moved into `X-Goog-FieldMask`.
    func directRequest(for route: Route) throws -> URLRequest {
        var request: URLRequest
        switch route {
        case .textSearch(let query, let bias, let radius, let fieldMask):
            request = try Self.directPost(Self.placesBase.appending(path: "places:searchText"), [
                "textQuery": query,
                "locationBias": Self.directCircle(bias, radius: radius),
            ])
            request.setValue(fieldMask, forHTTPHeaderField: "X-Goog-FieldMask")
        case .placeDetails(let id, let fieldMask, let languageCode):
            guard Self.isPlaceID(id) else { throw URLError(.badURL) }
            var components = URLComponents(url: Self.placesBase.appending(path: "places").appending(path: id),
                                           resolvingAgainstBaseURL: false)
            if let tag = languageCode.flatMap(Self.languageTag) {
                components?.queryItems = [URLQueryItem(name: "languageCode", value: tag)]
            }
            guard let url = components?.url else { throw URLError(.badURL) }
            request = URLRequest(url: url)
            request.setValue(fieldMask, forHTTPHeaderField: "X-Goog-FieldMask")
        case .nearby(let types, let center, let radius, let maxResults, let primaryTypesOnly, let fieldMask):
            request = try Self.directPost(Self.placesBase.appending(path: "places:searchNearby"), [
                (primaryTypesOnly ? "includedPrimaryTypes" : "includedTypes"): types,
                "maxResultCount": max(1, min(20, maxResults)),
                "rankPreference": "POPULARITY",
                "locationRestriction": Self.directCircle(center, radius: radius),
            ])
            request.setValue(fieldMask, forHTTPHeaderField: "X-Goog-FieldMask")
        case .routes(let d):
            guard d.stops.count <= Self.maxIntermediates else { throw GoogleProxyError.tooManyStops(Self.maxIntermediates) }
            func waypoint(_ c: CLLocationCoordinate2D) -> [String: Any] {
                ["location": ["latLng": ["latitude": c.latitude, "longitude": c.longitude]]]
            }
            var body: [String: Any] = [
                "origin": waypoint(d.origin),
                "destination": waypoint(d.destination),
                "travelMode": d.mode.rawValue,
                "computeAlternativeRoutes": d.alternatives,
            ]
            if !d.stops.isEmpty { body["intermediates"] = d.stops.map(waypoint) }
            if d.highQualityPolyline { body["polylineQuality"] = "HIGH_QUALITY" }
            if let arrival = d.arrival, d.mode == .transit {
                body["arrivalTime"] = Formatters.iso8601.string(from: arrival)
            } else if let departure = d.departure {
                body["departureTime"] = Formatters.iso8601.string(from: departure)
            }
            request = try Self.directPost(Self.routesURL, body)
            request.setValue(d.fieldMask, forHTTPHeaderField: "X-Goog-FieldMask")
        }
        authorize(&request, bearer: nil)
        return request
    }

    /// `https://places.googleapis.com/v1/places/<id>/photos/<ref>/media?maxWidthPx=<n>`, exactly.
    static func isDirectPhotoURL(_ url: URL) -> Bool {
        guard let c = URLComponents(url: url, resolvingAgainstBaseURL: false),
              sameOrigin(url, placesBase), c.user == nil, c.password == nil, c.fragment == nil,
              c.percentEncodedPath.hasPrefix("/v1/"), c.percentEncodedPath.hasSuffix("/media"),
              let items = c.queryItems, items.count == 1, items[0].name == directPhotoWidthParameter,
              let pixels = items[0].value.flatMap(Int.init), (1...4800).contains(pixels)
        else { return false }
        let name = c.percentEncodedPath.dropFirst("/v1/".count).dropLast("/media".count)
        return isPhotoName(String(name))
    }

    private static func directPost(_ url: URL, _ body: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return request
    }

    private static func directCircle(_ c: CLLocationCoordinate2D, radius: Double) -> [String: Any] {
        ["circle": ["center": ["latitude": c.latitude, "longitude": c.longitude], "radius": max(1, min(50_000, radius))]]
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
    static let strippedHeaders = ["Authorization", "apikey", "x-kova-install", "x-kova-platform",
                                  "X-Goog-Api-Key", "X-Ios-Bundle-Identifier"]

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
