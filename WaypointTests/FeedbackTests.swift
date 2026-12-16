import Supabase
import XCTest
@testable import Waypoint

final class FeedbackScreenshotTests: XCTestCase {
    func testUploadRefusalsPreserveFeedbackText() {
        for status in ["400", "403", "413", "415", "422", "429"] {
            let error = StorageError(statusCode: status, message: "Refused")
            XCTAssertEqual(SupabaseBackend.screenshotUploadFailure(error), .sendText)
        }
        XCTAssertEqual(SupabaseBackend.screenshotUploadFailure(
            StorageError(statusCode: "500", message: "Screenshot upload limit reached")
        ), .sendText)
        XCTAssertEqual(SupabaseBackend.screenshotUploadFailure(
            StorageError(statusCode: "400", message: "The resource already exists")
        ), .alreadyUploaded)
        XCTAssertEqual(SupabaseBackend.screenshotUploadFailure(
            StorageError(statusCode: "503", message: "Unavailable")
        ), .retry)
    }

    func testGatewayRefusalsWithoutStorageJSONPreserveText() throws {
        let url = try XCTUnwrap(URL(string: "https://storage.example.test/screenshot"))
        for status in [403, 413, 429, 503] {
            let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
            let error = HTTPError(data: Data("Gateway response".utf8), response: response)
            XCTAssertEqual(SupabaseBackend.screenshotUploadFailure(error), status == 503 ? .retry : .sendText)
        }
    }

    func testAnonymousUploadProofSurvivesQueueRetries() throws {
        var report = FeedbackReport(kind: .bug, message: "Example", screenshot: Data([1]))
        report.screenshotProof = try XCTUnwrap(UUID(uuidString: "10203040-5060-4070-8090-a0b0c0d0e0f0"))
        let queued = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(FeedbackReport.self, from: queued)
        let proof = SupabaseBackend.screenshotProofHeader(try XCTUnwrap(decoded.screenshotProof))
        XCTAssertEqual(proof, "10203040506040708090a0b0c0d0e0f0")
        XCTAssertEqual(SupabaseBackend.screenshotProofDigest(proof),
                       "ba22e934a67c81d7981f3acf83720c8daa18c42ca0e0111b7b4a72fa53aec004")
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: queued) as? [String: Any])
        let legacy = try JSONSerialization.data(withJSONObject: json.filter { $0.key != "screenshotProof" })
        XCTAssertNil(try JSONDecoder().decode(FeedbackReport.self, from: legacy).screenshotProof)
    }
}

final class FeedbackDiagnosticsTests: XCTestCase {
    private let info: [String: Any] = ["CFBundleShortVersionString": "1.2.3", "CFBundleVersion": "45"]

    func testBuildsAppAndDeviceFacts() {
        let d = FeedbackDiagnostics.build(
            info: info, osVersion: "26.1", deviceModel: "iPhone17,1", mapMode: "transit",
            location: nil, includeLocation: false, locale: Locale(identifier: "en_US")
        )
        XCTAssertEqual(d.appVersion, "1.2.3")
        XCTAssertEqual(d.appBuild, "45")
        XCTAssertEqual(d.osVersion, "26.1")
        XCTAssertEqual(d.deviceModel, "iPhone17,1")
        XCTAssertEqual(d.renderer, "mapbox")
        XCTAssertEqual(d.mapMode, "transit")
        XCTAssertEqual(d.locale, "en_US")
    }

    func testLocationOmittedUnlessOptedIn() {
        let d = FeedbackDiagnostics.build(
            info: info, osVersion: "26", deviceModel: "x", mapMode: nil,
            location: (40.748817, -73.985428), includeLocation: false
        )
        XCTAssertNil(d.approximateLatitude)
        XCTAssertNil(d.approximateLongitude)
        let json = String(decoding: try! JSONEncoder().encode(d), as: UTF8.self)
        XCTAssertFalse(json.contains("40.7"))
    }

    func testLocationIsRoundedWhenOptedIn() {
        let d = FeedbackDiagnostics.build(
            info: info, osVersion: "26", deviceModel: "x", mapMode: nil,
            location: (40.748817, -73.985428), includeLocation: true
        )
        XCTAssertEqual(d.approximateLatitude, 40.75)
        XCTAssertEqual(d.approximateLongitude, -73.99)
    }

    func testMissingInfoFallsBack() {
        let d = FeedbackDiagnostics.build(info: nil, osVersion: "26", deviceModel: "x", mapMode: nil, location: nil, includeLocation: false)
        XCTAssertEqual(d.appVersion, "unknown")
        XCTAssertEqual(d.appBuild, "unknown")
    }

    func testEncodesSnakeCaseKeys() throws {
        let d = FeedbackDiagnostics.build(info: info, osVersion: "26", deviceModel: "x", mapMode: "explore", location: nil, includeLocation: false)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(d)) as? [String: Any]
        XCTAssertEqual(object?["app_version"] as? String, "1.2.3")
        XCTAssertEqual(object?["map_mode"] as? String, "explore")
    }
}

final class FeedbackValidationTests: XCTestCase {
    func testEmptyOrWhitespaceMessageIsInvalid() {
        XCTAssertEqual(FeedbackDraft(message: "").validationError, .emptyMessage)
        XCTAssertEqual(FeedbackDraft(message: "  \n ").validationError, .emptyMessage)
    }

    func testMessageLengthLimit() {
        XCTAssertNil(FeedbackDraft(message: String(repeating: "a", count: 4000)).validationError)
        XCTAssertEqual(FeedbackDraft(message: String(repeating: "a", count: 4001)).validationError, .messageTooLong)
    }

    func testContactIsOptionalButMustLookLikeAnEmail() {
        XCTAssertNil(FeedbackDraft(message: "hi", contact: "").validationError)
        XCTAssertNil(FeedbackDraft(message: "hi", contact: " me@example.com ").validationError)
        for bad in ["me", "me@", "@example.com", "me@example", "me@@example.com", "m e@example.com", "me@.com"] {
            XCTAssertEqual(FeedbackDraft(message: "hi", contact: bad).validationError, .invalidContact, bad)
        }
    }

    func testKindRawValuesMatchSchema() {
        XCTAssertEqual(FeedbackKind.allCases.map(\.rawValue), ["bug", "idea", "map_data", "other"])
    }
}

private final class FakeSender: FeedbackSending, @unchecked Sendable {
    var isConfigured = true
    var shouldFail = false
    var error: Error = URLError(.notConnectedToInternet)
    var sent: [UUID] = []
    var attemptedWriter: String?
    /// Runs as a send starts (an account change landing mid-send).
    var duringSend: (() -> Void)?
    func sendFeedback(_ report: FeedbackReport) async throws {
        attemptedWriter = report.accountID
        duringSend?()
        if shouldFail { throw error }
        sent.append(report.id)
    }
}

final class FeedbackQueueTests: XCTestCase {
    private var directory: URL!

    override func setUp() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("feedback-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    private func report(_ message: String, age: TimeInterval = 0) -> FeedbackReport {
        FeedbackReport(createdAt: Date().addingTimeInterval(-age), kind: .bug, message: message, screenshot: Data([1, 2, 3]))
    }

    func testQueuedReportsSurviveANewQueueInstance() throws {
        try FeedbackQueue(directory: directory).enqueue(report("b", age: 1))
        try FeedbackQueue(directory: directory).enqueue(report("a", age: 10))
        let pending = FeedbackQueue(directory: directory).pending()
        XCTAssertEqual(pending.map(\.message), ["a", "b"], "oldest first")
        XCTAssertEqual(pending.first?.screenshot, Data([1, 2, 3]))
    }

    func testFlushSendsAndRemoves() async throws {
        let queue = FeedbackQueue(directory: directory)
        try queue.enqueue(report("a"))
        let sender = FakeSender()
        let sent = await queue.flush(using: sender)
        XCTAssertEqual(sent, 1)
        XCTAssertEqual(sender.sent.count, 1)
        XCTAssertTrue(queue.pending().isEmpty)
    }

    func testFailedFlushKeepsReportAndCountsAttempt() async throws {
        let queue = FeedbackQueue(directory: directory)
        try queue.enqueue(report("a"))
        let sender = FakeSender()
        sender.shouldFail = true
        await queue.flush(using: sender)
        XCTAssertEqual(queue.pending().first?.attempts, 1)
    }

    func testReportDroppedAfterMaxAttempts() async throws {
        let queue = FeedbackQueue(directory: directory)
        var r = report("a")
        r.attempts = FeedbackQueue.maxAttempts - 1
        try queue.enqueue(r)
        let sender = FakeSender()
        sender.shouldFail = true
        await queue.flush(using: sender)
        XCTAssertTrue(queue.pending().isEmpty)
    }

    func testUnconfiguredBackendLeavesQueueAlone() async throws {
        let queue = FeedbackQueue(directory: directory)
        try queue.enqueue(report("a"))
        let sender = FakeSender()
        sender.isConfigured = false
        await queue.flush(using: sender)
        XCTAssertEqual(queue.pending().first?.attempts, 0)
    }

    func testQueueIsCapped() throws {
        let queue = FeedbackQueue(directory: directory)
        for i in 0..<(FeedbackQueue.maxQueued + 3) {
            try queue.enqueue(report("\(i)", age: Double(100 - i)))
        }
        let pending = queue.pending()
        XCTAssertEqual(pending.count, FeedbackQueue.maxQueued)
        XCTAssertEqual(pending.first?.message, "3", "oldest dropped first")
    }

    // MARK: - Whose report it is

    private func report(_ message: String, by account: String?) -> FeedbackReport {
        var r = report(message)
        r.accountID = account
        return r
    }

    /// Alice is open: her reports and signed-out ones go; Bob's stays for Bob, unsent and
    /// uncounted (his sign-out deletes it).
    func testAFlushSendsOnlyAsTheReportsWriter() async throws {
        let queue = FeedbackQueue(directory: directory)
        let guest = report("guest", by: nil), alice = report("alice", by: "ALICE"), bob = report("bob", by: "bob")
        for r in [guest, alice, bob] { try queue.enqueue(r) }
        let sender = FakeSender()
        let sent = await queue.flush(using: sender, openAccount: "alice")
        XCTAssertEqual(sent, 2)
        XCTAssertEqual(Set(sender.sent), [guest.id, alice.id])
        XCTAssertEqual(queue.pending().map(\.id), [bob.id])
        XCTAssertEqual(queue.pending().first?.attempts, 0)

        // Signed out: Bob's still isn't sent (it would have to go anonymously).
        await queue.flush(using: sender, openAccount: nil)
        XCTAssertEqual(sender.sent.count, 2)
    }

    /// A report queued by an earlier build has no recorded writer: never sent, as anyone.
    func testAReportWithNoRecordedWriterIsDeletedUnsent() async throws {
        let queue = FeedbackQueue(directory: directory)
        var old = report("old")
        old.writerRecorded = nil
        try queue.enqueue(old)
        let sender = FakeSender()
        await queue.flush(using: sender, openAccount: nil)
        XCTAssertTrue(sender.sent.isEmpty)
        XCTAssertTrue(queue.pending().isEmpty)
    }

    /// Sign-out or deletion of Alice: her queued reports go, screenshot files and all; the
    /// guest's and Bob's stay.
    func testPurgeDeletesTheAccountsReportsAndScreenshots() throws {
        let queue = FeedbackQueue(directory: directory)
        let alice = report("alice", by: "alice"), guest = report("guest", by: nil), bob = report("bob", by: "bob")
        var unknown = report("unknown")
        unknown.writerRecorded = nil
        for r in [alice, guest, bob, unknown] { try queue.enqueue(r) }
        queue.purge(accountID: "ALICE")
        XCTAssertEqual(Set(queue.pending().map(\.id)), [guest.id, bob.id])
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(files.contains("\(alice.id.uuidString).json"), "the file holding her screenshot is gone")
        XCTAssertFalse(files.contains("\(unknown.id.uuidString).json"))
    }

    /// The account changes while a send is out: the refusal costs no attempt.
    func testARefusalForAnAccountChangeCostsNoAttempt() async throws {
        let queue = FeedbackQueue(directory: directory)
        try queue.enqueue(report("alice", by: "alice"))
        let sender = FakeSender()
        sender.shouldFail = true
        sender.error = SyncError.accountChanged
        await queue.flush(using: sender, openAccount: "alice")
        XCTAssertEqual(queue.pending().first?.attempts, 0)
    }

    /// Alice signs out while her report's send is out and failing: the purge isn't undone by
    /// the failure writing the report back.
    func testAPurgeDuringASendIsNotUndone() async throws {
        let queue = FeedbackQueue(directory: directory)
        try queue.enqueue(report("alice", by: "alice"))
        let sender = FakeSender()
        sender.shouldFail = true
        sender.duringSend = { queue.purge(accountID: "alice") }
        await queue.flush(using: sender, openAccount: "alice")
        XCTAssertTrue(queue.pending().isEmpty)
    }

    func testCorruptFileIsSkipped() throws {
        let queue = FeedbackQueue(directory: directory)
        try queue.enqueue(report("a"))
        try Data("nope".utf8).write(to: directory.appendingPathComponent("\(UUID().uuidString).json"))
        XCTAssertEqual(queue.pending().map(\.message), ["a"])
    }
}

@MainActor
final class FeedbackServiceTests: XCTestCase {
    func testFailedSubmitAfterAccountChangeDiscardsReportAndScreenshot() async throws {
        try XCTSkipIf(NetworkMonitor.isOffline)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("feedback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let queue = FeedbackQueue(directory: directory)
        let sender = FakeSender()
        sender.shouldFail = true
        sender.duringSend = { AccountSession.advance() }
        let service = FeedbackService(sender: sender, queue: queue, currentAccountID: { "alice" })

        let outcome = await service.submit(FeedbackReport(kind: .bug, message: "old report", screenshot: Data([1, 2, 3])))

        guard case .failed = outcome else { return XCTFail("Expected the failed report to be discarded") }
        XCTAssertEqual(sender.attemptedWriter, "alice")
        XCTAssertEqual(service.cooldownRemaining, 0)
        XCTAssertTrue(queue.pending().isEmpty)
    }

    func testRateLimitsAndQueuesOnFailure() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("feedback-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let sender = FakeSender()
        let service = FeedbackService(sender: sender, queue: FeedbackQueue(directory: directory), now: { clock })

        let first = await service.submit(FeedbackReport(kind: .idea, message: "one"))
        XCTAssertEqual(first, NetworkMonitor.isOffline ? .queued : .sent)

        clock += 10
        let second = await service.submit(FeedbackReport(kind: .idea, message: "two"))
        XCTAssertEqual(second, .rateLimited(secondsLeft: 20))

        clock += 25
        sender.shouldFail = true
        let third = await service.submit(FeedbackReport(kind: .idea, message: "three"))
        XCTAssertEqual(third, .queued)
        XCTAssertEqual(FeedbackQueue(directory: directory).pending().map(\.message).last, "three")
    }
}
