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

    /// A build may carry the restricted Google key only as the direct route's setting
    /// (`KOVA_SERVICE_ROUTE = direct`); which key is allowed is the release check's job
    /// (`Scripts/allowed-client-keys.txt`).
    func testAGoogleKeyInTheAppIsOnlyTheDirectRoutesSetting() {
        let plist = Bundle.main.infoDictionary ?? [:]
        for (key, value) in plist where "\(value)".hasPrefix("AIza") {
            XCTAssertEqual(key, GoogleProxy.googleKeySetting, "\(key) looks like a Google API key")
        }
    }

    func testFunctionURL() {
        XCTAssertEqual(GoogleProxy.functionURL(project: URL(string: "https://ref.supabase.co")!).absoluteString,
                       "https://ref.supabase.co/functions/v1/google")
    }

    func testSignedOutRequestCarriesTheContractHeaders() throws {
        let request = try GoogleProxy.test.request(for: .placeDetails(id: "ChIJabc-123_x", fieldMask: "id"), bearer: nil)
        XCTAssertEqual(request.url?.absoluteString, "https://test-ref.supabase.co/functions/v1/google/places/details")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "anon-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer anon-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-kova-install"), "11111111-2222-3333-4444-555555555555")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-kova-platform"), "ios")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Goog-Api-Key"))
        XCTAssertEqual(try body(request) as NSDictionary, ["placeId": "ChIJabc-123_x", "fieldMask": "id"] as NSDictionary)
    }

    func testSignedInRequestSendsTheUserToken() throws {
        let request = try GoogleProxy.test.request(for: .placeDetails(id: "ChIJabcdefgh", fieldMask: "id"), bearer: "user.jwt")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer user.jwt")
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "anon-key")
    }

    /// The function refuses unknown body fields, so each body must hold only the contract's.
    func testRouteBodiesMatchTheContract() throws {
        let a = CLLocationCoordinate2D(latitude: 40.7, longitude: -73.9)
        let b = CLLocationCoordinate2D(latitude: 40.8, longitude: -74.0)

        let search = try GoogleProxy.test.request(for: .textSearch(query: "Joe's Pizza", bias: a, radius: 200, fieldMask: "places.id"), bearer: nil)
        XCTAssertEqual(search.url?.path(), "/functions/v1/google/places/textsearch")
        let t = try body(search)
        XCTAssertEqual(Set(t.keys), ["textQuery", "fieldMask", "locationBias"])
        XCTAssertEqual(t["textQuery"] as? String, "Joe's Pizza")
        let circle = try XCTUnwrap((t["locationBias"] as? [String: Any])?["circle"] as? [String: Any])
        XCTAssertEqual(circle["radius"] as? Double, 200)
        XCTAssertEqual((circle["center"] as? [String: Double])?["latitude"], 40.7)

        let nearby = try GoogleProxy.test.request(for: .nearby(types: ["cafe"], center: a, radius: 99_000, maxResults: 8,
                                                                primaryTypesOnly: true, fieldMask: "places.id"), bearer: nil)
        XCTAssertEqual(nearby.url?.path(), "/functions/v1/google/places/nearbysearch")
        let n = try body(nearby)
        XCTAssertEqual(Set(n.keys), ["includedPrimaryTypes", "fieldMask", "maxResultCount", "rankPreference", "locationRestriction"])
        XCTAssertEqual(n["includedPrimaryTypes"] as? [String], ["cafe"])
        XCTAssertEqual(n["maxResultCount"] as? Int, 8)
        XCTAssertEqual(((n["locationRestriction"] as? [String: Any])?["circle"] as? [String: Any])?["radius"] as? Double, 50_000,
                       "radius kept within the contract's 50 km")
        let anyType = try body(GoogleProxy.test.request(for: .nearby(types: ["cafe"], center: a, radius: 1000, maxResults: 30,
                                                                      primaryTypesOnly: false, fieldMask: "places.id"), bearer: nil))
        XCTAssertEqual(anyType["includedTypes"] as? [String], ["cafe"])
        XCTAssertEqual(anyType["maxResultCount"] as? Int, 20)

        let arrive = Date(timeIntervalSince1970: 2_000_000_000)
        let transit = try GoogleProxy.test.request(for: .routes(.init(mode: .transit, origin: a, destination: b, fieldMask: "routes.duration",
                                                                       alternatives: true, departure: arrive, arrival: arrive)), bearer: nil)
        XCTAssertEqual(transit.url?.path(), "/functions/v1/google/routes")
        let r = try body(transit)
        XCTAssertEqual(Set(r.keys), ["origin", "destination", "travelMode", "fieldMask", "computeAlternativeRoutes", "arrivalTime"],
                       "not both times")
        XCTAssertEqual(r["travelMode"] as? String, "TRANSIT")
        XCTAssertEqual((((r["origin"] as? [String: Any])?["location"] as? [String: Any])?["latLng"] as? [String: Double])?["latitude"], 40.7)

        let bike = try GoogleProxy.test.request(for: .routes(.init(mode: .bicycle, origin: a, destination: b, stops: [a],
                                                                    fieldMask: "routes.duration", alternatives: false,
                                                                    highQualityPolyline: true, arrival: arrive)), bearer: nil)
        let k = try body(bike)
        XCTAssertEqual(Set(k.keys), ["origin", "destination", "travelMode", "fieldMask", "computeAlternativeRoutes", "intermediates", "polylineQuality"],
                       "arrivalTime is transit-only")
        XCTAssertEqual(k["travelMode"] as? String, "BICYCLE")
        XCTAssertEqual((k["intermediates"] as? [Any])?.count, 1)
    }

    /// Each field in the app's masks must be on the function's allowlist (kova-web
    /// `docs/google-proxy.md`), or the call is a 400.
    func testFieldMasksStayOnTheProxyAllowlists() {
        let details: Set<String> = ["id", "name", "displayName", "primaryTypeDisplayName", "primaryType", "types", "formattedAddress",
                                    "shortFormattedAddress", "location", "internationalPhoneNumber", "nationalPhoneNumber", "websiteUri",
                                    "rating", "userRatingCount", "priceLevel", "priceRange", "businessStatus", "currentOpeningHours",
                                    "regularOpeningHours", "photos", "reviews", "editorialSummary", "googleMapsUri", "paymentOptions",
                                    "goodForChildren", "restroom", "outdoorSeating", "servesVegetarianFood", "takeout", "delivery", "dineIn"]
        let search: Set<String> = Set(["id", "name", "displayName", "primaryTypeDisplayName", "primaryType", "types", "formattedAddress",
                                       "shortFormattedAddress", "location", "photos", "businessStatus", "rating", "userRatingCount",
                                       "priceLevel", "currentOpeningHours", "currentOpeningHours.openNow", "currentOpeningHours.periods",
                                       "googleMapsUri"].map { "places." + $0 })
        let routes: Set<String> = ["routes.duration", "routes.staticDuration", "routes.distanceMeters", "routes.description",
                                   "routes.routeLabels", "routes.warnings", "routes.polyline.encodedPolyline", "routes.legs.duration",
                                   "routes.legs.distanceMeters", "routes.legs.polyline.encodedPolyline", "routes.legs.steps.distanceMeters",
                                   "routes.legs.steps.staticDuration", "routes.legs.steps.polyline.encodedPolyline",
                                   "routes.legs.steps.navigationInstruction", "routes.legs.steps.travelMode",
                                   "routes.legs.steps.transitDetails", "routes.travelAdvisory.speedReadingIntervals",
                                   "routes.travelAdvisory.transitFare"]
        func fields(_ mask: String) -> Set<String> { Set(mask.split(separator: ",").map(String.init)) }
        XCTAssertTrue(fields(GooglePlacesService.detailFields).isSubset(of: details), "\(fields(GooglePlacesService.detailFields).subtracting(details))")
        XCTAssertTrue(fields(GooglePlacesService.reviewFields).isSubset(of: details))
        XCTAssertTrue(fields(GooglePlacesService.nearbyFields).isSubset(of: search), "\(fields(GooglePlacesService.nearbyFields).subtracting(search))")
        XCTAssertTrue(fields(GoogleTransitService.fieldMask).isSubset(of: routes), "\(fields(GoogleTransitService.fieldMask).subtracting(routes))")
        XCTAssertTrue(fields(GoogleBicycleService.fieldMask).isSubset(of: routes), "\(fields(GoogleBicycleService.fieldMask).subtracting(routes))")
        for mask in [GooglePlacesService.detailFields, GooglePlacesService.nearbyFields, GoogleTransitService.fieldMask, GoogleBicycleService.fieldMask] {
            XCTAssertFalse(mask.contains(" "), "comma-separated, no spaces")
        }
    }

    func testUnsafeIdentifiersNeverReachTheProxy() {
        XCTAssertThrowsError(try GoogleProxy.test.request(for: .placeDetails(id: "../admin", fieldMask: "id"), bearer: nil))
        XCTAssertThrowsError(try GoogleProxy.test.request(for: .placeDetails(id: "ChIJabc?b=c", fieldMask: "id"), bearer: nil))
        XCTAssertThrowsError(try GoogleProxy.test.request(for: .placeDetails(id: "short", fieldMask: "id"), bearer: nil))
        XCTAssertThrowsError(try GoogleProxy.test.request(for: .placeDetails(id: "ChIJé-unicode", fieldMask: "id"), bearer: nil))
        XCTAssertNil(GoogleProxy.test.photoURL(photoName: "places/a/photos/../../x", maxWidth: 400))
        XCTAssertNil(GoogleProxy.test.photoURL(photoName: "https://evil.example/x", maxWidth: 400))
        XCTAssertNotNil(GoogleProxy.test.photoURL(photoName: "places/ChIJ-a_b/photos/AUc7t-x_Y", maxWidth: 400))
    }

    func testOnlyItsOwnURLsGetCredentials() async {
        let photo = try? XCTUnwrap(GoogleProxy.test.photoURL(photoName: "places/ChIJabc/photos/AUc7t-x", maxWidth: 400))
        XCTAssertTrue(photo.map(GoogleProxy.test.owns) ?? false, "the app's own photo URL")
        let query = "?name=places/ChIJabc/photos/AUc7t-x&maxWidth=400"
        XCTAssertTrue(GoogleProxy.test.owns(URL(string: "https://TEST-REF.supabase.co:443/functions/v1/google/places/photo" + query)!),
                      "the default port and host case are the same origin")
        for refused in [
            "https://places.googleapis.com/v1/places/a/photos/b/media",
            "http://test-ref.supabase.co/functions/v1/google/places/photo" + query,
            "https://test-ref.supabase.co/rest/v1/feedback",
            // Same host, another port: another server.
            "https://test-ref.supabase.co:8443/functions/v1/google/places/photo" + query,
            // A sibling path a plain prefix check would have let through.
            "https://test-ref.supabase.co/functions/v1/google-admin/places/photo" + query,
            "https://test-ref.supabase.co/functions/v1/google/places/photo/../../../rest/v1/x" + query,
            "https://test-ref.supabase.co/functions/v1/google/places/details" + query,
            // Credentials, a fragment, an extra or bad parameter.
            "https://user:pw@test-ref.supabase.co/functions/v1/google/places/photo" + query,
            "https://test-ref.supabase.co/functions/v1/google/places/photo" + query + "#x",
            "https://test-ref.supabase.co/functions/v1/google/places/photo" + query + "&key=x",
            "https://test-ref.supabase.co/functions/v1/google/places/photo?name=x&maxWidth=400",
            "https://test-ref.supabase.co/functions/v1/google/places/photo?name=places/ChIJabc/photos/AUc7t-x&maxWidth=99999",
            "https://test-ref.supabase.co.evil.example/functions/v1/google/places/photo" + query,
        ] {
            XCTAssertFalse(GoogleProxy.test.owns(URL(string: refused)!), refused)
        }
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
        let data = try await GoogleProxy.signedIn("stale.jwt").send(.placeDetails(id: "ChIJabcdefgh", fieldMask: "id"), kind: .details,
                                                                   gated: false, session: stubbedSession())
        XCTAssertEqual(String(data: data, encoding: .utf8), #"{"places":[]}"#)
        XCTAssertEqual(seen.values, ["Bearer stale.jwt", "Bearer anon-key"])
    }

    func testGallery401AfterAccountChangeDoesNotRetryAndRefunds() async throws {
        let seen = Seen()
        StubbedURLProtocol.handler = { request in
            seen.append(request.value(forHTTPHeaderField: "Authorization") ?? "")
            AccountSession.advance()
            return (401, Data())
        }
        let proxy = GoogleProxy.signedIn("stale.jwt")
        let url = try XCTUnwrap(PlacePhotoLoader.directURL(photoName: "places/ChIJabcdefgh/photos/p1",
                                                          width: 400, proxy: proxy))
        let photo = await GooglePhotoLoader.image(at: url, proxy: proxy, session: stubbedSession(),
                                                   spend: { _ in
                                                       seen.append("spent")
                                                       return .init(kind: .photo, day: "test")
                                                   },
                                                   refund: { seen.append("refunded \($0.kind == .photo)") })
        XCTAssertNil(photo)
        XCTAssertEqual(seen.values, ["spent", "Bearer stale.jwt", "refunded true"])
    }

    /// A reply that arrives after the account changed is dropped, so nothing caches the
    /// previous person's place cards for the next one.
    func testAReplyAfterAnAccountChangeIsDropped() async throws {
        StubbedURLProtocol.handler = { _ in
            AccountSession.advance()
            return (200, Data(#"{"places":[]}"#.utf8))
        }
        do {
            _ = try await GoogleProxy.signedIn("user.jwt").send(.placeDetails(id: "ChIJabcdefgh", fieldMask: "id"), kind: .details,
                                                               gated: false, session: stubbedSession())
            XCTFail("the account changed while it was in flight")
        } catch is CancellationError {}

        StubbedURLProtocol.handler = { _ in (200, Data(#"{"places":[]}"#.utf8)) }
        let data = try await GoogleProxy.signedIn("user.jwt").send(.placeDetails(id: "ChIJabcdefgh", fieldMask: "id"), kind: .details,
                                                                  gated: false, session: stubbedSession())
        XCTAssertEqual(String(data: data, encoding: .utf8), #"{"places":[]}"#, "no change: kept")
    }

    /// The account changes after the reply was checked and decoded but before it's cached: the
    /// place card and nearby list are neither cached for the next person nor handed back.
    func testAnAccountChangeBeforeTheCacheWriteKeepsItOutOfTheCache() async throws {
        let placeID = "ChIJcachebound" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let seen = Seen()
        StubbedURLProtocol.handler = { request in
            seen.append(request.url?.path() ?? "")
            if request.url?.path().hasSuffix("/places/details") == true {
                return (200, Data(#"{"id":"\#(placeID)","displayName":{"text":"Cafe"}}"#.utf8))
            }
            return (200, Data(#"{"places":[{"id":"\#(placeID)","displayName":{"text":"Cafe"}}]}"#.utf8))
        }
        let switching = GooglePlacesService(proxy: .signedIn("user.jwt"), session: stubbedSession(), gated: false,
                                            beforeCaching: { AccountSession.advance() })
        do {
            _ = try await switching.details(placeID: placeID)
            XCTFail("the account changed before it was handed back")
        } catch is CancellationError {}
        let center = CLLocationCoordinate2D(latitude: Double.random(in: 10...60), longitude: Double.random(in: 10...60))
        do {
            _ = try await switching.searchNearby(includedTypes: ["cafe"], coordinate: center)
            XCTFail("the account changed before it was handed back")
        } catch is CancellationError {}

        let plain = GooglePlacesService(proxy: .signedIn("user.jwt"), session: stubbedSession(), gated: false)
        let before = seen.values.count
        _ = try await plain.details(placeID: placeID)
        _ = try await plain.searchNearby(includedTypes: ["cafe"], coordinate: center)
        XCTAssertEqual(seen.values.count, before + 2, "nothing was cached: both are fetched again")

        // Control: with no account change the same calls are cached.
        let after = seen.values.count
        _ = try await plain.details(placeID: placeID)
        _ = try await plain.searchNearby(includedTypes: ["cafe"], coordinate: center)
        XCTAssertEqual(seen.values.count, after, "cached once the account stayed the same")
    }

    /// Two screens asking for the same place share one request, but never across an account
    /// change: a lookup A started, still in flight when B's account opens, isn't shared with B
    /// (B makes its own request and gets its own answer), and A's caller gets nothing back.
    func testInFlightLookupsAreNeverSharedAcrossAnAccountChange() async throws {
        let placeID = "ChIJinflight" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let center = CLLocationCoordinate2D(latitude: Double.random(in: 10...60), longitude: Double.random(in: 10...60))
        let seen = Seen()
        StubbedURLProtocol.handler = { request in
            seen.append(request.url?.path() ?? "")
            let who = seen.values.count % 2 == 1 ? "A" : "B"
            if request.url?.path().hasSuffix("/places/details") == true {
                return (200, Data(#"{"id":"\#(placeID)","displayName":{"text":"\#(who)"}}"#.utf8))
            }
            return (200, Data(#"{"places":[{"id":"\#(placeID)","displayName":{"text":"\#(who)"}}]}"#.utf8))
        }
        let gate = Gate()
        let asA = GooglePlacesService(proxy: .signedIn("a.jwt"), session: stubbedSession(), gated: false,
                                      beforeCaching: { await gate.wait() })
        let asB = GooglePlacesService(proxy: .signedIn("b.jwt"), session: stubbedSession(), gated: false)

        // Place details.
        let a = Task { try await asA.details(placeID: placeID) }
        for _ in 0..<5000 where !(await gate.entered) { await Task.yield() }
        AccountSession.advance()
        let b = try await asB.details(placeID: placeID)
        XCTAssertEqual(b.displayName?.text, "B", "B's own request, not A's flight")
        await gate.release()
        do {
            _ = try await a.value
            XCTFail("A's lookup finished after the change: nothing handed back")
        } catch is CancellationError {}
        XCTAssertEqual(seen.values.count, 2)

        // Nearby lists.
        let gate2 = Gate()
        let nearbyA = GooglePlacesService(proxy: .signedIn("a.jwt"), session: stubbedSession(), gated: false,
                                          beforeCaching: { await gate2.wait() })
        let shelfA = Task { try await nearbyA.searchNearby(includedTypes: ["cafe"], coordinate: center) }
        for _ in 0..<5000 where !(await gate2.entered) { await Task.yield() }
        AccountSession.advance()
        let shelfB = try await asB.searchNearby(includedTypes: ["cafe"], coordinate: center)
        XCTAssertEqual(shelfB.first?.displayName?.text, "B")
        await gate2.release()
        do {
            _ = try await shelfA.value
            XCTFail("A's list isn't handed back after the change")
        } catch is CancellationError {}
        XCTAssertEqual(seen.values.count, 4)
    }

    /// Name resolution and review enrichment check the account again after their cache write:
    /// a change while they finish hands nothing back. And a cached card isn't served across a
    /// change: the next lookup goes to the network.
    func testNameResolutionReviewsAndCacheHitsStayWithinOneAccount() async throws {
        let placeID = "ChIJresolve" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let seen = Seen()
        StubbedURLProtocol.handler = { request in
            let path = request.url?.path() ?? ""
            seen.append(path)
            if path.hasSuffix("/places/textsearch") { return (200, Data(#"{"places":[{"id":"\#(placeID)"}]}"#.utf8)) }
            return (200, Data(#"{"id":"\#(placeID)","displayName":{"text":"Cafe"},"reviews":[]}"#.utf8))
        }
        // The hook runs at each cache write; the second is name resolution's own (the first is
        // the details lookup inside it).
        let writes = Box(0)
        let switchingOnSecond = GooglePlacesService(proxy: .signedIn("a.jwt"), session: stubbedSession(), gated: false,
                                                    beforeCaching: { writes.value += 1; if writes.value == 2 { AccountSession.advance() } })
        let name = "Cafe \(UUID().uuidString.prefix(8))"
        let center = CLLocationCoordinate2D(latitude: Double.random(in: 10...60), longitude: Double.random(in: 10...60))
        do {
            _ = try await switchingOnSecond.details(name: name, coordinate: center)
            XCTFail("the account changed before the resolved place was handed back")
        } catch is CancellationError {}

        let place = try JSONDecoder().decode(DetailedPlace.self, from: Data(#"{"id":"\#(placeID)","googleMapsUri":"https://maps.google.com/?cid=1"}"#.utf8))
        let switching = GooglePlacesService(proxy: .signedIn("a.jwt"), session: stubbedSession(), gated: false,
                                            beforeCaching: { AccountSession.advance() })
        do {
            _ = try await switching.reviews(for: place)
            XCTFail("the account changed before the reviews were handed back")
        } catch is CancellationError {}

        // Cached under one account, then the account changes: fetched again, not served.
        let plain = GooglePlacesService(proxy: .signedIn("b.jwt"), session: stubbedSession(), gated: false)
        let otherID = "ChIJcachehit" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        StubbedURLProtocol.handler = { request in
            seen.append(request.url?.path() ?? "")
            return (200, Data(#"{"id":"\#(otherID)","displayName":{"text":"Cafe"}}"#.utf8))
        }
        _ = try await plain.details(placeID: otherID)
        var count = seen.values.count
        _ = try await plain.details(placeID: otherID)
        XCTAssertEqual(seen.values.count, count, "cached within the account")
        AccountSession.advance()
        count = seen.values.count
        _ = try await plain.details(placeID: otherID)
        XCTAssertEqual(seen.values.count, count + 1, "not served across the change")
    }

    func testOverBudgetPausesThatAPIAndDegrades() async {
        StubbedURLProtocol.handler = { _ in (429, Data(#"{"error":"Google features are paused for today"}"#.utf8)) }
        do {
            _ = try await GoogleProxy.test.send(.routes(.init(mode: .transit, origin: .init(latitude: 1, longitude: 1),
                                                              destination: .init(latitude: 2, longitude: 2),
                                                              fieldMask: "routes.duration", alternatives: true)),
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

    func testTooManyBikeStopsAreRefusedNotDropped() async throws {
        let a = CLLocationCoordinate2D(latitude: 40.7, longitude: -74), b = CLLocationCoordinate2D(latitude: 40.8, longitude: -73.9)
        let ten = Array(repeating: a, count: GoogleProxy.maxIntermediates)
        let ok = try GoogleProxy.test.request(for: .routes(.init(mode: .bicycle, origin: a, destination: b, stops: ten,
                                                                  fieldMask: "routes.duration", alternatives: false)), bearer: nil)
        XCTAssertEqual((try body(ok)["intermediates"] as? [Any])?.count, 10)
        XCTAssertThrowsError(try GoogleProxy.test.request(for: .routes(.init(mode: .bicycle, origin: a, destination: b, stops: ten + [a],
                                                                              fieldMask: "routes.duration", alternatives: false)), bearer: nil)) { error in
            XCTAssertEqual(error as? GoogleProxyError, .tooManyStops(10))
        }
        let service = GoogleBicycleService(proxy: .test, session: stubbedSession(), gated: false)
        StubbedURLProtocol.handler = { _ in XCTFail("no request for a route that would skip stops"); return (200, Data()) }
        do {
            _ = try await service.routes(from: a, to: b, stops: ten + [a])
            XCTFail("expected tooManyStops")
        } catch BicycleRoutingError.tooManyStops(let max) {
            XCTAssertEqual(max, 10)
        }
    }

    func testAnonymousBudgetsPauseOnlySignedOutCalls() throws {
        let alice = "aaaaaaaa-1111-4222-8333-444455556666", bob = "bbbbbbbb-1111-4222-8333-444455556666"
        func refuse(_ limit: String?, kind: GoogleCallGate.Kind, user: String? = nil) {
            GoogleCallGate.resetPauses()
            let http = HTTPURLResponse(url: GoogleProxy.test.baseURL, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": "600"])!
            let body = limit.map { Data(#"{"error":"daily budget","limit":"\#($0)"}"#.utf8) } ?? Data()
            XCTAssertThrowsError(try GoogleProxy.check(http, api: kind.api, kind: kind, user: user, body: body))
        }

        // anonx: just that kind of call, just signed out; a signed-in call still goes.
        refuse("anonx", kind: .details)
        XCTAssertTrue(GoogleCallGate.isPaused(.details, user: nil))
        XCTAssertFalse(GoogleCallGate.isPaused(.nearby, user: nil), "cheap calls carry on")
        XCTAssertFalse(GoogleCallGate.isPaused(.photo, user: nil))
        XCTAssertFalse(GoogleCallGate.isPaused(.details, user: alice))
        XCTAssertFalse(GoogleCallGate.isPaused(.places))
        XCTAssertTrue(GoogleCallGate.signingInWouldLift(.details))

        // anon: every signed-out call to that API.
        refuse("anon", kind: .photo)
        XCTAssertTrue(GoogleCallGate.isPaused(.details, user: nil))
        XCTAssertTrue(GoogleCallGate.isPaused(.nearby, user: nil))
        XCTAssertFalse(GoogleCallGate.isPaused(.transitRoute, user: nil), "Routes is its own API")
        XCTAssertFalse(GoogleCallGate.isPaused(.nearby, user: alice))

        // user: that account's own budget; another account and signed out still go.
        refuse("user", kind: .details, user: alice)
        XCTAssertTrue(GoogleCallGate.isPaused(.nearby, user: alice))
        XCTAssertFalse(GoogleCallGate.isPaused(.nearby, user: bob), "one account's budget doesn't hold back another")
        XCTAssertFalse(GoogleCallGate.isPaused(.nearby, user: nil))
        XCTAssertFalse(GoogleCallGate.signingInWouldLift(.nearby))

        // global, ip, install and per-minute caps: everyone.
        for limit in ["global", "ip", "install", nil] {
            refuse(limit, kind: .details)
            XCTAssertTrue(GoogleCallGate.isPaused(.places), limit ?? "rate")
            XCTAssertTrue(GoogleCallGate.isPaused(.nearby, user: alice), limit ?? "rate")
            XCTAssertFalse(GoogleCallGate.signingInWouldLift(.nearby))
        }
        XCTAssertEqual(GoogleProxy.limitName(in: Data(#"{"limit":"anonx"}"#.utf8)), "anonx")
        XCTAssertNil(GoogleProxy.limitName(in: Data("not json".utf8)))
    }

    func testTheCallerIsTheTokensSubject() {
        func jwt(_ claims: String) -> String {
            let payload = Data(claims.utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "eyJhbGciOiJIUzI1NiJ9.\(payload).c2ln"
        }
        XCTAssertEqual(GoogleProxy.caller(of: jwt(#"{"sub":"AAAAAAAA-1111-4222-8333-444455556666","role":"authenticated"}"#)),
                       "aaaaaaaa-1111-4222-8333-444455556666")
        XCTAssertEqual(GoogleProxy.caller(of: "not-a-jwt"), "unknown")
        XCTAssertEqual(GoogleProxy.caller(of: jwt(#"{"role":"anon"}"#)), "unknown")
    }

    func testAnExpiredSessionsRefusalCountsAsSignedOut() async throws {
        StubbedURLProtocol.handler = { request in
            request.value(forHTTPHeaderField: "Authorization") == "Bearer stale.jwt"
                ? (401, Data())
                : (429, Data(#"{"limit":"anonx"}"#.utf8))
        }
        do {
            _ = try await GoogleProxy.signedIn("stale.jwt").send(.placeDetails(id: "ChIJabcdefghij", fieldMask: "id"), kind: .details,
                                                                  gated: false, session: stubbedSession())
            XCTFail("expected .disabled")
        } catch GooglePlacesError.disabled {}
        XCTAssertTrue(GoogleCallGate.isPaused(.details, user: nil), "the retry went anonymous, so the anonymous allowance ran out")
        XCTAssertFalse(GoogleCallGate.isPaused(.details, user: "unknown"))
    }

    func testAnExpiredSessionIsNotRetriedIntoAPausedAllowance() async throws {
        GoogleCallGate.reportQuotaExceeded(.places, kind: .details, limit: "anonx", retryAfter: 600)
        var anonymous = 0
        StubbedURLProtocol.handler = { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer stale.jwt" { return (401, Data()) }
            anonymous += 1
            return (200, Data("{}".utf8))
        }
        do {
            _ = try await GoogleProxy.signedIn("stale.jwt").send(.placeDetails(id: "ChIJabcdefghij", fieldMask: "id"), kind: .details,
                                                                  gated: false, session: stubbedSession())
            XCTFail("expected .disabled")
        } catch GooglePlacesError.disabled {}
        XCTAssertEqual(anonymous, 0, "the signed-out allowance is paused: no anonymous retry")
    }

    func testRetryAfterIsClamped() {
        XCTAssertEqual(GoogleCallGate.pauseDuration(5), 60)
        XCTAssertEqual(GoogleCallGate.pauseDuration(3600), 3600)
        XCTAssertEqual(GoogleCallGate.pauseDuration(9_999_999), 24 * 3600)
        XCTAssertEqual(GoogleCallGate.pauseDuration(.infinity), GoogleCallGate.quotaBackoff)
    }

    func testPlaceLookupIsIdOnlySearchThenDetailsAndKeepsTheMatchCheck() async throws {
        let seen = Seen()
        let id = "far-\(UUID().uuidString)"
        StubbedURLProtocol.handler = { request in
            let path = request.url?.path() ?? ""
            seen.append(path)
            if path.hasSuffix("/places/textsearch") { return (200, Data(#"{"places":[{"id":"\#(id)"}]}"#.utf8)) }
            return (200, Data(#"{"id":"\#(id)","displayName":{"text":"Somewhere Else"},"location":{"latitude":41.5,"longitude":-73.0}}"#.utf8))
        }
        let service = GooglePlacesService(proxy: .test, session: stubbedSession(), gated: false)
        do {
            _ = try await service.details(name: "Joe's Pizza \(UUID().uuidString)", coordinate: .init(latitude: 40.7, longitude: -73.9))
            XCTFail("a place 100 km away is not a match")
        } catch GooglePlacesError.noMatch {}
        XCTAssertEqual(seen.values, ["/functions/v1/google/places/textsearch", "/functions/v1/google/places/details"])
    }

    func testInstallIdentityIsStable() {
        let defaults = UserDefaults(suiteName: "InstallIdentityTests-\(UUID().uuidString)")!
        let first = InstallIdentity.id(in: defaults)
        XCTAssertEqual(InstallIdentity.id(in: defaults), first)
    }

    /// Share Install Count off: proxy calls carry no `x-kova-install`, and no id is made for them.
    func testShareInstallCountOffSendsNoInstallHeaderAndMakesNoID() throws {
        // The closure is @Sendable, so it captures the suite's name and opens the same store.
        let suite = "InstallIdentityTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(false, forKey: Preferences.sharesUsageCountKey)
        let proxy = GoogleProxy(baseURL: GoogleProxy.test.baseURL, anonKey: "anon-key", accessToken: { nil },
                                installID: { InstallIdentity.proxyID(in: UserDefaults(suiteName: suite)!) })
        let request = try proxy.request(for: .placeDetails(id: "ChIJabcdefgh", fieldMask: "id"), bearer: nil)
        XCTAssertNil(request.value(forHTTPHeaderField: "x-kova-install"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-kova-platform"), "ios", "the call itself still goes")
        XCTAssertNil(defaults.string(forKey: InstallIdentity.key), "no install id was made for it")
    }

    func testShareInstallCountOnSendsTheInstallsOwnID() throws {
        // The closure is @Sendable, so it captures the suite's name and opens the same store.
        let suite = "InstallIdentityTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.set(true, forKey: Preferences.sharesUsageCountKey)
        let proxy = GoogleProxy(baseURL: GoogleProxy.test.baseURL, anonKey: "anon-key", accessToken: { nil },
                                installID: { InstallIdentity.proxyID(in: UserDefaults(suiteName: suite)!) })
        let request = try proxy.request(for: .placeDetails(id: "ChIJabcdefgh", fieldMask: "id"), bearer: nil)
        let sent = try XCTUnwrap(request.value(forHTTPHeaderField: "x-kova-install"))
        XCTAssertEqual(sent, InstallIdentity.id(in: defaults).uuidString.lowercased())

        // Turned off later: the next request carries none.
        defaults.set(false, forKey: Preferences.sharesUsageCountKey)
        let next = try proxy.request(for: .placeDetails(id: "ChIJabcdefgh", fieldMask: "id"), bearer: nil)
        XCTAssertNil(next.value(forHTTPHeaderField: "x-kova-install"))
    }

    /// Never set, the switch is on (the default), as in a fresh install.
    func testShareInstallCountDefaultsOnForTheProxy() {
        let defaults = UserDefaults(suiteName: "InstallIdentityTests-\(UUID().uuidString)")!
        XCTAssertNotNil(InstallIdentity.proxyID(in: defaults))
    }

    // MARK: Helpers

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
    }

    @MainActor
    func testEarlyScrollKeepsFullStopDetails() async throws {
        let id = "ChIJstop" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let seen = Seen()
        StubbedURLProtocol.handler = { request in
            seen.append(request.url?.path() ?? "")
            return (200, Data(#"{"id":"\#(id)","rating":4.8,"googleMapsUri":"https://example.org","reviews":[]}"#.utf8))
        }
        let service = GooglePlacesService(proxy: .test, session: stubbedSession(), gated: false)
        let model = PlaceDetailViewModel(googleService: service)
        let nearby = try JSONDecoder().decode(DetailedPlace.self, from: Data(#"{"id":"\#(id)","userRatingCount":10}"#.utf8))
        model.adopt(nearby)
        let pending = try XCTUnwrap(model.loadReviews())
        await pending.value
        XCTAssertEqual(seen.values.count, 1)
        XCTAssertEqual(model.place?.rating, 4.8)
        XCTAssertEqual(model.place?.reviews?.count, 0)
    }

    private func stopFixture(full: Bool = false) throws -> DetailedPlace {
        let id = "ChIJstop" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let uri = full ? #","googleMapsUri":"https://example.org""# : ""
        return try JSONDecoder().decode(DetailedPlace.self, from: Data(#"{"id":"\#(id)","userRatingCount":10\#(uri)}"#.utf8))
    }

    @MainActor
    func testFailedStopDetailsRetryAfterSuccessfulReviews() async throws {
        let nearby = try stopFixture()
        let id = nearby.id
        let seen = Seen()
        StubbedURLProtocol.handler = { _ in
            seen.append(id)
            switch seen.values.count {
            case 1: return (503, Data())
            case 2: return (200, Data(#"{"reviews":[]}"#.utf8))
            default:
                return (200, Data(#"{"id":"\#(id)","rating":4.8,"currentOpeningHours":{"openNow":true},"internationalPhoneNumber":"+1 212 555 0100","googleMapsUri":"https://example.org"}"#.utf8))
            }
        }
        let service = GooglePlacesService(proxy: .test, session: stubbedSession(), gated: false)
        let model = PlaceDetailViewModel(googleService: service)
        model.adopt(nearby)
        let queued = try XCTUnwrap(model.loadReviews())
        await queued.value
        XCTAssertEqual(seen.values.count, 1)
        // Even a separate caller that succeeds with reviews can't seed the ID cache.
        let reviewed = try await service.reviews(for: nearby)
        XCTAssertEqual(reviewed.reviews?.count, 0)
        model.adopt(nearby)
        let retry = try XCTUnwrap(model.loadReviews())
        await retry.value
        XCTAssertEqual(seen.values.count, 3)
        XCTAssertEqual(model.place?.rating, 4.8)
        XCTAssertEqual(model.place?.currentOpeningHours?.openNow, true)
        XCTAssertEqual(model.place?.internationalPhoneNumber, "+1 212 555 0100")
    }

    func testSparseReviewsCannotReplaceCachedDetails() async throws {
        let nearby = try stopFixture()
        let id = nearby.id
        let seen = Seen()
        StubbedURLProtocol.handler = { _ in
            seen.append(id)
            if seen.values.count == 1 {
                return (200, Data(#"{"id":"\#(id)","rating":4.8,"googleMapsUri":"https://example.org"}"#.utf8))
            }
            return (200, Data(#"{"reviews":[]}"#.utf8))
        }
        let service = GooglePlacesService(proxy: .test, session: stubbedSession(), gated: false)
        _ = try await service.details(placeID: id)
        _ = try await service.reviews(for: nearby)
        let cached = try await service.details(placeID: id)
        XCTAssertEqual(cached.rating, 4.8)
        XCTAssertEqual(seen.values.count, 2)
    }

    @MainActor
    func testCancelledReviewsCannotClearNewSelectionTask() async throws {
        let first = try stopFixture(full: true)
        let second = try stopFixture(full: true)
        let oldGate = Gate(), newGate = Gate()
        let seen = Seen()
        StubbedURLProtocol.handler = { _ in
            seen.append("reviews")
            return (200, Data(#"{"reviews":[]}"#.utf8))
        }
        let service = GooglePlacesService(proxy: .test, session: stubbedSession(), gated: false,
                                          beforeCaching: {
            if seen.values.count == 1 { await oldGate.wait() }
            else { await newGate.wait() }
        })
        let model = PlaceDetailViewModel(googleService: service)
        model.adopt(first)
        let old = try XCTUnwrap(model.loadReviews())
        await oldGate.waitForEntry()
        model.adopt(second)
        let current = try XCTUnwrap(model.loadReviews())
        await newGate.waitForEntry()
        await oldGate.release()
        await old.value
        XCTAssertEqual(model.loadReviews(), current)
        await newGate.release()
        await current.value
        XCTAssertEqual(model.place?.id, second.id)
        XCTAssertEqual(model.place?.reviews?.count, 0)
        let cached = try await service.details(placeID: second.id)
        XCTAssertEqual(cached.id, second.id)
        XCTAssertEqual(seen.values.count, 2)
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

/// Parks a caller until released.
private actor Gate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var isOpen = false
    private(set) var entered = false

    func waitForEntry() async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !entered && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(entered)
    }

    func wait() async {
        guard !isOpen else { return }
        entered = true
        await withCheckedContinuation { waiter = $0 }
    }

    func release() {
        isOpen = true
        waiter?.resume()
        waiter = nil
    }
}
