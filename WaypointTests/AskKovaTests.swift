import XCTest
@testable import Waypoint

final class AskKovaTests: XCTestCase {
    override func tearDown() {
        StubbedURLProtocol.handler = nil
        GoogleCallGate.resetPauses()
        GoogleProxy.resetGeminiRoute()
        super.tearDown()
    }

    private func client(_ proxy: GoogleProxy) -> AskKova {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubbedURLProtocol.self] + (config.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }
        return AskKova(proxy: proxy, session: URLSession(configuration: config), gated: false)
    }

    func testAuthenticatedSingleTurn() async throws {
        StubbedURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/functions/v1/google/gemini")
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-kova-platform"), "ios")
            XCTAssertNil(request.value(forHTTPHeaderField: "x-kova-install"))
            return (200, Data(#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Coffee, EV Charging"}]}}]}"#.utf8))
        }
        let proxy = GoogleProxy(baseURL: GoogleProxy.test.baseURL, anonKey: "anon",
                                accessToken: { "fixture" }, installID: { nil })
        let result = try await client(proxy).suggest("A latte while charging")
        XCTAssertEqual(result.map(\.title), ["Coffee", "EV Charging"])
    }

    /// A direct-to-Google build (`KOVA_SERVICE_ROUTE = direct`) has no Kova account to ask as:
    /// the chip stays hidden, and a stray call fails as unavailable without a request.
    func testDirectRouteNeverOffersOrSends() async throws {
        StubbedURLProtocol.handler = { _ in XCTFail("no request on the direct route"); return (500, Data()) }
        let direct = GoogleProxy.direct(.init(google: "g", mta: nil, bundleID: "b"))
        XCTAssertFalse(AskKova.isOffered(by: direct))
        XCTAssertFalse(AskKova.isOffered(by: nil))
        XCTAssertTrue(AskKova.isOffered(by: .signedIn("fixture")))
        do { _ = try await client(direct).suggest("coffee"); XCTFail() }
        catch AskFailure.unavailable {}
    }

    func testLimitAndTerminalPeriod() async throws {
        StubbedURLProtocol.handler = { _ in XCTFail(); return (500, Data()) }
        do { _ = try await client(.signedIn("fixture")).suggest(String(repeating: "a", count: 501)); XCTFail() }
        catch AskFailure.noMatch {}
        let data = Data(#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Coffee."}]}}]}"#.utf8)
        XCTAssertEqual(try AskKova.categories(data).map(\.title), ["Coffee"])
        XCTAssertEqual(GoogleCallGate.Kind.gemini.bucket, .data)
    }

    func testProductionGateBlocksBeforeTransportInTests() async {
        StubbedURLProtocol.handler = { _ in XCTFail(); return (500, Data()) }
        var service = client(.signedIn("fixture"))
        service.gated = true
        GoogleCallGate.pause(.gemini, for: 60, reason: "fixture")
        do { _ = try await service.suggest("coffee"); XCTFail() }
        catch AskFailure.busy {}
        catch { XCTFail("\(error)") }
        // Not paused: the gate is closed because this is a test run (as in Debug, on a simulator
        // or behind Tower's kill switch), which is "unavailable", not a limit.
        GoogleCallGate.resetPauses()
        do { _ = try await service.suggest("coffee"); XCTFail() }
        catch AskFailure.unavailable {}
        catch { XCTFail("\(error)") }
    }

    /// The privacy claim: the body is the question and Kova's fixed instruction, nothing else
    /// (no location, history or earlier turns), and the install header follows Share Install Count.
    func testRequestCarriesOnlyTheQuestion() async throws {
        var body: [String: Any] = [:]
        var install: String?
        StubbedURLProtocol.handler = { request in
            body = (try? JSONSerialization.jsonObject(with: request.bodyData ?? Data())) as? [String: Any] ?? [:]
            install = request.value(forHTTPHeaderField: "x-kova-install")
            return (200, Data(#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Coffee"}]}}]}"#.utf8))
        }
        _ = try await client(.signedIn("fixture")).suggest("Somewhere for a latte")
        XCTAssertEqual(Set(body.keys), ["model", "systemInstruction", "contents", "generationConfig"])
        let contents = try XCTUnwrap(body["contents"] as? [[String: Any]])
        XCTAssertEqual(contents.count, 1)
        XCTAssertEqual(contents[0]["role"] as? String, "user")
        let parts = try XCTUnwrap(contents[0]["parts"] as? [[String: String]])
        XCTAssertEqual(parts, [["text": "Somewhere for a latte"]])
        XCTAssertEqual(install, GoogleProxy.test.installID())
    }

    /// A deployment without `/gemini` answers 404: one request, then nothing for an hour.
    func testMissingRouteBacksOffWithoutSending() async {
        var calls = 0
        StubbedURLProtocol.handler = { _ in calls += 1; return (404, Data(#"{"error":"not found"}"#.utf8)) }
        for _ in 0..<2 {
            do { _ = try await client(.signedIn("fixture")).suggest("coffee"); XCTFail() }
            catch { XCTAssertEqual(error as? AskFailure, .unavailable) }
        }
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(GoogleProxy.geminiRouteMissing())
        XCTAssertFalse(GoogleProxy.geminiRouteMissing(now: Date().addingTimeInterval(GoogleProxy.geminiMissingBackoff + 1)))
        XCTAssertFalse(GoogleCallGate.isPaused(.places))
    }

    func testRepliesAreMatchedIgnoringCaseAndLines() throws {
        let data = Data(#"{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"coffee\nEV charging"}]}}]}"#.utf8)
        XCTAssertEqual(try AskKova.categories(data).map(\.title), ["Coffee", "EV Charging"])
        XCTAssertTrue(AskKova.accepts("  coffee  "))
        XCTAssertFalse(AskKova.accepts("   "))
        XCTAssertFalse(AskKova.accepts(String(repeating: "a", count: 501)))
    }

    func testSignedOutNeverSends() async {
        StubbedURLProtocol.handler = { _ in XCTFail(); return (500, Data()) }
        do { _ = try await client(.test).suggest("coffee"); XCTFail() }
        catch AskFailure.signIn {}
        catch { XCTFail("\(error)") }
    }

    func testNoAnonymousRetry() async {
        for status in [401, 403, 429, 503] {
            GoogleCallGate.resetPauses()
            var calls = 0
            StubbedURLProtocol.handler = { _ in calls += 1; return (status, Data()) }
            do { _ = try await client(.signedIn("fixture")).suggest("coffee"); XCTFail() }
            catch {
                XCTAssertEqual(error as? AskFailure, status < 429 ? .signIn : .busy)
            }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(GoogleCallGate.isPaused(.gemini, user: GoogleProxy.caller(of: "fixture")), status != 403)
            XCTAssertFalse(GoogleCallGate.isPaused(.places))
        }
    }

    func testRejectsGeneratedActionsAndTruncatedOutput() {
        for (reason, answer) in [("STOP", "Coffee, Turn left"), ("STOP", "Imaginary Cafe"),
                                 ("MAX_TOKENS", "Coffee"), ("STOP", "NONE"), ("STOP", "Coffee.."), ("STOP", "Coffee, Coffee.")] {
            let data = Data(#"{"candidates":[{"finishReason":"\#(reason)","content":{"parts":[{"text":"\#(answer)"}]}}]}"#.utf8)
            XCTAssertThrowsError(try AskKova.categories(data))
        }
    }

    @MainActor
    func testCancelledTurnCannotOverwriteNewerAnswer() async {
        let turn = AskTurn()
        var resume: CheckedContinuation<Void, Never>?
        var firstReturned = false
        turn.send("first") { _ in
            await withCheckedContinuation { resume = $0 }
            firstReturned = true
            return Array(SearchCategory.all.prefix(1))
        }
        while resume == nil { await Task.yield() }
        turn.send("second") { _ in throw AskFailure.busy }
        while turn.loading { await Task.yield() }
        resume?.resume()
        while !firstReturned { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(turn.suggestions.isEmpty)
        XCTAssertEqual(turn.failure, .busy)
    }
}
