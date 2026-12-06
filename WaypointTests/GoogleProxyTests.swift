import CoreLocation
import XCTest
@testable import Waypoint

extension GoogleProxy {
    /// A proxy on a test host. Requests to it are stopped by `BlockGoogleURLProtocol` unless a
    /// fixture answers first.
    static let test = GoogleProxy(
        baseURL: URL(string: "https://test-ref.supabase.co/functions/v1/google")!,
        anonKey: "anon-key",
        accessToken: { nil },
        installID: { "11111111-2222-3333-4444-555555555555" }
    )

    static func signedIn(_ token: String) -> GoogleProxy {
        GoogleProxy(baseURL: test.baseURL, anonKey: test.anonKey, accessToken: { token }, installID: test.installID)
    }
}

/// The app holds no Google key; every Google call goes to Kova's proxy with the contract's
/// headers, and the proxy's refusals degrade instead of failing loudly.
final class GoogleProxyTests: XCTestCase {
    override func tearDown() {
        StubbedURLProtocol.handler = nil
        GoogleCallGate.resetPauses()
        super.tearDown()
    }

    func testTheAppShipsNoGoogleKey() {
        XCTAssertNil(Bundle.main.object(forInfoDictionaryKey: "GOOGLE_PLACES_API_KEY"))
        let plist = Bundle.main.infoDictionary ?? [:]
        for (key, value) in plist {
            XCTAssertFalse("\(value)".hasPrefix("AIza"), "\(key) looks like a Google API key")
        }
    }

    func testFunctionURL() {
        XCTAssertEqual(GoogleProxy.functionURL(project: URL(string: "https://ref.supabase.co")!).absoluteString,
                       "https://ref.supabase.co/functions/v1/google")
    }

    func testSignedOutRequestCarriesTheContractHeaders() throws {
        let request = try GoogleProxy.test.request(for: .placeDetails(id: "ChIJabc-123_x"), bearer: nil)
        XCTAssertEqual(request.url?.absoluteString, "https://test-ref.supabase.co/functions/v1/google/places/details?id=ChIJabc-123_x")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "anon-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer anon-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-kova-install"), "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-kova-platform"), "ios")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Goog-Api-Key"))
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Goog-FieldMask"), "the server owns the field masks")
    }

    func testSignedInRequestSendsTheUserToken() throws {
        let request = try GoogleProxy.test.request(for: .placeDetails(id: "abc"), bearer: "user.jwt")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer user.jwt")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "anon-key")
    }

    func testRouteBodies() throws {
        let a = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9)
        let b = CLLocationCoordinate2D(latitude: 40.8, longitude: -74.0)

        let search = try GoogleProxy.test.request(for: .placeSearch(query: "Joe's Pizza", near: a), bearer: nil)
        XCTAssertEqual(search.url?.path(), "/functions/v1/google/places/search")
        XCTAssertEqual(try body(search)["query"] as? String, "Joe's Pizza")
        XCTAssertEqual((try body(search)["near"] as? [String: Double])?["latitude"], 40.7)

        let nearby = try GoogleProxy.test.request(for: .nearby(types: ["cafe"], center: a, radius: 1500, maxResults: 8, primaryTypesOnly: true), bearer: nil)
        XCTAssertEqual(nearby.url?.path(), "/functions/v1/google/places/nearby")
        let n = try body(nearby)
        XCTAssertEqual(n["types"] as? [String], ["cafe"])
        XCTAssertEqual(n["latitude"] as? Double, 40.7)
        XCTAssertEqual(n["maxResults"] as? Int, 8)
        XCTAssertEqual(n["primaryTypesOnly"] as? Bool, true)

        let arrive = Date(timeIntervalSince1970: 2_000_000_000)
        let transit = try GoogleProxy.test.request(for: .transit(origin: a, destination: b, departure: nil, arrival: arrive), bearer: nil)
        XCTAssertEqual(transit.url?.path(), "/functions/v1/google/transit")
        XCTAssertEqual(try body(transit)["arrivalTime"] as? String, Formatters.iso8601.string(from: arrive))
        XCTAssertNil(try body(transit)["departureTime"])

        let bike = try GoogleProxy.test.request(for: .bicycle(origin: a, destination: b, stops: [a]), bearer: nil)
        XCTAssertEqual(bike.url?.path(), "/functions/v1/google/bicycle")
        XCTAssertEqual((try body(bike)["intermediates"] as? [[String: Double]])?.count, 1)
    }

    func testUnsafeIdentifiersNeverReachTheProxy() {
        XCTAssertThrowsError(try GoogleProxy.test.request(for: .placeDetails(id: "../admin"), bearer: nil))
        XCTAssertThrowsError(try GoogleProxy.test.request(for: .placeDetails(id: "a?b=c"), bearer: nil))
        XCTAssertNil(GoogleProxy.test.photoURL(photoName: "places/a/photos/../../x", maxWidth: 400))
        XCTAssertNil(GoogleProxy.test.photoURL(photoName: "https://evil.example/x", maxWidth: 400))
        XCTAssertNotNil(GoogleProxy.test.photoURL(photoName: "places/ChIJ-a_b/photos/AUc7t-x_Y", maxWidth: 400))
    }

    func testOnlyItsOwnURLsGetCredentials() async {
        XCTAssertTrue(GoogleProxy.test.owns(URL(string: "https://test-ref.supabase.co/functions/v1/google/places/photo?name=x")!))
        XCTAssertFalse(GoogleProxy.test.owns(URL(string: "https://places.googleapis.com/v1/places/a/photos/b/media")!))
        XCTAssertFalse(GoogleProxy.test.owns(URL(string: "http://test-ref.supabase.co/functions/v1/google/places/photo")!))
        XCTAssertFalse(GoogleProxy.test.owns(URL(string: "https://test-ref.supabase.co/rest/v1/feedback")!))
        do {
            _ = try await GoogleProxy.test.fetch(URL(string: "https://evil.example/functions/v1/google/x")!)
            XCTFail("a foreign URL must not be fetched with Kova's credentials")
        } catch {}
    }

    func testRedirectsLeaveCredentialsBehind() {
        var request = URLRequest(url: URL(string: "https://lh3.googleusercontent.com/p/abc")!)
        GoogleProxy.test.authorize(&request, bearer: "user.jwt")
        let original = URL(string: "https://test-ref.supabase.co/functions/v1/google/places/photo")!
        let redirected = RedirectCredentialStripper.redirect(request, from: original)
        for header in RedirectCredentialStripper.strippedHeaders {
            XCTAssertNil(redirected?.value(forHTTPHeaderField: header), header)
        }
        // Same host keeps them; a drop to http is refused.
        var same = URLRequest(url: URL(string: "https://test-ref.supabase.co/functions/v1/google/x")!)
        GoogleProxy.test.authorize(&same, bearer: "user.jwt")
        XCTAssertEqual(RedirectCredentialStripper.redirect(same, from: original)?.value(forHTTPHeaderField: "Authorization"), "Bearer user.jwt")
        XCTAssertNil(RedirectCredentialStripper.redirect(URLRequest(url: URL(string: "http://lh3.googleusercontent.com/p")!), from: original))
    }

    func testAnExpiredUserTokenIsRetriedSignedOut() async throws {
        let seen = Seen()
        StubbedURLProtocol.handler = { request in
            let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
            seen.append(auth)
            return auth == "Bearer anon-key" ? (200, Data(#"{"places":[]}"#.utf8)) : (401, Data("{}".utf8))
        }
        let data = try await GoogleProxy.signedIn("stale.jwt").send(.placeSearch(query: "x", near: nil), kind: .details,
                                                                   gated: false, session: stubbedSession())
        XCTAssertEqual(String(data: data, encoding: .utf8), #"{"places":[]}"#)
        XCTAssertEqual(seen.values, ["Bearer stale.jwt", "Bearer anon-key"])
    }

    func testOverBudgetPausesThatAPIAndDegrades() async {
        StubbedURLProtocol.handler = { _ in (429, Data(#"{"error":"Google features are paused for today"}"#.utf8)) }
        do {
            _ = try await GoogleProxy.test.send(.transit(origin: .init(latitude: 1, longitude: 1), destination: .init(latitude: 2, longitude: 2),
                                                         departure: nil, arrival: nil),
                                                kind: .transitRoute, gated: false, session: stubbedSession())
            XCTFail("expected .disabled")
        } catch GooglePlacesError.disabled {
        } catch { XCTFail("unexpected \(error)") }
        XCTAssertTrue(GoogleCallGate.isPaused(.routes))
        XCTAssertFalse(GoogleCallGate.isPaused(.places), "a Routes budget leaves place cards alone")
    }

    func testRefusalsMapToTheFallbackPath() throws {
        func response(_ status: Int, retryAfter: String? = nil) -> HTTPURLResponse {
            HTTPURLResponse(url: GoogleProxy.test.baseURL, statusCode: status, httpVersion: nil,
                            headerFields: retryAfter.map { ["Retry-After": $0] })!
        }
        XCTAssertNoThrow(try GoogleProxy.check(response(200), api: .places, body: Data()))
        for status in [401, 429, 503] {
            GoogleCallGate.resetPauses()
            XCTAssertThrowsError(try GoogleProxy.check(response(status, retryAfter: "120"), api: .places, body: Data())) { error in
                guard case GooglePlacesError.disabled = error else { return XCTFail("\(status): \(error)") }
            }
            XCTAssertTrue(GoogleCallGate.isPaused(.places), "\(status) pauses Places")
        }
        XCTAssertThrowsError(try GoogleProxy.check(response(500), api: .places, body: Data())) { error in
            guard case GooglePlacesError.requestFailed(500) = error else { return XCTFail("\(error)") }
        }
    }

    func testRetryAfterIsClamped() {
        XCTAssertEqual(GoogleCallGate.pauseDuration(5), 60)
        XCTAssertEqual(GoogleCallGate.pauseDuration(3600), 3600)
        XCTAssertEqual(GoogleCallGate.pauseDuration(9_999_999), 24 * 3600)
        XCTAssertEqual(GoogleCallGate.pauseDuration(.infinity), GoogleCallGate.quotaBackoff)
    }

    func testPlaceSearchGoesThroughTheProxyAndKeepsTheMatchCheck() async throws {
        let seen = Seen()
        StubbedURLProtocol.handler = { request in
            seen.append(request.url?.path() ?? "")
            let place = #"{"places":[{"id":"far-\#(UUID().uuidString)","displayName":{"text":"Somewhere Else"},"location":{"latitude":41.5,"longitude":-73.0}}]}"#
            return (200, Data(place.utf8))
        }
        let service = GooglePlacesService(proxy: .test, session: stubbedSession(), gated: false)
        do {
            _ = try await service.details(name: "Joe's Pizza \(UUID().uuidString)", coordinate: .init(latitude: 40.7, longitude: -73.9))
            XCTFail("a place 100 km away is not a match")
        } catch GooglePlacesError.noMatch {}
        XCTAssertEqual(seen.values, ["/functions/v1/google/places/search"])
    }

    func testInstallIdentityIsStable() {
        let defaults = UserDefaults(suiteName: "InstallIdentityTests-\(UUID().uuidString)")!
        let first = InstallIdentity.id(in: defaults)
        XCTAssertEqual(InstallIdentity.id(in: defaults), first)
    }

    // MARK: Helpers

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    private func stubbedSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubbedURLProtocol.self] + (configuration.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return URLSession(configuration: configuration)
    }
}

private final class Seen: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) { lock.lock(); items.append(s); lock.unlock() }
    var values: [String] { lock.lock(); defer { lock.unlock() }; return items }
}
