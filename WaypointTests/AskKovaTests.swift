import XCTest
@testable import Waypoint

final class AskKovaTests: XCTestCase {
    override func tearDown() {
        StubbedURLProtocol.handler = nil
        super.tearDown()
    }

    private func client(_ proxy: GoogleProxy) -> AskKova {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubbedURLProtocol.self]
        return AskKova(proxy: proxy, session: URLSession(configuration: config))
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

    func testSignedOutNeverSends() async {
        StubbedURLProtocol.handler = { _ in XCTFail(); return (500, Data()) }
        do { _ = try await client(.test).suggest("coffee"); XCTFail() }
        catch AskFailure.signIn {}
        catch { XCTFail("\(error)") }
    }

    func testNoAnonymousRetry() async {
        for status in [401, 429, 503] {
            var calls = 0
            StubbedURLProtocol.handler = { _ in calls += 1; return (status, Data()) }
            do { _ = try await client(.signedIn("fixture")).suggest("coffee"); XCTFail() }
            catch {
                XCTAssertEqual(error as? AskFailure, status == 401 ? .signIn : status == 429 ? .busy : .unavailable)
            }
            XCTAssertEqual(calls, 1)
        }
    }

    func testRejectsGeneratedActionsAndTruncatedOutput() {
        for (reason, answer) in [("STOP", "Coffee, Turn left"), ("STOP", "Imaginary Cafe"),
                                 ("MAX_TOKENS", "Coffee"), ("STOP", "NONE")] {
            let data = Data(#"{"candidates":[{"finishReason":"\#(reason)","content":{"parts":[{"text":"\#(answer)"}]}}]}"#.utf8)
            XCTAssertThrowsError(try AskKova.categories(data))
        }
    }

    @MainActor
    func testCancelledTurnCannotOverwriteNewerAnswer() async {
        let turn = AskTurn()
        var resume: CheckedContinuation<Void, Never>?
        turn.send("first") { _ in
            await withCheckedContinuation { resume = $0 }
            return SearchCategory.all
        }
        while resume == nil { await Task.yield() }
        turn.send("second") { _ in throw AskFailure.busy }
        while turn.loading { await Task.yield() }
        resume?.resume()
        await Task.yield()
        XCTAssertTrue(turn.suggestions.isEmpty)
        XCTAssertEqual(turn.failure, .busy)
    }
}
