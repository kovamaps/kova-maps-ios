import CoreLocation
import Foundation
import OSLog

/// Every Google Maps Platform call goes through Kova's Supabase edge function
/// (`{SUPABASE_URL}/functions/v1/google/<route>`, owned by kova-web, see its
/// `docs/google-proxy.md`). The Google key lives only on the server: the app never holds one,
/// so it can't be pulled out of the binary and spent from somewhere else.
///
/// Each request carries the contract's headers:
/// - `apikey: <anon key>`
/// - `Authorization: Bearer <user JWT when signed in, else the anon key>`
/// - `x-kova-install: <install id>` and `x-kova-platform: ios`
///
/// The server keeps per-user, per-install and per-IP budgets (a smaller one when signed out)
/// and owns the field masks, so a client can't ask for pricier fields than Kova pays for.
/// `GoogleCallGate` still runs first on this side, as a soft per-device guard.
///
/// Route shapes live here and nowhere else, so matching a change in the server's contract
/// touches this file only. See `docs/google-proxy-ios.md` for what each route is sent.
struct GoogleProxy: Sendable {
    /// `{SUPABASE_URL}/functions/v1/google`, no trailing slash.
    let baseURL: URL
    let anonKey: String
    /// The signed-in user's access token, or nil signed out.
    let accessToken: @Sendable () async -> String?
    let installID: @Sendable () -> String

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
            installID: { InstallIdentity.id.uuidString.lowercased() }
        )
    }()

    static func functionURL(project: URL) -> URL {
        project.appending(path: "functions/v1/google")
    }

    // MARK: - Routes

    enum Route: Sendable {
        /// Name + point → the best matching place, with its details (one billed Details call;
        /// the id lookup before it is the free id-only Text Search).
        case placeSearch(query: String, near: CLLocationCoordinate2D?)
        /// One place's details by Google place id.
        case placeDetails(id: String)
        /// Nearby Search for the discovery shelves.
        case nearby(types: [String], center: CLLocationCoordinate2D, radius: Double, maxResults: Int, primaryTypesOnly: Bool)
        /// Transit directions (Routes API, TRANSIT).
        case transit(origin: CLLocationCoordinate2D, destination: CLLocationCoordinate2D, departure: Date?, arrival: Date?)
        /// Bicycle directions (Routes API, BICYCLE), with optional stops.
        case bicycle(origin: CLLocationCoordinate2D, destination: CLLocationCoordinate2D, stops: [CLLocationCoordinate2D])

        var api: GoogleCallGate.API {
            switch self {
            case .transit, .bicycle: .routes
            case .placeSearch, .placeDetails, .nearby: .places
            }
        }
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

    /// `places/<id>/photos/<ref>`: anything else is refused here rather than sent on.
    static func isPhotoName(_ name: String) -> Bool {
        let parts = name.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4, parts[0] == "places", parts[2] == "photos" else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return [parts[1], parts[3]].allSatisfy { !$0.isEmpty && $0.unicodeScalars.allSatisfy(allowed.contains) }
    }

    /// The request for a route, with the contract's headers.
    func request(for route: Route, bearer: String?) throws -> URLRequest {
        var request: URLRequest
        switch route {
        case .placeSearch(let query, let near):
            var body: [String: Any] = ["query": query]
            if let near { body["near"] = Self.point(near) }
            request = try post("places/search", body)
        case .placeDetails(let id):
            guard Self.isPlaceID(id) else { throw URLError(.badURL) }
            var components = URLComponents(url: baseURL.appending(path: "places/details"), resolvingAgainstBaseURL: false)
            components?.queryItems = [URLQueryItem(name: "id", value: id)]
            guard let url = components?.url else { throw URLError(.badURL) }
            request = URLRequest(url: url)
            request.httpMethod = "GET"
        case .nearby(let types, let center, let radius, let maxResults, let primaryTypesOnly):
            request = try post("places/nearby", [
                "latitude": center.latitude,
                "longitude": center.longitude,
                "radius": radius,
                "types": types,
                "maxResults": maxResults,
                "primaryTypesOnly": primaryTypesOnly,
            ])
        case .transit(let origin, let destination, let departure, let arrival):
            var body: [String: Any] = ["origin": Self.point(origin), "destination": Self.point(destination)]
            if let arrival { body["arrivalTime"] = Formatters.iso8601.string(from: arrival) }
            else if let departure { body["departureTime"] = Formatters.iso8601.string(from: departure) }
            request = try post("transit", body)
        case .bicycle(let origin, let destination, let stops):
            var body: [String: Any] = ["origin": Self.point(origin), "destination": Self.point(destination)]
            if !stops.isEmpty { body["intermediates"] = stops.map(Self.point) }
            request = try post("bicycle", body)
        }
        authorize(&request, bearer: bearer)
        return request
    }

    /// The contract's headers. `bearer` nil sends the anon key (signed out).
    func authorize(_ request: inout URLRequest, bearer: String?) {
        request.setValue(anonKey, forHTTPHeaderField: "apikey")
        request.setValue("Bearer \(bearer ?? anonKey)", forHTTPHeaderField: "Authorization")
        request.setValue(installID(), forHTTPHeaderField: "x-kova-install")
        request.setValue(Self.platform, forHTTPHeaderField: "x-kova-platform")
    }

    /// Whether a URL is this proxy's (photo URLs in the cache are checked before credentials
    /// are put on a request for them).
    func owns(_ url: URL) -> Bool {
        url.scheme == "https" && url.host() == baseURL.host() && url.path().hasPrefix(baseURL.path())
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

    static func isPlaceID(_ id: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return !id.isEmpty && id.count <= 256 && id.unicodeScalars.allSatisfy(allowed.contains)
    }

    // MARK: - Sending

    /// Sends a route through the gate and the proxy, and returns the body of a 2xx reply.
    ///
    /// Degrades rather than fails loudly: a 401 with a user token is retried once signed out
    /// (an expired session shouldn't take Google features away), and a 401/429/503 that
    /// remains pauses that API for the server's `Retry-After` (see `GoogleCallGate`) and
    /// throws `.disabled`, which every caller already treats as "use the free fallback".
    func send(_ route: Route, kind: GoogleCallGate.Kind, gated: Bool = true, session: URLSession = .shared) async throws -> Data {
        if gated { try GoogleCallGate.spend(kind) }
        let token = await accessToken()
        var (data, http) = try await perform(try request(for: route, bearer: token), session: session)
        if http.statusCode == 401, token != nil {
            (data, http) = try await perform(try request(for: route, bearer: nil), session: session)
        }
        try Self.check(http, api: route.api, body: data)
        return data
    }

    /// Fetches a proxy URL (a photo) with the contract's headers. Same degradation as `send`.
    func fetch(_ url: URL, session: URLSession = .shared) async throws -> Data {
        guard owns(url) else { throw URLError(.badURL) }
        let token = await accessToken()
        var request = URLRequest(url: url)
        authorize(&request, bearer: token)
        var (data, http) = try await perform(request, session: session)
        if http.statusCode == 401, token != nil {
            authorize(&request, bearer: nil)
            (data, http) = try await perform(request, session: session)
        }
        try Self.check(http, api: .places, body: data)
        return data
    }

    private func perform(_ request: URLRequest, session: URLSession) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request, delegate: RedirectCredentialStripper.shared)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    /// Maps the proxy's refusals onto the app's degradation path.
    static func check(_ http: HTTPURLResponse, api: GoogleCallGate.API, body: Data) throws {
        let status = http.statusCode
        if (200..<300).contains(status) { return }
        let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
        switch status {
        case 401:
            // Not accepted even signed out: a stale anon key in this build, or the server
            // refusing this install. Back off rather than ask on every card.
            GoogleCallGate.pause(api, for: 10 * 60, reason: "401")
            throw GooglePlacesError.disabled
        case 429:
            GoogleCallGate.reportQuotaExceeded(api, retryAfter: retryAfter)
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

    /// The redirected request, without credentials when it leaves the original host, and
    /// refused outright when it would drop to plain http.
    static func redirect(_ request: URLRequest, from original: URL?) -> URLRequest? {
        guard request.url?.scheme == "https" else { return nil }
        guard request.url?.host() != original?.host() else { return request }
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
