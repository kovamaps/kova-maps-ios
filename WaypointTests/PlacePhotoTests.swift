import CoreLocation
import Synchronization
import UIKit
import XCTest
@testable import Waypoint

/// Cover photos through the shared cached endpoint (`PlacePhotoLoader`), with every request
/// answered by a stub: nothing here reaches the network, and the test host's guard would fail
/// the test if it did.
final class PlacePhotoTests: XCTestCase {
    // MARK: - Stubs

    /// Records requests and answers them from a script, by URL path.
    final class Network: Sendable {
        struct Reply: Sendable { var status: Int; var body: Data; var headers: [String: String] = [:] }
        private let state = Mutex<(requests: [URLRequest], replies: [String: [Reply]])>(([], [:]))
        /// Errors to throw for URLs containing a key, instead of answering.
        private let errors = Mutex<[String: URLError.Code]>([:])
        func fail(_ pathPart: String, _ code: URLError.Code) { errors.withLock { $0[pathPart] = code } }

        func reply(_ pathPart: String, _ replies: Reply...) {
            state.withLock { $0.replies[pathPart, default: []] += replies }
        }

        var requests: [URLRequest] { state.withLock { $0.requests } }
        func count(_ pathPart: String) -> Int { requests.filter { $0.url!.absoluteString.contains(pathPart) }.count }

        func send(_ request: URLRequest) throws -> (Data, URLResponse) {
            let url = request.url!
            if let code = errors.withLock({ e in e.first { url.absoluteString.contains($0.key) }?.value }) {
                state.withLock { $0.requests.append(request) }
                throw URLError(code)
            }
            let reply: Reply? = state.withLock { s in
                s.requests.append(request)
                guard let key = s.replies.keys.sorted(by: { $0.count > $1.count }).first(where: { url.absoluteString.contains($0) }),
                      var queue = s.replies[key], !queue.isEmpty else { return nil }
                // The last scripted reply repeats.
                let next = queue.count > 1 ? queue.removeFirst() : queue[0]
                s.replies[key] = queue
                return next
            }
            guard let reply else { throw URLError(.cannotConnectToHost) }
            return (reply.body, HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: reply.headers)!)
        }
    }

    /// A spend gate with a budget, counting what is spent and given back.
    final class Gate: Sendable {
        private let state = Mutex<(spent: [GoogleCallGate.Kind: Int], refunded: [GoogleCallGate.Kind: Int])>(([:], [:]))
        let allowed: Bool
        let photoBudget: Int
        let fallbackBudget: Int
        init(allowed: Bool = true, photoBudget: Int = .max, fallbackBudget: Int = .max) {
            self.allowed = allowed; self.photoBudget = photoBudget; self.fallbackBudget = fallbackBudget
        }

        func used(_ kind: GoogleCallGate.Kind) -> Int { state.withLock { ($0.spent[kind] ?? 0) - ($0.refunded[kind] ?? 0) } }
        func spent(_ kind: GoogleCallGate.Kind) -> Int { state.withLock { $0.spent[kind] ?? 0 } }
        func refunded(_ kind: GoogleCallGate.Kind) -> Int { state.withLock { $0.refunded[kind] ?? 0 } }

        func spend(_ kind: GoogleCallGate.Kind) throws -> GoogleCallGate.Reservation {
            guard allowed else { throw GooglePlacesError.disabled }
            try state.withLock { s in
                let used = (s.spent[kind] ?? 0) - (s.refunded[kind] ?? 0)
                if kind == .photo, used >= photoBudget { throw GooglePlacesError.disabled }
                if kind == .photoFallback, used >= fallbackBudget { throw GooglePlacesError.disabled }
                s.spent[kind, default: 0] += 1
            }
            return GoogleCallGate.Reservation(kind: kind, day: "today")
        }
        func refund(_ r: GoogleCallGate.Reservation) { state.withLock { $0.refunded[r.kind, default: 0] += 1 } }
    }

    /// Holds the first request whose URL contains `pathPart` until `release()`; later ones pass.
    final class Hold: Sendable {
        let pathPart: String
        private let state = Mutex<(taken: Bool, released: Bool, waiting: CheckedContinuation<Void, Never>?)>((false, false, nil))
        init(_ pathPart: String) { self.pathPart = pathPart }

        func pass(_ request: URLRequest) async {
            guard request.url!.absoluteString.contains(pathPart) else { return }
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let goOn = state.withLock { s -> Bool in
                    if s.taken || s.released { return true }
                    s.taken = true
                    s.waiting = continuation
                    return false
                }
                if goOn { continuation.resume() }
            }
        }

        var isHolding: Bool { state.withLock { $0.waiting != nil } }

        func release() {
            let waiting = state.withLock { s -> CheckedContinuation<Void, Never>? in
                s.released = true
                defer { s.waiting = nil }
                return s.waiting
            }
            waiting?.resume()
        }
    }

    func waitUntil(_ condition: @escaping @Sendable () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(3)
        while !condition(), clock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        let met = condition()
        XCTAssertTrue(met)
    }

    /// The phone's photo cache, in memory.
    final class Cache: Sendable {
        private let state = Mutex<[URL: UIImage]>([:])
        func put(_ url: URL) { state.withLock { $0[url] = PlacePhotoTests.image() } }
        func has(_ url: URL) -> Bool { state.withLock { $0[url] != nil } }
        func get(_ url: URL) -> UIImage? { state.withLock { $0[url] } }
        private let ages = Mutex<[URL: TimeInterval]>([:])
        func maxAge(_ url: URL) -> TimeInterval? { ages.withLock { $0[url] } }
        func store(_ image: UIImage, _ url: URL, maxAge: TimeInterval? = nil) -> UIImage {
            state.withLock { $0[url] = image }
            if let maxAge { ages.withLock { $0[url] = maxAge } }
            return image
        }
    }

    static func image() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2)).image { ctx in
            UIColor.red.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        }
    }

    static let png = image().pngData()!

    let network = Network()
    let cache = Cache()

    /// The endpoint is on here (most tests are about it); it is off by default in the app.
    func makeLoader(gate: Gate = Gate(), config: RemoteConfig.GoogleSpend = .init(photoEndpoint: true),
                    ids: PlaceIDStore = PlaceIDStore(fileName: nil),
                    cardMatch: (@Sendable (String, CLLocationCoordinate2D) async -> (id: String, photoName: String?)?)? = nil,
                    hold: Hold? = nil,
                    caller: GoogleProxy.Caller? = nil,
                    beforeStore: @escaping @Sendable () -> Void = {},
                    now: @escaping @Sendable () -> Date = { Date() }) -> PlacePhotoLoader {
        let network = network, cache = cache
        return PlacePhotoLoader(.init(
            send: { request in
                await hold?.pass(request)
                return try network.send(request)
            },
            spend: { kind, _ in try gate.spend(kind) },
            refund: { gate.refund($0) },
            check: Self.check,
            config: { config },
            proxy: Self.proxy,
            caller: { caller },
            cachedImage: { cache.get($0) },
            generation: { 0 },
            store: { _, image, url, _, maxAge, started in
                beforeStore()
                guard AccountSession.generation == started else { return image }
                return cache.store(image, url, maxAge: maxAge)
            },
            ids: ids,
            cardMatch: cardMatch ?? { _, _ in nil },
            now: now))
    }

    /// Kova's proxy on a stub project; every Google request goes to it.
    static let proxy = GoogleProxy(baseURL: URL(string: "https://proj.supabase.co/functions/v1/google")!, anonKey: "anon-key",
                                   accessToken: { nil }, installID: { "install" })

    /// `GoogleProxy.check`'s mapping without its pauses (shared state other tests read).
    static let check: @Sendable (HTTPURLResponse, GoogleCallGate.Kind, String?, Data) throws -> Void = { http, _, _, _ in
        if [401, 429, 503].contains(http.statusCode) { throw GooglePlacesError.disabled }
        throw GooglePlacesError.requestFailed(http.statusCode)
    }

    let placeID = "ChIJN1t_tDeuEmsRUsoyG83frY4"
    var placeURL: URL { PlacePhoto.url(placeID: placeID, photoName: "places/\(placeID)/photos/p1", maxWidthPx: 200)! }
    let endpoint = "/functions/v1/google/places/photo-cached"
    let googleMedia = "/places/photo?"

    // MARK: - URLs

    func testGooglePlaceWithPhotosUsesItsIDAndFirstPhoto() throws {
        let place = DetailedPlace.stub(id: placeID, photos: ["places/x/photos/1", "places/x/photos/2"])
        let url = try XCTUnwrap(PlacePhoto.url(for: place, maxWidthPx: 600))
        XCTAssertEqual(PlacePhoto.source(of: url), .place(id: placeID, photoName: "places/x/photos/1", width: 800))
    }

    func testGooglePlaceWithoutPhotosAsksNothing() {
        XCTAssertNil(PlacePhoto.url(for: .stub(id: placeID, photos: [], googleMapsUri: "https://maps.google.com/?cid=1"), maxWidthPx: 400))
    }

    func testAppleResultIsMatchedByNameAndPosition() throws {
        let place = DetailedPlace.stub(id: "Joe's Pizza", name: "Joe's Pizza", photos: nil, location: (40.73061, -73.98944))
        let url = try XCTUnwrap(PlacePhoto.url(for: place, maxWidthPx: 200))
        XCTAssertEqual(PlacePhoto.source(of: url), .match(name: "Joe's Pizza", latitude: 40.7306, longitude: -73.9894,
                                                          spanMetres: PlacePhoto.defaultMatchSpan, width: 400))
    }

    func testOnlyTheTwoEndpointWidthsExist() {
        XCTAssertEqual([100, 200, 400, 401, 600, 900, 1600].map(PlacePhoto.width(for:)), [400, 400, 400, 800, 800, 800, 800])
    }

    func testGoogleIDHeuristic() {
        XCTAssertTrue(PlacePhoto.looksLikeGooglePlaceID("ChIJN1t_tDeuEmsRUsoyG83frY4"))
        XCTAssertFalse(PlacePhoto.looksLikeGooglePlaceID("Starbucks"))
        XCTAssertFalse(PlacePhoto.looksLikeGooglePlaceID("Joe's Pizza on Carmine Street"))
        XCTAssertFalse(PlacePhoto.looksLikeGooglePlaceID(UUID().uuidString))
    }

    // MARK: - Cache hits cost nothing

    func testPhoneCacheHitSendsNothingAndSpendsNothing() async {
        let gate = Gate()
        cache.put(PlacePhoto.cacheURL(placeID: placeID, width: 400)!)
        let image = await makeLoader(gate: gate).load(placeURL)
        XCTAssertNotNil(image)
        XCTAssertTrue(network.requests.isEmpty)
        XCTAssertEqual(gate.spent(.photo), 0, "a cached photo never counts against the budget")
    }

    func testLargerCachedCopyServesASmallerRequest() async {
        cache.put(PlacePhoto.cacheURL(placeID: placeID, width: 800)!)
        let image = await makeLoader().load(placeURL)
        XCTAssertNotNil(image)
        XCTAssertTrue(network.requests.isEmpty)
    }

    func testThePlaceCardsDirectCopyIsReused() async throws {
        cache.put(try XCTUnwrap(PlacePhotoLoader.directURL(photoName: "places/\(placeID)/photos/p1", width: 1600, proxy: Self.proxy)))
        let image = await makeLoader().load(placeURL)
        XCTAssertNotNil(image)
        XCTAssertTrue(network.requests.isEmpty)
    }

    func testSmallerCachedCopyDoesNotServeALargerRequest() async {
        cache.put(PlacePhoto.cacheURL(placeID: placeID, width: 400)!)
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let large = PlacePhoto.url(placeID: placeID, photoName: nil, maxWidthPx: 800)!
        _ = await makeLoader().load(large)
        XCTAssertEqual(network.count(endpoint), 1)
    }

    // MARK: - Cache miss: the shared endpoint

    func testMissReadsThroughTheEndpointAndCachesIt() async throws {
        let gate = Gate()
        network.reply(endpoint, .init(status: 200, body: Self.png, headers: ["X-Kova-Cache": "miss"]))
        let loader = makeLoader(gate: gate)
        let image = await loader.load(placeURL)
        XCTAssertNotNil(image)
        let request = try XCTUnwrap(network.requests.first)
        let components = try XCTUnwrap(URLComponents(url: request.url!, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.host, "proj.supabase.co")
        XCTAssertEqual(components.path, endpoint)
        XCTAssertEqual(components.queryItems, [URLQueryItem(name: "place", value: placeID), URLQueryItem(name: "w", value: "400")])
        XCTAssertEqual(request.value(forHTTPHeaderField: "apikey"), "anon-key")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Goog-Api-Key"), "the Google key never goes to the endpoint")
        XCTAssertTrue(cache.has(PlacePhoto.cacheURL(placeID: placeID, width: 400)!))
        XCTAssertEqual(gate.used(.photo), 1)
        // Second time: from the phone.
        _ = await loader.load(placeURL)
        XCTAssertEqual(network.requests.count, 1)
    }

    func testServerCacheHitIsNotCounted() async {
        let gate = Gate()
        network.reply(endpoint, .init(status: 200, body: Self.png, headers: ["X-Kova-Cache": "HIT"]))
        _ = await makeLoader(gate: gate).load(placeURL)
        XCTAssertEqual(gate.used(.photo), 0)
    }

    func testEndpointFailureFallsBackToGoogleWhenAllowed() async throws {
        let gate = Gate()
        network.reply(endpoint, .init(status: 502, body: Data()))
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let image = await makeLoader(gate: gate).load(placeURL)
        XCTAssertNotNil(image)
        XCTAssertEqual(network.count(endpoint), 1)
        let direct = try XCTUnwrap(network.requests.last)
        XCTAssertEqual(direct.url?.absoluteString,
                       "https://proj.supabase.co/functions/v1/google/places/photo?name=places/\(placeID)/photos/p1&maxWidth=400")
        XCTAssertNil(direct.value(forHTTPHeaderField: "X-Goog-Api-Key"), "the app holds no Google key")
        XCTAssertEqual(direct.value(forHTTPHeaderField: "apikey"), "anon-key", "the proxy's own headers")
        XCTAssertEqual(direct.value(forHTTPHeaderField: "x-kova-platform"), "ios")
        XCTAssertEqual(gate.used(.photo), 1, "the 5xx's kept spend pays for the fallback: one photo, counted once")
        XCTAssertEqual(gate.used(.photoFallback), 1, "and the fallback draws on its small cap")
    }

    func testFallbackFlagOffShowsNothingRatherThanCallingGoogle() async {
        network.reply(endpoint, .init(status: 502, body: Data()))
        let image = await makeLoader(config: .init(photoEndpoint: true, photoDirectFallback: false)).load(placeURL)
        XCTAssertNil(image)
        XCTAssertEqual(network.count(googleMedia), 0)
    }

    func testEndpointOffGoesStraightToGoogle() async {
        let gate = Gate(fallbackBudget: 0)
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let image = await makeLoader(gate: gate, config: .init(photoEndpoint: false)).load(placeURL)
        XCTAssertNotNil(image)
        XCTAssertEqual(network.count(endpoint), 0)
        XCTAssertEqual(network.count("/places/photo?"), 1)
        XCTAssertEqual(gate.used(.photo), 1)
        XCTAssertEqual(gate.used(.photoFallback), 0, "the fallback cap only limits fallback after an endpoint failure")
    }

    func testPrefetchOnlyWarmsTheFreeLookup() async throws {
        network.reply("/places/textsearch", .init(status: 200, body: Data(#"{"places":[{"id":"\#(placeID)"}]}"#.utf8)))
        network.reply(endpoint, .init(status: 200, body: Self.png))
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let loader = makeLoader()
        await loader.warm(try XCTUnwrap(PlacePhoto.url(matching: "Joe's", at: .init(latitude: 40.7, longitude: -74), maxWidthPx: 200)))
        await loader.warm(placeURL)
        XCTAssertEqual(network.count("/places/textsearch"), 1)
        XCTAssertEqual(network.count(endpoint) + network.count("/places/photo?"), 0, "no photo is bought for a row not yet seen")
    }

    func testAGoogleRefusalHandsTheFallbackSlotBack() async {
        let gate = Gate()
        network.reply(endpoint, .init(status: 502, body: Data()))
        network.reply("/places/photo?", .init(status: 403, body: Data()))
        _ = await makeLoader(gate: gate).load(placeURL)
        XCTAssertEqual(gate.used(.photoFallback), 0, "a misconfigured key can't use up the fallback cap")
    }

    func testANoPhotoAnswerLastsAsLongAsTheServerSays() async {
        let ids = PlaceIDStore(fileName: nil)
        network.reply(endpoint, .init(status: 404, body: Data(), headers: ["Cache-Control": "max-age=60"]))
        _ = await makeLoader(ids: ids).load(placeURL)
        let soon = await ids.hasNoPhoto(placeID, now: Date().addingTimeInterval(30))
        let later = await ids.hasNoPhoto(placeID, now: Date().addingTimeInterval(120))
        XCTAssertTrue(soon)
        XCTAssertFalse(later)
    }

    func testAnEndpointNoPhotoLastsADayAtMost() async {
        let ids = PlaceIDStore(fileName: nil)
        network.reply(endpoint, .init(status: 404, body: Data(), headers: ["Cache-Control": "max-age=604800"]))
        _ = await makeLoader(ids: ids).load(placeURL)
        let nextDay = await ids.hasNoPhoto(placeID, now: Date().addingTimeInterval(86_400 + 60))
        XCTAssertFalse(nextDay, "a 404 can't blank a place for more than a day")
    }

    func testATLSHandshakeFailureWasNeverSent() {
        XCTAssertTrue(PlacePhotoLoader.neverSent(URLError(.secureConnectionFailed)))
        XCTAssertFalse(PlacePhotoLoader.neverSent(URLError(.timedOut)))
    }

    func testShortIDsAreNotPlaceIDs() {
        XCTAssertNil(PlacePhoto.url(placeID: "abc", photoName: nil, maxWidthPx: 400))
        XCTAssertNil(PlacePhoto.source(of: URL(string: "kova-photo://place/abc?w=400")!))
    }

    func testTheKillSwitchAcceptsAString() throws {
        let spend = try XCTUnwrap(RemoteConfig.parse(Data(#"[{"key":"google","value":{"enabled":"false"}}]"#.utf8))).googleSpendOrDefault
        XCTAssertFalse(spend.enabled)
    }

    func testPhotoNamesAreNeverWrittenToDisk() async throws {
        let name = "kova-test-ids-\(UUID().uuidString).json"
        let file = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first).appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: file) }
        let store = PlaceIDStore(fileName: name)
        await store.remember("ChIJabcdefghij", photoName: "places/ChIJabcdefghij/photos/secret", name: "A", latitude: 1, longitude: 2)
        await store.flush()
        let raw = try String(contentsOf: file, encoding: .utf8)
        XCTAssertTrue(raw.contains("ChIJabcdefghij"), "the place id is kept (allowed)")
        XCTAssertFalse(raw.contains("photos/secret"), "the photo name isn't")
        let relaunched = await PlaceIDStore(fileName: name).lookup(name: "A", latitude: 1, longitude: 2)
        XCTAssertEqual(relaunched, .found("ChIJabcdefghij", photoName: nil))
    }

    func testTheEndpointIsOffByDefault() throws {
        XCTAssertFalse(RemoteConfig.GoogleSpend().photoEndpoint, "not deployed, and not allowed by Google's terms today")
        let parsed = try XCTUnwrap(RemoteConfig.parse(Data(#"[{"key":"google","value":{"enabled":true}}]"#.utf8))).googleSpendOrDefault
        XCTAssertFalse(parsed.photoEndpoint)
    }

    func testContract404MeansNoPhotos() async {
        network.reply(endpoint, .init(status: 404, body: Data()))
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let loader = makeLoader()
        _ = await loader.load(placeURL)
        _ = await loader.load(placeURL)
        XCTAssertEqual(network.requests.count, 1, "no fallback and no second ask")
    }

    func testContract503RestsForItsRetryAfter() async {
        let clock = Mutex(Date())
        network.reply(endpoint, .init(status: 503, body: Data(), headers: ["Retry-After": "120"]))
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let loader = makeLoader(now: { clock.withLock { $0 } })
        _ = await loader.load(PlacePhoto.url(placeID: "ChIJplaceAxxxxxxxxxxxxxx", photoName: "places/a/photos/a", maxWidthPx: 400)!)
        _ = await loader.load(PlacePhoto.url(placeID: "ChIJplaceBxxxxxxxxxxxxxx", photoName: "places/b/photos/b", maxWidthPx: 400)!)
        XCTAssertEqual(network.count(endpoint), 1)
        XCTAssertEqual(network.count("/places/photo?"), 0, "the kill switch or cap holds")
        clock.withLock { $0 = $0.addingTimeInterval(121) }
        _ = await loader.load(PlacePhoto.url(placeID: "ChIJplaceCxxxxxxxxxxxxxx", photoName: "places/c/photos/c", maxWidthPx: 400)!)
        XCTAssertEqual(network.count(endpoint), 2)
    }

    func testTheServersMaxAgeLimitsHowLongThePhoneKeepsIt() async {
        network.reply(endpoint, .init(status: 200, body: Self.png, headers: ["Cache-Control": "public, max-age=3600"]))
        _ = await makeLoader().load(placeURL)
        XCTAssertEqual(cache.maxAge(PlacePhoto.cacheURL(placeID: placeID, width: 400)!), 3600)
    }

    func testAShortMaxAgeAgesTheFileOutOnTime() async throws {
        let folder = "kova-test-photos-\(UUID().uuidString)"
        let dir = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first).appendingPathComponent(folder)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = PhotoCache(folderName: folder, lifetime: { 14 * 86_400 })
        let url = PlacePhoto.cacheURL(placeID: placeID, width: 400)!
        await cache.store(Self.png, image: Self.image(), for: url, maxAge: 60)
        await cache.sweepExpired(now: Date().addingTimeInterval(61))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    func testFallbackWithoutAPhotoNameUsesTheFreePhotosOnlyDetails() async throws {
        network.reply(endpoint, .init(status: 500, body: Data()))
        network.reply("/places/details", .init(status: 200, body: Data(#"{"photos":[{"name":"places/\#(placeID)/photos/q9"}]}"#.utf8)))
        network.reply("photos/q9&", .init(status: 200, body: Self.png))
        let gate = Gate()
        let url = PlacePhoto.url(placeID: placeID, photoName: nil, maxWidthPx: 400)!
        let image = await makeLoader(gate: gate).load(url)
        XCTAssertNotNil(image)
        let details = try XCTUnwrap(network.requests.first { $0.url!.path.hasSuffix("/places/details") })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: details.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(body["fieldMask"] as? String, "photos", "photos only: the free IDs Only Details SKU")
        XCTAssertEqual(gate.spent(.photoLookup), 1)
        XCTAssertTrue(network.requests.last!.url!.absoluteString.contains("photos/q9&"))
    }

    func testNoPhotoAnswerIsRememberedAndNotRetriedElsewhere() async {
        network.reply(endpoint, .init(status: 204, body: Data()))
        let loader = makeLoader()
        let first = await loader.load(placeURL)
        let second = await loader.load(placeURL)
        XCTAssertNil(first); XCTAssertNil(second)
        XCTAssertEqual(network.requests.count, 1, "no fallback, and no second ask")
    }

    func testEndpointRestsAfterRepeatedFailures() async {
        network.reply(endpoint, .init(status: 502, body: Data()))
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let loader = makeLoader()
        for i in 0..<5 {
            let url = PlacePhoto.url(placeID: "ChIJplace\(i)xxxxxxxxxxxxxx", photoName: "places/p\(i)/photos/a", maxWidthPx: 400)!
            _ = await loader.load(url)
        }
        XCTAssertEqual(network.count(endpoint), PlacePhotoLoader.endpointFailureLimit, "then it is left alone")
        XCTAssertEqual(network.count("/places/photo?"), 5)
    }

    func testEndpoint429RestsAtOnceAndIsNotRoutedAround() async {
        network.reply(endpoint, .init(status: 429, body: Data()))
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let loader = makeLoader()
        for i in 0..<3 {
            _ = await loader.load(PlacePhoto.url(placeID: "ChIJplace\(i)xxxxxxxxxxxxxx", photoName: "places/p\(i)/photos/a", maxWidthPx: 400)!)
        }
        XCTAssertEqual(network.count(endpoint), 1)
        XCTAssertEqual(network.count("/places/photo?"), 0, "the server's cap holds: phones don't buy from Google instead")
    }

    func testFailedRowRestsInsteadOfRetryingOnEveryAppearance() async {
        let clock = Mutex(Date())
        network.reply(endpoint, .init(status: 502, body: Data()))
        let loader = makeLoader(config: .init(photoEndpoint: true, photoDirectFallback: false), now: { clock.withLock { $0 } })
        for _ in 0..<4 { _ = await loader.load(placeURL) }
        XCTAssertEqual(network.count(endpoint), 1)
        clock.withLock { $0 = $0.addingTimeInterval(PlacePhotoLoader.failureBackoff + 1) }
        _ = await loader.load(placeURL)
        XCTAssertEqual(network.count(endpoint), 2)
    }

    func testFailedLookupIsHandedBackAndRests() async throws {
        let gate = Gate()
        network.reply("/places/textsearch", .init(status: 500, body: Data()))
        let loader = makeLoader(gate: gate)
        let url = try XCTUnwrap(PlacePhoto.url(matching: "Joe's", at: .init(latitude: 40.7, longitude: -74), maxWidthPx: 200))
        _ = await loader.load(url)
        _ = await loader.load(url)
        XCTAssertEqual(network.count("/places/textsearch"), 1)
        XCTAssertEqual(gate.used(.photoLookup), 0, "a refused lookup isn't counted")
    }

    func testNoPhotoAnswerSurvivesARelaunch() async {
        let ids = PlaceIDStore(fileName: nil)
        network.reply(endpoint, .init(status: 204, body: Data()))
        _ = await makeLoader(ids: ids).load(placeURL)
        _ = await makeLoader(ids: ids).load(placeURL)
        XCTAssertEqual(network.requests.count, 1)
    }

    func testAGuessedMatchIsCheckedAgainAfterAMonthButTheCardsIsKept() async {
        let ids = PlaceIDStore(fileName: nil)
        let start = Date()
        await ids.remember("ChIJguess", name: "A", latitude: 1, longitude: 2, verified: false, now: start)
        await ids.remember("ChIJcard", name: "B", latitude: 1, longitude: 2, verified: true, now: start)
        let later = start.addingTimeInterval(PlaceIDStore.unverifiedLifetime + 1)
        let guess = await ids.lookup(name: "A", latitude: 1, longitude: 2, now: later)
        let card = await ids.lookup(name: "B", latitude: 1, longitude: 2, now: later)
        XCTAssertEqual(guess, .unknown)
        XCTAssertEqual(card, .found("ChIJcard", photoName: nil))
    }

    func testRequestsStayOutOfURLCache() {
        let request = PlacePhotoLoader.request(URL(string: "https://x")!)
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testDirectKeyMatchesWhatThePlaceCardStores() throws {
        let card = try XCTUnwrap(GooglePlacesService(proxy: Self.proxy).photoURL(photoName: "places/a/photos/b", maxWidthPx: 1600))
        XCTAssertEqual(PlacePhotoLoader.directURL(photoName: "places/a/photos/b", width: 1600, proxy: Self.proxy), card)
        XCTAssertFalse(card.absoluteString.contains("anon-key"), "no credential in the cache key")
    }

    func testConcurrentRowsShareOneRequest() async {
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let loader = makeLoader()
        let url = placeURL
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<8 { group.addTask { _ = await loader.load(url) } }
        }
        XCTAssertEqual(network.requests.count, 1)
    }

    func testFallbackHasItsOwnSmallCap() async {
        let gate = Gate(fallbackBudget: 1)
        network.reply(endpoint, .init(status: 502, body: Data()))
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let loader = makeLoader(gate: gate)
        for i in 0..<3 {
            _ = await loader.load(PlacePhoto.url(placeID: "ChIJplace\(i)xxxxxxxxxxxxxx", photoName: "places/p\(i)/photos/a", maxWidthPx: 400)!)
        }
        XCTAssertEqual(network.count("/places/photo?"), 1, "an endpoint outage can't turn the phone into a full-price buyer")
    }

    func testDirectFailureIsHandedBack() async {
        let gate = Gate()
        network.reply(endpoint, .init(status: 502, body: Data()))
        // No scripted reply for the media URL: the stub throws, as an offline phone would.
        _ = await makeLoader(gate: gate).load(placeURL)
        XCTAssertEqual(gate.used(.photo), 1, "the endpoint's 5xx stays counted")
        XCTAssertEqual(gate.used(.photoFallback), 0, "nothing left the phone for the fallback, so its slot is handed back")
    }

    func testEndpointTimeoutKeepsTheSpendAndBuysNothingElse() async {
        let gate = Gate()
        network.fail(endpoint, .timedOut)
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let image = await makeLoader(gate: gate).load(placeURL)
        XCTAssertNil(image)
        XCTAssertEqual(gate.used(.photo), 1, "it may have been bought upstream")
        XCTAssertEqual(network.count("/places/photo?"), 0, "so it isn't bought again from Google")
    }

    func testOfflineIsNotAnOutage() async {
        let gate = Gate()
        network.fail(endpoint, .notConnectedToInternet)
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let loader = makeLoader(gate: gate)
        for _ in 0..<4 { _ = await loader.load(placeURL) }
        XCTAssertEqual(network.count("/places/photo?"), 0, "no fallback: Google is just as unreachable")
        XCTAssertEqual(gate.used(.photo), 0, "nothing left the phone")
        XCTAssertEqual(network.count(endpoint), 4, "no rest either: it tries again as soon as it's back")
    }

    func testAStalePhotoNameIsRefreshedOnceThroughTheFreeDetails() async throws {
        network.reply(endpoint, .init(status: 502, body: Data()))
        network.reply("photos/old&", .init(status: 400, body: Data()))
        network.reply("/places/details", .init(status: 200, body: Data(#"{"photos":[{"name":"places/\#(placeID)/photos/new"}]}"#.utf8)))
        network.reply("photos/new&", .init(status: 200, body: Self.png))
        let url = PlacePhoto.url(placeID: placeID, photoName: "places/\(placeID)/photos/old", maxWidthPx: 400)!
        let image = await makeLoader().load(url)
        XCTAssertNotNil(image)
        XCTAssertEqual(network.count("photos/old&"), 1)
        XCTAssertEqual(network.count("photos/new&"), 1)
    }

    func testTheCardsNoMatchStopsTheRowGuessing() async throws {
        let ids = PlaceIDStore(fileName: nil)
        await ids.remember(nil, name: "Nowhere", latitude: 40.7, longitude: -74.0)
        network.reply("/places/textsearch", .init(status: 200, body: Data(#"{"places":[{"id":"\#(placeID)"}]}"#.utf8)))
        let url = try XCTUnwrap(PlacePhoto.url(matching: "Nowhere", at: .init(latitude: 40.7, longitude: -74.0), maxWidthPx: 200))
        let image = await makeLoader(ids: ids).load(url)
        XCTAssertNil(image)
        XCTAssertTrue(network.requests.isEmpty)
    }

    func testALookup429RestsOnlyTheLookups() async throws {
        let quota = Mutex(0)
        network.reply("/places/textsearch", .init(status: 429, body: Data(#"{"limit":"anonx"}"#.utf8)))
        let network = network, cache = cache, gate = Gate()
        let loader = PlacePhotoLoader(.init(
            send: { try network.send($0) }, spend: { kind, _ in try gate.spend(kind) }, refund: { gate.refund($0) },
            check: { http, kind, _, _ in
                // The proxy's anonx limit covers this kind only: nothing that pauses place cards.
                if http.statusCode == 429, kind != .photoLookup { quota.withLock { $0 += 1 } }
                throw GooglePlacesError.disabled
            },
            config: { .init() }, proxy: Self.proxy, caller: { nil }, cachedImage: { cache.get($0) }, generation: { 0 },
            store: { _, image, url, _, _, _ in cache.store(image, url) }, ids: PlaceIDStore(fileName: nil),
            cardMatch: { _, _ in nil }))
        for i in 0..<3 {
            _ = await loader.load(try XCTUnwrap(PlacePhoto.url(matching: "Row \(i)", at: .init(latitude: 40.7, longitude: -74.0), maxWidthPx: 200)))
        }
        XCTAssertEqual(quota.withLock { $0 }, 0, "place cards keep working")
        XCTAssertEqual(network.count("/places/textsearch"), 1, "lookups pause for a few minutes")
    }

    func testARefusedIDIsNotRememberedForAWeek() async {
        let ids = PlaceIDStore(fileName: nil)
        let clock = Mutex(Date())
        network.reply(endpoint, .init(status: 400, body: Data()))
        _ = await makeLoader(ids: ids, now: { clock.withLock { $0 } }).load(placeURL)
        let marked = await ids.hasNoPhoto(placeID)
        XCTAssertFalse(marked, "a bad deploy answering 400 mustn't blank places for a week")
    }

    func testCardAndRowShareAKeyDespiteStraySpaces() {
        XCTAssertEqual(PlaceIDStore.key(name: " Joe's Pizza\n", latitude: 1, longitude: 2), PlaceIDStore.key(name: "joe's pizza", latitude: 1, longitude: 2))
    }

    func testAnUnreadableStoreIsNeverOverwritten() async throws {
        let name = "kova-test-ids-\(UUID().uuidString).json"
        let file = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first).appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("not json".utf8).write(to: file)
        let store = PlaceIDStore(fileName: name)
        await store.remember("ChIJx", name: "A", latitude: 1, longitude: 2)
        await store.flush()
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "not json")
    }

    func testAnAnswerThatIsntAPhotoIsNotRoutedAround() async {
        network.reply(endpoint, .init(status: 200, body: Data("<html>".utf8)))
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        _ = await makeLoader().load(placeURL)
        XCTAssertEqual(network.count("/places/photo?"), 0)
    }

    func testACDNHitIsNotTakenForTheEndpointsOwn() async {
        let gate = Gate()
        network.reply(endpoint, .init(status: 200, body: Self.png, headers: ["CF-Cache-Status": "HIT", "X-Kova-Cache": "miss"]))
        _ = await makeLoader(gate: gate).load(placeURL)
        XCTAssertEqual(gate.used(.photo), 1)
    }

    func testBadPlaceIDIsNotAnOutage() async {
        network.reply(endpoint, .init(status: 400, body: Data()))
        network.reply("/places/photo?", .init(status: 200, body: Self.png))
        let loader = makeLoader()
        for i in 0..<5 {
            let image = await loader.load(PlacePhoto.url(placeID: "ChIJplace\(i)xxxxxxxxxxxxxx", photoName: "places/p\(i)/photos/a", maxWidthPx: 400)!)
            XCTAssertNil(image)
        }
        XCTAssertEqual(network.count(endpoint), 5, "the endpoint never rests over bad ids")
        XCTAssertEqual(network.count("/places/photo?"), 0, "and Google isn't asked for them")
    }

    func testMatchedRowAndShelfCardForTheSamePlaceShareOnePurchase() async throws {
        let ids = PlaceIDStore(fileName: nil)
        await ids.remember(placeID, name: "Joe's Pizza", latitude: 40.7306, longitude: -73.9894)
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let loader = makeLoader(ids: ids)
        let row = try XCTUnwrap(PlacePhoto.url(matching: "Joe's Pizza", at: .init(latitude: 40.7306, longitude: -73.9894), maxWidthPx: 200))
        let card = PlacePhoto.url(placeID: placeID, photoName: nil, maxWidthPx: 200)!
        async let a = loader.load(row)
        async let b = loader.load(card)
        _ = await (a, b)
        XCTAssertEqual(network.count(endpoint), 1)
    }

    func testCardsMatchKeepsItsPhotoSoTheCardsCopyServesTheRow() async throws {
        let ids = PlaceIDStore(fileName: nil)
        await ids.remember(placeID, photoName: "places/\(placeID)/photos/p1", name: "Joe's Pizza", latitude: 40.7306, longitude: -73.9894)
        cache.put(try XCTUnwrap(PlacePhotoLoader.directURL(photoName: "places/\(placeID)/photos/p1", width: 800, proxy: Self.proxy)))
        let row = try XCTUnwrap(PlacePhoto.url(matching: "Joe's Pizza", at: .init(latitude: 40.7306, longitude: -73.9894), maxWidthPx: 200))
        let image = await makeLoader(ids: ids).load(row)
        XCTAssertNotNil(image)
        XCTAssertTrue(network.requests.isEmpty)
    }

    func testVenueRowsMatchInATighterBox() async throws {
        network.reply("/places/textsearch", .init(status: 200, body: Data("{}".utf8)))
        let url = try XCTUnwrap(PlacePhoto.url(matching: "Starbucks", at: .init(latitude: 40.0, longitude: -75.0),
                                              maxWidthPx: 200, spanMetres: PlacePhoto.venueMatchSpan))
        _ = await makeLoader().load(url)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: network.requests.first?.httpBody ?? Data()) as? [String: Any])
        // The proxy's contract takes a circle: the venue span is its radius.
        let circle = try XCTUnwrap((body["locationBias"] as? [String: Any])?["circle"] as? [String: Any])
        XCTAssertEqual(try XCTUnwrap(circle["radius"] as? Double), Double(PlacePhoto.venueMatchSpan), accuracy: 1)
    }

    // MARK: - Account changes mid-job

    /// A row's lookup is out when the account changes. The next account's load of the same row
    /// doesn't join it: it starts its own. The first one's late answer is neither shown nor
    /// kept, and buys nothing.
    func testALoadFromTheLastAccountIsntSharedWithTheNext() async throws {
        let ids = PlaceIDStore(fileName: nil)
        network.reply("/places/textsearch", .init(status: 200, body: Data(#"{"places":[{"id":"\#(placeID)"}]}"#.utf8)))
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let hold = Hold("/places/textsearch")
        let gate = Gate()
        let loader = makeLoader(gate: gate, ids: ids, hold: hold)
        let url = try XCTUnwrap(PlacePhoto.url(matching: "Joe's Pizza", at: .init(latitude: 40.7306, longitude: -73.9894), maxWidthPx: 200))
        let first = Task { await loader.load(url) }
        await waitUntil { hold.isHolding }
        AccountSession.advance()
        let second = await loader.load(url)
        XCTAssertNotNil(second, "the new account's own load")
        XCTAssertEqual(network.count("/places/textsearch"), 1, "only the new account's lookup has gone out yet")
        hold.release()
        let late = await first.value
        XCTAssertNil(late, "the outgoing account's load shows nothing")
        XCTAssertEqual(network.count("/places/textsearch"), 2, "two lookups: the second never joined the first")
        XCTAssertEqual(network.count(endpoint), 1, "one photo, for the new account only")
        XCTAssertEqual(gate.spent(.photo), 1)
    }

    /// The lookup's answer lands after a switch: nothing is remembered, for either account,
    /// and no photo is bought on the strength of it.
    func testALookupThatLandsAfterASwitchIsNotRemembered() async throws {
        let ids = PlaceIDStore(fileName: nil)
        network.reply("/places/textsearch", .init(status: 200, body: Data(#"{"places":[{"id":"\#(placeID)"}]}"#.utf8)))
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let hold = Hold("/places/textsearch")
        let gate = Gate()
        let loader = makeLoader(gate: gate, ids: ids, hold: hold)
        let url = try XCTUnwrap(PlacePhoto.url(matching: "Joe's Pizza", at: .init(latitude: 40.7306, longitude: -73.9894), maxWidthPx: 200))
        let job = Task { await loader.load(url) }
        await waitUntil { hold.isHolding }
        AccountSession.advance()
        hold.release()
        let image = await job.value
        XCTAssertNil(image)
        let remembered = await ids.lookup(name: "Joe's Pizza", latitude: 40.7306, longitude: -73.9894)
        XCTAssertEqual(remembered, .unknown, "not kept for the next account")
        XCTAssertEqual(network.count(endpoint), 0)
        XCTAssertEqual(gate.spent(.photo), 0)
        XCTAssertEqual(gate.spent(.photoLookup), 1)
        XCTAssertEqual(gate.used(.photoLookup), 0, "the dropped lookup's spend is handed back")
        XCTAssertFalse(cache.has(PlacePhoto.cacheURL(placeID: placeID, width: 200)!))
    }

    /// The account changes between two steps of one job (here, while the card's match is read):
    /// the job stops there. Nothing is spent, sent or stored under the new session.
    func testAJobStopsAtTheFirstStepAfterASwitch() async throws {
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let id = placeID
        let gate = Gate()
        let loader = makeLoader(gate: gate, cardMatch: { _, _ in
            AccountSession.advance()
            return (id, "places/\(id)/photos/p1")
        })
        let url = try XCTUnwrap(PlacePhoto.url(matching: "Joe's Pizza", at: .init(latitude: 40.7306, longitude: -73.9894), maxWidthPx: 200))
        let image = await loader.load(url)
        XCTAssertNil(image)
        XCTAssertTrue(network.requests.isEmpty, "no request for the outgoing account's job")
        XCTAssertEqual(gate.spent(.photo), 0)
        XCTAssertEqual(gate.spent(.photoLookup), 0)
    }

    /// The endpoint says "no photo" after a switch: not remembered for the next account.
    func testANoPhotoAnswerAfterASwitchIsNotKept() async {
        let ids = PlaceIDStore(fileName: nil)
        network.reply(endpoint, .init(status: 404, body: Data()))
        let hold = Hold(endpoint)
        let loader = makeLoader(ids: ids, hold: hold)
        let url = placeURL
        let job = Task { await loader.load(url) }
        await waitUntil { hold.isHolding }
        AccountSession.advance()
        hold.release()
        _ = await job.value
        let noPhoto = await ids.hasNoPhoto(placeID)
        XCTAssertFalse(noPhoto)
    }

    /// A photo the endpoint returns after a switch is dropped, and its spend handed back.
    func testAnEndpointPhotoAfterASwitchIsHandedBack() async {
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let hold = Hold(endpoint)
        let gate = Gate()
        let loader = makeLoader(gate: gate, hold: hold)
        let url = placeURL
        let job = Task { await loader.load(url) }
        await waitUntil { hold.isHolding }
        AccountSession.advance()
        hold.release()
        let image = await job.value
        XCTAssertNil(image)
        XCTAssertFalse(cache.has(PlacePhoto.cacheURL(placeID: placeID, width: 200)!))
        XCTAssertEqual(gate.spent(.photo), 1)
        XCTAssertEqual(gate.used(.photo), 0)
    }

    func testEndpointRefundsWhenAccountChangesDuringStore() async {
        network.reply(endpoint,
                      .init(status: 200, body: Self.png, headers: ["X-Kova-Cache": "miss"]),
                      .init(status: 200, body: Self.png, headers: ["X-Kova-Cache": "hit"]))
        for _ in 0..<2 {
            let gate = Gate()
            let image = await makeLoader(gate: gate, beforeStore: { AccountSession.advance() }).load(placeURL)
            XCTAssertNil(image)
            XCTAssertEqual(gate.spent(.photo), 1)
            XCTAssertEqual(gate.used(.photo), 0)
        }
    }

    func testDirectFallbackRefundsBothSlotsWhenAccountChangesDuringStore() async {
        network.reply(endpoint, .init(status: 401, body: Data()), .init(status: 502, body: Data()))
        network.reply(googleMedia, .init(status: 200, body: Self.png))
        for _ in 0..<2 {
            let gate = Gate()
            let image = await makeLoader(gate: gate, beforeStore: { AccountSession.advance() }).load(placeURL)
            XCTAssertNil(image)
            XCTAssertEqual(gate.used(.photo), 0)
            XCTAssertEqual(gate.spent(.photoFallback), 1)
            XCTAssertEqual(gate.used(.photoFallback), 0)
        }
    }

    /// The session lapsed (401) while the account changed: no signed-out retry for the old job,
    /// and the spend is handed back.
    func testNoSignedOutRetryAfterASwitch() async throws {
        network.reply("/places/textsearch", .init(status: 401, body: Data()))
        let hold = Hold("/places/textsearch")
        let gate = Gate()
        let loader = makeLoader(gate: gate, hold: hold, caller: GoogleProxy.Caller(token: "alice-token", userID: "alice"))
        let url = try XCTUnwrap(PlacePhoto.url(matching: "Joe's Pizza", at: .init(latitude: 40.7306, longitude: -73.9894), maxWidthPx: 200))
        let job = Task { await loader.load(url) }
        await waitUntil { hold.isHolding }
        AccountSession.advance()
        hold.release()
        let image = await job.value
        XCTAssertNil(image)
        XCTAssertEqual(network.count("/places/textsearch"), 1, "no second try, signed out or otherwise")
        XCTAssertEqual(gate.used(.photoLookup), 0)
    }

    // MARK: - Apple rows: matched once, kept

    func testAppleRowIsMatchedWithTheFreeIDOnlySearchThenKept() async throws {
        let ids = PlaceIDStore(fileName: nil)
        network.reply("/places/textsearch", .init(status: 200, body: Data(#"{"places":[{"id":"\#(placeID)"}]}"#.utf8)))
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let gate = Gate()
        let loader = makeLoader(gate: gate, ids: ids)
        let small = try XCTUnwrap(PlacePhoto.url(matching: "Joe's Pizza", at: .init(latitude: 40.7306, longitude: -73.9894), maxWidthPx: 200))
        let image = await loader.load(small)
        XCTAssertNotNil(image)
        let search = try XCTUnwrap(network.requests.first)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: search.httpBody ?? Data()) as? [String: Any])
        XCTAssertEqual(body["fieldMask"] as? String, "places.id")
        XCTAssertNotNil(body["locationBias"], "around the row's surroundings (the proxy's contract takes a circle)")
        XCTAssertEqual(gate.spent(.photoLookup), 1)
        XCTAssertEqual(gate.spent(.textSearch), 0, "the lookup doesn't touch the card's data budget")
        let lookup = await ids.lookup(name: "Joe's Pizza", latitude: 40.7306, longitude: -73.9894)
        XCTAssertEqual(lookup, .found(placeID, photoName: nil))
        // A bigger copy for the same row: no new lookup.
        let large = try XCTUnwrap(PlacePhoto.url(matching: "Joe's Pizza", at: .init(latitude: 40.7306, longitude: -73.9894), maxWidthPx: 800))
        _ = await loader.load(large)
        XCTAssertEqual(network.count("/places/textsearch"), 1)
        XCTAssertEqual(network.count(endpoint), 2)
    }

    func testAppleRowWithNoGooglePlaceIsRememberedForAWeek() async throws {
        let ids = PlaceIDStore(fileName: nil)
        network.reply("/places/textsearch", .init(status: 200, body: Data("{}".utf8)))
        let start = Date()
        let clock = Mutex(start)
        let loader = makeLoader(ids: ids, now: { clock.withLock { $0 } })
        let url = try XCTUnwrap(PlacePhoto.url(matching: "Nowhere Café", at: .init(latitude: 40.7, longitude: -74.0), maxWidthPx: 200))
        _ = await loader.load(url)
        _ = await loader.load(url)
        XCTAssertEqual(network.requests.count, 1)
        clock.withLock { $0 = start.addingTimeInterval(PlaceIDStore.negativeLifetime + 1) }
        _ = await loader.load(url)
        XCTAssertEqual(network.requests.count, 2, "asked again after a week")
    }

    func testAppleRowUsesTheCardsMatchWithoutALookup() async throws {
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let id = placeID
        let loader = makeLoader(cardMatch: { _, _ in (id, "places/\(id)/photos/p1") })
        let url = try XCTUnwrap(PlacePhoto.url(matching: "Joe's Pizza", at: .init(latitude: 40.7306, longitude: -73.9894), maxWidthPx: 200))
        _ = await loader.load(url)
        XCTAssertEqual(network.count("/places/textsearch"), 0)
        XCTAssertEqual(network.count(endpoint), 1)
    }

    func testPlaceIDStoreSurvivesARelaunch() async throws {
        let name = "kova-test-ids-\(UUID().uuidString).json"
        defer {
            if let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            }
        }
        let first = PlaceIDStore(fileName: name)
        await first.remember("ChIJabc", name: "A", latitude: 1, longitude: 2)
        await first.flush()
        let raw = try String(contentsOf: try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
            .appendingPathComponent(name), encoding: .utf8)
        XCTAssertFalse(raw.contains("\"a|"), "names and positions aren't written in the clear")
        let lookup = await PlaceIDStore(fileName: name).lookup(name: "a", latitude: 1, longitude: 2)
        XCTAssertEqual(lookup, .found("ChIJabc", photoName: nil))
    }

    // MARK: - The gate

    func testGateRefusalMeansNoRequestAtAll() async throws {
        let loader = makeLoader(gate: Gate(allowed: false))
        _ = await loader.load(placeURL)
        _ = await loader.load(try XCTUnwrap(PlacePhoto.url(matching: "Joe's", at: .init(latitude: 40.7, longitude: -74), maxWidthPx: 200)))
        XCTAssertTrue(network.requests.isEmpty, "simulator, Debug, tests, kill switch: nothing leaves the phone")
    }

    func testKillSwitchStopsTheEndpointToo() async {
        _ = await makeLoader(config: .init(enabled: false, photoEndpoint: true)).load(placeURL)
        XCTAssertTrue(network.requests.isEmpty)
    }

    func testDailyPhotoBudgetStopsNewPhotosButNotCachedOnes() async {
        let gate = Gate(photoBudget: 2)
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let loader = makeLoader(gate: gate)
        var shown = 0
        for i in 0..<4 {
            let url = PlacePhoto.url(placeID: "ChIJplace\(i)xxxxxxxxxxxxxx", photoName: nil, maxWidthPx: 400)!
            if await loader.load(url) != nil { shown += 1 }
        }
        XCTAssertEqual(shown, 2)
        XCTAssertEqual(network.requests.count, 2, "over budget, no request is made")
        // Already-bought photos still show.
        let again = await loader.load(PlacePhoto.url(placeID: "ChIJplace0xxxxxxxxxxxxxx", photoName: nil, maxWidthPx: 400)!)
        XCTAssertNotNil(again)
    }

    func testServerHitsDontEatTheBudget() async {
        let gate = Gate(photoBudget: 1)
        network.reply(endpoint, .init(status: 200, body: Self.png, headers: ["X-Kova-Cache": "hit"]))
        let loader = makeLoader(gate: gate)
        var shown = 0
        for i in 0..<5 {
            if await loader.load(PlacePhoto.url(placeID: "ChIJplace\(i)xxxxxxxxxxxxxx", photoName: nil, maxWidthPx: 400)!) != nil { shown += 1 }
        }
        XCTAssertEqual(shown, 5)
    }

    func testSimulatorBlocksGoogleUnlessOptedIn() {
        var env = GoogleCallGate.Environment(isRunningTests: false, isDebugBuild: false, forceEnabled: false, forceDisabled: false, isSimulator: true)
        XCTAssertFalse(GoogleCallGate.allows(environment: env, config: .init(), usedToday: 0), "a Release/OTA build on a simulator")
        env.forceEnabled = true
        XCTAssertTrue(GoogleCallGate.allows(environment: env, config: .init(), usedToday: 0), "KOVA_ENABLE_GOOGLE=1")
        env.forceDisabled = true
        XCTAssertFalse(GoogleCallGate.allows(environment: env, config: .init(), usedToday: 0), "-KovaDisableGoogle YES wins")
    }

    func testThisTestRunIsOnASimulatorAndGoogleIsOff() {
        #if targetEnvironment(simulator)
        XCTAssertTrue(GoogleCallGate.Environment.current.isSimulator)
        #endif
        XCTAssertFalse(GoogleCallGate.environmentAllowsGoogle)
        XCTAssertThrowsError(try GoogleCallGate.spend(.photo))
        XCTAssertThrowsError(try GoogleCallGate.spend(.photoLookup))
    }

    func testDefaultPhotoBudgetIsAboutAHeavyDaysBrowsing() {
        let release = GoogleCallGate.Environment(isRunningTests: false, isDebugBuild: false, forceEnabled: false, forceDisabled: false)
        XCTAssertEqual(RemoteConfig.GoogleSpend().dailyPhotoBudget, 300)
        XCTAssertTrue(GoogleCallGate.allows(environment: release, config: .init(), bucket: .photos, usedToday: 299))
        XCTAssertFalse(GoogleCallGate.allows(environment: release, config: .init(), bucket: .photos, usedToday: 300))
        XCTAssertEqual(GoogleCallGate.Kind.photoLookup.bucket, .lookups, "free lookups can't starve photos or cards")
        XCTAssertTrue(GoogleCallGate.allows(environment: release, config: .init(), bucket: .lookups, usedToday: 599))
    }

    func testTowerSwitchesAcceptStringsAndNumbers() throws {
        let rows = #"[{"key":"google","value":{"photo_endpoint":"false","photo_direct_fallback":0,"daily_fallback_photo_budget":5,"photo_cache_days":"1"}}]"#
        let spend = try XCTUnwrap(RemoteConfig.parse(Data(rows.utf8))).googleSpendOrDefault
        XCTAssertFalse(spend.photoEndpoint)
        XCTAssertFalse(spend.photoDirectFallback)
        XCTAssertEqual(spend.dailyFallbackPhotoBudget, 5)
        XCTAssertEqual(spend.photoCacheDays, 1, "a string number works too")
        let junk = try XCTUnwrap(RemoteConfig.parse(Data(#"[{"key":"google","value":{"photo_endpoint":"maybe","photo_direct_fallback":"maybe"}}]"#.utf8))).googleSpendOrDefault
        XCTAssertFalse(junk.photoEndpoint, "an unreadable value keeps the default (off)")
        XCTAssertTrue(junk.photoDirectFallback, "an unreadable value keeps the default (on)")
    }

    func testAYesterdayRefundCantCreditToday() {
        var counter = GoogleCallGate.Counter(defaults: UserDefaults(suiteName: "kova-test-\(UUID().uuidString)")!)
        counter.record(on: "2026-11-28", bucket: .lookups)
        counter.record(on: "2026-11-29", bucket: .lookups)
        counter.refund(on: "2026-11-28", bucket: .lookups)
        XCTAssertEqual(counter.used(on: "2026-11-29"), 1)
    }

    func testAWiderSearchsGuessDoesntAnswerAVenueLookup() async {
        let ids = PlaceIDStore(fileName: nil)
        await ids.remember("ChIJwide", name: "Starbucks", latitude: 1, longitude: 2, verified: false, spanMetres: PlacePhoto.defaultMatchSpan)
        let venue = await ids.lookup(name: "Starbucks", latitude: 1, longitude: 2, spanMetres: PlacePhoto.venueMatchSpan)
        XCTAssertEqual(venue, .unknown)
    }

    func testALateGuessCantOverwriteTheCardsMatch() async {
        let ids = PlaceIDStore(fileName: nil)
        await ids.remember("ChIJcard", name: "A", latitude: 1, longitude: 2)
        await ids.remember(nil, name: "A", latitude: 1, longitude: 2, verified: false)
        await ids.remember("ChIJguess", name: "A", latitude: 1, longitude: 2, verified: false)
        let found = await ids.lookup(name: "A", latitude: 1, longitude: 2)
        XCTAssertEqual(found, .found("ChIJcard", photoName: nil))
    }

    func testZeroDaysKeepsNothingOnDisk() async throws {
        let spend = try XCTUnwrap(RemoteConfig.parse(Data(#"[{"key":"google","value":{"photo_cache_days":0}}]"#.utf8))).googleSpendOrDefault
        XCTAssertEqual(spend.photoCacheLifetime, 0)
        let folder = "kova-test-photos-\(UUID().uuidString)"
        let dir = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first).appendingPathComponent(folder)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = PhotoCache(folderName: folder, lifetime: { 0 })
        let url = PlacePhoto.cacheURL(placeID: placeID, width: 400)!
        await cache.store(Self.png, image: Self.image(), for: url)
        let files = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        XCTAssertTrue(files.isEmpty)
        let inMemory = await cache.image(for: url)
        XCTAssertNotNil(inMemory, "still shown this session, from memory")
    }

    func testRefundNeverGoesBelowZeroOrCrossesMidnight() {
        var counter = GoogleCallGate.Counter(defaults: UserDefaults(suiteName: "kova-test-\(UUID().uuidString)")!)
        counter.refund(on: "2026-11-28", bucket: .lookups)
        XCTAssertEqual(counter.used(on: "2026-11-28"), 0)
        counter.record(on: "2026-11-28", bucket: .lookups)
        counter.refund(on: "2026-11-29", bucket: .lookups)
        XCTAssertEqual(counter.used(on: "2026-11-28"), 1, "a refund after midnight doesn't touch yesterday")
        XCTAssertEqual(counter.used(on: "2026-11-29"), 0)
        counter.refund(on: "2026-11-28", bucket: .lookups)
        XCTAssertEqual(counter.used(on: "2026-11-28"), 0)
    }

    func testTowerPhotoKeysParse() throws {
        let rows = #"[{"key":"google","value":{"daily_photo_budget":120,"daily_lookup_budget":50,"photo_endpoint":false,"photo_direct_fallback":false,"photo_cache_days":45}}]"#
        let spend = try XCTUnwrap(RemoteConfig.parse(Data(rows.utf8))).googleSpendOrDefault
        XCTAssertEqual(spend.dailyPhotoBudget, 120)
        XCTAssertEqual(spend.dailyLookupBudget, 50)
        XCTAssertFalse(spend.photoEndpoint)
        XCTAssertFalse(spend.photoDirectFallback)
        XCTAssertEqual(spend.photoCacheLifetime, 30 * 86_400, "never past Google's 30 days")
        let defaults = RemoteConfig.GoogleSpend()
        XCTAssertFalse(defaults.photoEndpoint)
        XCTAssertTrue(defaults.photoDirectFallback)
        XCTAssertEqual(defaults.photoCacheLifetime, 14 * 86_400)
    }

    // MARK: - Visible rows only

    func testPrefetchReachesOnlyTheNextFewRows() {
        let urls = (0..<40).map { URL(string: "https://x/\($0)")! }
        XCTAssertEqual(GooglePhotoLoader.prefetchTargets(urls, after: 0) { $0 }.map(\.lastPathComponent), ["1", "2", "3"])
        XCTAssertEqual(GooglePhotoLoader.prefetchTargets(urls, after: 38) { $0 }.map(\.lastPathComponent), ["39"])
        XCTAssertTrue(GooglePhotoLoader.prefetchTargets(urls, after: 39) { $0 }.isEmpty)
    }

    func testRowsWithoutAPhotoAreSkippedNotReplaced() {
        let urls: [URL?] = [nil, URL(string: "https://x/1"), nil, nil, URL(string: "https://x/4")]
        XCTAssertEqual(GooglePhotoLoader.prefetchTargets(urls, after: 0) { $0 }.map(\.lastPathComponent), ["1"])
    }

    /// The loader only fetches what a row asks for: twenty rows built, three on screen, three
    /// requests.
    func testOnlyRequestedRowsAreFetched() async {
        network.reply(endpoint, .init(status: 200, body: Self.png))
        let loader = makeLoader()
        let rows = (0..<20).map { PlacePhoto.url(placeID: "ChIJrow\($0)xxxxxxxxxxxxxxxx", photoName: nil, maxWidthPx: 200)! }
        for url in rows.prefix(3) { _ = await loader.load(url) }
        XCTAssertEqual(network.requests.count, 3)
    }

    /// Photo shelves scroll sideways; a plain `HStack` there builds (and so loads the photo of)
    /// every card at once. They must stay lazy.
    func testPhotoShelvesAreLazy() throws {
        let views = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Waypoint/Views")
        let files = ["Search/SearchHome.swift", "Search/CityGuidesSection.swift", "Search/DiscoverSections.swift",
                     "Search/GuidesSection.swift", "Guides/WaypointGuides.swift", "Search/SearchSheet.swift"]
        for file in files {
            let lines = try String(contentsOf: views.appendingPathComponent(file), encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() where line.contains("ScrollView(.horizontal") {
                let next = lines[(i + 1)..<min(i + 4, lines.count)].first { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") } ?? ""
                let body = lines[(i + 1)..<min(i + 12, lines.count)].joined()
                guard body.contains("photoURL") || body.contains("imageURL") || body.contains("CoverCard") else { continue }
                XCTAssertFalse(next.trimmingCharacters(in: .whitespaces).hasPrefix("HStack"),
                               "\(file):\(i + 2) a photo shelf in a plain HStack loads every card's photo")
            }
        }
    }

    // MARK: - Disk cache lifetime

    func testAnExpiredPhotoIsDeletedWhenRead() async throws {
        let folder = "kova-test-photos-\(UUID().uuidString)"
        let dir = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first).appendingPathComponent(folder)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = PlacePhoto.cacheURL(placeID: placeID, width: 400)!
        await PhotoCache(folderName: folder, lifetime: { 3600 }).store(Self.png, image: Self.image(), for: url)
        for file in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: file.path)
        }
        // A fresh cache (empty memory) reading the old file.
        let image = await PhotoCache(folderName: folder, lifetime: { 3600 }).image(for: url)
        XCTAssertNil(image)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
    }

    func testExpiredPhotosAreDeletedFromDisk() async throws {
        let folder = "kova-test-photos-\(UUID().uuidString)"
        let cache = PhotoCache(folderName: folder, lifetime: { 60 })
        let url = PlacePhoto.cacheURL(placeID: placeID, width: 400)!
        await cache.store(Self.png, image: Self.image(), for: url)
        let present = await cache.contains(url)
        XCTAssertTrue(present)
        let dir = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first).appendingPathComponent(folder)
        defer { try? FileManager.default.removeItem(at: dir) }
        await cache.sweepExpired(now: Date().addingTimeInterval(61))
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertTrue(left.isEmpty, "an expired photo leaves the disk")
    }
}

private extension DetailedPlace {
    static func stub(id: String, name: String = "Place", photos: [String]?, googleMapsUri: String? = nil,
                     location: (Double, Double)? = (40.7, -74.0)) -> DetailedPlace {
        var json: [String: Any] = ["id": id, "displayName": ["text": name]]
        if let photos { json["photos"] = photos.map { ["name": $0] } }
        if let googleMapsUri { json["googleMapsUri"] = googleMapsUri }
        if let location { json["location"] = ["latitude": location.0, "longitude": location.1] }
        let data = try! JSONSerialization.data(withJSONObject: json)
        return try! JSONDecoder().decode(DetailedPlace.self, from: data)
    }
}
