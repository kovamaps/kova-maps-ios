import Foundation

/// Deliberately has no Codable encoding, disk store, or SearchResult conversion.
/// Only used while `FeatureFlags.liveSearch` is on (Debug builds): Search Box is billed per request.
struct LivePOI: Decodable, Sendable {
    struct Feature: Decodable {
        struct Properties: Decodable {
            struct Metadata: Decodable {
                let phone, website, open_hours: String?
                enum CodingKeys: String, CodingKey { case phone, website, open_hours }
                init(from decoder: Decoder) throws {
                    let c = try decoder.container(keyedBy: CodingKeys.self)
                    phone = try? c.decode(String.self, forKey: .phone)
                    website = try? c.decode(String.self, forKey: .website)
                    open_hours = try? c.decode(String.self, forKey: .open_hours)
                }
            }
            let name, full_address, place_formatted: String?
            let poi_category: [String]?
            let metadata: Metadata?

            /// What a row shows as its label: the name, else the address. Nil means nothing to show.
            var title: String? {
                [name, full_address, place_formatted].lazy
                    .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
            }
        }
        let properties: Properties
    }

    /// Decodes one feature without failing the array: a malformed feature becomes nil.
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) { value = try? T(from: decoder) }
    }

    let features: [Feature]
    let attribution: String

    enum CodingKeys: String, CodingKey { case features, attribution }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // A malformed feature is skipped rather than failing the whole response.
        features = try c.decode([Lossy<Feature>].self, forKey: .features).compactMap(\.value)
        attribution = try c.decode(String.self, forKey: .attribution)
    }

    /// Nil unless live search is enabled (`FeatureFlags.liveSearch`, Debug builds only), so a
    /// Release build never builds a billed Search Box request even when it has a Mapbox token.
    static func request(_ text: String, token: String, enabled: Bool = FeatureFlags.liveSearch) -> URLRequest? {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard enabled, token.hasPrefix("pk."), (3...256).contains(query.count),
              !query.contains(";"), !query.contains(where: { $0.isNewline }) else { return nil }
        var url = URLComponents(string: "https://api.mapbox.com/search/searchbox/v1/forward")!
        url.queryItems = ["q": query, "types": "poi", "country": "US", "limit": "5",
                          "bbox": "-74.26,40.49,-73.69,40.92", "access_token": token]
            .map { URLQueryItem(name: $0.key, value: $0.value) }
        url.percentEncodedQuery = url.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let endpoint = url.url else { return nil }
        return URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
    }

    static func fetch(_ request: URLRequest, enabled: Bool = FeatureFlags.liveSearch) async throws -> LivePOI {
        guard enabled else { throw URLError(.cancelled) }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Self.self, from: data)
    }
}
