import CoreLocation
import XCTest
@testable import Waypoint

extension GoogleProxy {
    /// A direct transport with made-up keys. Requests are stopped by the test URL protocols
    /// unless a fixture answers first.
    static let directTest = GoogleProxy.direct(.init(google: "AIza-test-google-key", mta: "test-mta-key",
                                                     bundleID: "com.danielguzman.waypoint.mapbox"))
}

/// `KOVA_SERVICE_ROUTE = direct`: Google and MTA are called straight, with the build's restricted
/// keys, the proxy's bodies and field masks, and never a Kova credential.
final class DirectTransportTests: XCTestCase {
    private let a = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9)
    private let b = CLLocationCoordinate2D(latitude: 40.8, longitude: -74.0)

    func testTheSettingPicksTheTransport() {
        let key = "fake-google-key-for-route-tests"
        let id = "com.danielguzman.waypoint.mapbox"
        XCTAssertEqual(GoogleProxy.route(info: ["GOOGLE_PLACES_API_KEY": key], bundleID: id),
                       .direct(.init(google: key, mta: nil, bundleID: id)), "blank route + key = direct")
        XCTAssertEqual(GoogleProxy.route(info: ["KOVA_SERVICE_ROUTE": "direct", "GOOGLE_PLACES_API_KEY": key,
                                                "MTA_BUS_TIME_API_KEY": "m"], bundleID: id),
                       .direct(.init(google: key, mta: "m", bundleID: id)))
        XCTAssertEqual(GoogleProxy.route(info: ["KOVA_SERVICE_ROUTE": "Proxy", "GOOGLE_PLACES_API_KEY": key], bundleID: id), .kova,
                       "proxy wins even with keys left in")
        XCTAssertEqual(GoogleProxy.route(info: ["KOVA_SERVICE_ROUTE": "direct"], bundleID: id), .kova, "no key: the proxy")
        XCTAssertEqual(GoogleProxy.route(info: ["KOVA_SERVICE_ROUTE": "direct", "GOOGLE_PLACES_API_KEY": "$(GOOGLE_PLACES_API_KEY)"],
                                         bundleID: id), .kova, "an unexpanded setting is no key")
        XCTAssertEqual(GoogleProxy.route(info: ["GOOGLE_PLACES_API_KEY": "YOUR_RESTRICTED_GOOGLE_MAPS_KEY"], bundleID: id), .kova)
        XCTAssertEqual(GoogleProxy.route(info: ["GOOGLE_PLACES_API_KEY": key], bundleID: nil), .kova, "no bundle id, no iOS restriction")
        XCTAssertEqual(GoogleProxy.route(info: ["KOVA_SERVICE_ROUTE": "kova", "GOOGLE_PLACES_API_KEY": key], bundleID: id),
                       .direct(.init(google: key, mta: nil, bundleID: id)), "an unknown route is logged and read as blank")
        XCTAssertEqual(GoogleProxy.route(info: ["KOVA_SERVICE_ROUTE": "kova"], bundleID: id), .kova)
    }

    func testGoogleRequestsCarryTheKeyAndBundleIDAndNoKovaCredential() async throws {
        let proxy = GoogleProxy.directTest
        let request = try proxy.request(for: .placeDetails(id: "ChIJabc-123_x", fieldMask: "id,photos", languageCode: "es_US"),
                                        bearer: "user.jwt")
        XCTAssertEqual(request.url?.absoluteString, "https://places.googleapis.com/v1/places/ChIJabc-123_x?languageCode=es-US")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Api-Key"), "AIza-test-google-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"), "com.danielguzman.waypoint.mapbox")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-FieldMask"), "id,photos")
        for header in ["apikey", "Authorization", "x-kova-install", "x-kova-platform"] {
            XCTAssertNil(request.value(forHTTPHeaderField: header), header)
        }
        let caller = await proxy.caller()
        XCTAssertNil(caller, "no Kova account goes with a direct call")
    }

    func testBodiesMatchGooglesAPIWithTheMaskInTheHeader() throws {
        let proxy = GoogleProxy.directTest
        let search = try proxy.request(for: .textSearch(query: "Joe's Pizza", bias: a, radius: 200, fieldMask: "places.id"), bearer: nil)
        XCTAssertEqual(search.url?.absoluteString, "https://places.googleapis.com/v1/places:searchText")
        XCTAssertEqual(search.httpMethod, "POST")
        XCTAssertEqual(search.value(forHTTPHeaderField: "X-Goog-FieldMask"), "places.id")
        XCTAssertEqual(Set(try body(search).keys), ["textQuery", "locationBias"])

        let nearby = try proxy.request(for: .nearby(types: ["cafe"], center: a, radius: 99_000, maxResults: 30,
                                                    primaryTypesOnly: true, fieldMask: "places.id"), bearer: nil)
        XCTAssertEqual(nearby.url?.absoluteString, "https://places.googleapis.com/v1/places:searchNearby")
        let n = try body(nearby)
        XCTAssertEqual(Set(n.keys), ["includedPrimaryTypes", "maxResultCount", "rankPreference", "locationRestriction"])
        XCTAssertEqual(n["maxResultCount"] as? Int, 20)
        XCTAssertEqual(((n["locationRestriction"] as? [String: Any])?["circle"] as? [String: Any])?["radius"] as? Double, 50_000)

        let arrive = Date(timeIntervalSince1970: 2_000_000_000)
        let transit = try proxy.request(for: .routes(.init(mode: .transit, origin: a, destination: b, fieldMask: "routes.duration",
                                                           alternatives: true, departure: arrive, arrival: arrive)), bearer: nil)
        XCTAssertEqual(transit.url?.absoluteString, "https://routes.googleapis.com/directions/v2:computeRoutes")
        XCTAssertEqual(transit.value(forHTTPHeaderField: "X-Goog-FieldMask"), "routes.duration")
        XCTAssertEqual(Set(try body(transit).keys), ["origin", "destination", "travelMode", "computeAlternativeRoutes", "arrivalTime"])

        let bike = try body(proxy.request(for: .routes(.init(mode: .bicycle, origin: a, destination: b, stops: [a],
                                                             fieldMask: "routes.duration", alternatives: false,
                                                             highQualityPolyline: true)), bearer: nil))
        XCTAssertEqual(bike["travelMode"] as? String, "BICYCLE")
        XCTAssertEqual(bike["polylineQuality"] as? String, "HIGH_QUALITY")
        XCTAssertEqual((bike["intermediates"] as? [Any])?.count, 1)
        XCTAssertThrowsError(try proxy.request(for: .routes(.init(mode: .bicycle, origin: a, destination: b,
                                                                  stops: Array(repeating: a, count: 11), fieldMask: "x",
                                                                  alternatives: false)), bearer: nil))
        XCTAssertThrowsError(try proxy.request(for: .placeDetails(id: "../etc", fieldMask: "id"), bearer: nil))
    }

    func testPhotosAreGooglesMediaURLsWithNoKeyInThem() {
        let proxy = GoogleProxy.directTest
        let url = proxy.photoURL(photoName: "places/ChIJabc-123_x/photos/AbCd_ef-12", maxWidth: 800)
        XCTAssertEqual(url?.absoluteString, "https://places.googleapis.com/v1/places/ChIJabc-123_x/photos/AbCd_ef-12/media?maxWidthPx=800")
        XCTAssertTrue(url.map(proxy.owns) ?? false)
        XCTAssertEqual(url.map(GooglePhotoLoader.largerVariants)?.map(\.absoluteString),
                       ["https://places.googleapis.com/v1/places/ChIJabc-123_x/photos/AbCd_ef-12/media?maxWidthPx=1600"])
        for refused in [
            "https://places.googleapis.com/v1/places/ChIJabc-123_x/photos/AbCd_ef-12/media?maxWidthPx=800&key=x",
            "https://places.googleapis.com/v1/places/ChIJabc-123_x/media?maxWidthPx=800",
            "https://evil.example/v1/places/ChIJabc-123_x/photos/AbCd_ef-12/media?maxWidthPx=800",
            "http://places.googleapis.com/v1/places/ChIJabc-123_x/photos/AbCd_ef-12/media?maxWidthPx=800",
            "https://test-ref.supabase.co/functions/v1/google/places/photo?name=places/ChIJabc-123_x/photos/AbCd_ef-12&maxWidth=800",
        ] {
            XCTAssertFalse(proxy.owns(URL(string: refused)!), refused)
        }
        XCTAssertFalse(GoogleProxy.test.owns(url!), "the proxy transport never sends credentials to Google's host")
    }

    func testTheKeyIsDroppedWhenGoogleRedirectsToItsImageHost() {
        var request = URLRequest(url: URL(string: "https://lh3.googleusercontent.com/p/abc")!)
        GoogleProxy.directTest.authorize(&request, bearer: nil)
        let original = URL(string: "https://places.googleapis.com/v1/places/x/photos/y/media?maxWidthPx=400")!
        let redirected = RedirectCredentialStripper.redirect(request, from: original)
        XCTAssertNil(redirected?.value(forHTTPHeaderField: "X-Goog-Api-Key"))
        XCTAssertNil(redirected?.value(forHTTPHeaderField: "X-Ios-Bundle-Identifier"))
    }

    func testRepliesFromGoogleCountAsItsOwn() {
        let proxy = GoogleProxy.directTest
        func reply(_ url: String) -> HTTPURLResponse { HTTPURLResponse(url: URL(string: url)!, statusCode: 429, httpVersion: nil, headerFields: nil)! }
        XCTAssertTrue(proxy.isProxyResponse(reply("https://places.googleapis.com/v1/places:searchText")))
        XCTAssertTrue(proxy.isProxyResponse(reply("https://routes.googleapis.com/directions/v2:computeRoutes")))
        XCTAssertFalse(proxy.isProxyResponse(reply("https://lh3.googleusercontent.com/p/abc")), "an image host refusal pauses nothing")
    }

    func testBusTimeIsCalledAsBuild87DidWithTheStopCodeBare() throws {
        let request = try GoogleProxy.directTest.directBusArrivalsRequest(line: "B43", stopID: "MTA_305287")
        let c = try XCTUnwrap(request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) })
        XCTAssertEqual(c.host, "bustime.mta.info")
        XCTAssertEqual(c.path, "/api/siri/stop-monitoring.json")
        let items = Dictionary(uniqueKeysWithValues: (c.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items, ["key": "test-mta-key", "version": "2", "MonitoringRef": "305287",
                               "LineRef": "MTA NYCT_B43", "MaximumStopVisits": "4"])
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Goog-Api-Key"), "the Google key never goes to MTA")
        XCTAssertThrowsError(try GoogleProxy.directTest.directBusArrivalsRequest(line: "B43", stopID: "MTA_30&key=x"))
        let noMTA = GoogleProxy.direct(.init(google: "g", mta: nil, bundleID: "b"))
        XCTAssertThrowsError(try noMTA.directBusArrivalsRequest(line: "B43", stopID: "305287"))
    }

    func testTheKeyedBusTimeURLGoesThroughASessionThatKeepsNothing() {
        let configuration = GoogleProxy.busTimeSession.configuration
        XCTAssertNil(configuration.urlCache, "the keyed URL is never a cache key")
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertFalse(GoogleProxy.busTimeSession === URLSession.shared)
    }

    func testEachBusFetchSessionKeepsNothingAndGivesUpAfter12Seconds() {
        let session = MTABusRealtimeService.fetchSession()
        defer { session.invalidateAndCancel() }
        let configuration = session.configuration
        XCTAssertNil(configuration.urlCache, "the keyed URL is never a cache key")
        XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
        XCTAssertNil(configuration.httpCookieStorage)
        XCTAssertNil(configuration.urlCredentialStorage)
        XCTAssertFalse(configuration.httpShouldSetCookies)
        XCTAssertEqual(configuration.timeoutIntervalForResource, 12)
        XCTAssertFalse(MTABusRealtimeService.canFetch(with: .direct(.init(google: "g", mta: nil, bundleID: "b"))))
        XCTAssertTrue(MTABusRealtimeService.canFetch(with: .directTest))
        XCTAssertTrue(MTABusRealtimeService.canFetch(with: .test))
    }

    @MainActor
    func testWithoutAnMTAKeyBusesStayScheduled() {
        XCTAssertFalse(MTABusRealtimeService(proxy: .direct(.init(google: "g", mta: nil, bundleID: "b"))).isConfigured)
        XCTAssertTrue(MTABusRealtimeService(proxy: .directTest).isConfigured)
        XCTAssertTrue(MTABusRealtimeService(proxy: .test).isConfigured)
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }
}
