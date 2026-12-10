import Foundation
import ObjectiveC
import XCTest

/// Test-host guard: no test may reach a paid Google endpoint.
///
/// Loaded as the test bundle's `NSPrincipalClass`, so it is installed before the first test.
/// It intercepts every request to `*.googleapis.com` / `maps.google.com` made through
/// `URLSession.shared` or any session built from `.default` / `.ephemeral` configurations,
/// answers it with an error without touching the network, and fails the test that made it.
/// A test that sets its own `protocolClasses` must keep the guard after its fixture
/// (`[Fixture.self] + (config.protocolClasses ?? []).filter { $0 == BlockGoogleURLProtocol.self }`),
/// so a fixture answers what it stubs and anything it lets through still can't reach Google.
/// `GoogleNetworkGuardTests.testCustomProtocolListsKeepTheGuard` enforces it.
@objc(GoogleNetworkGuard)
final class GoogleNetworkGuard: NSObject, XCTestObservation {
    override init() {
        super.init()
        URLProtocol.registerClass(BlockGoogleURLProtocol.self)
        Self.swizzleConfigurations()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    /// Hits are not cleared when a test starts: one that lands late (an un-awaited task from
    /// the previous test) is blamed on whichever test is running, and still counted below.
    func testCaseDidFinish(_ testCase: XCTestCase) {
        let hits = BlockGoogleURLProtocol.reset()
        guard !hits.isEmpty else { return }
        BlockGoogleURLProtocol.addUnexpected(hits.count)
        testCase.record(XCTIssue(type: .assertionFailure,
                                 compactDescription: "Live Google call attempted: \(hits.joined(separator: ", "))"))
    }

    /// Backstop for a failure recorded too late to stick to its test: the run itself fails.
    func testBundleDidFinish(_ testBundle: Bundle) {
        let unexpected = BlockGoogleURLProtocol.unexpectedTotal + BlockGoogleURLProtocol.reset().count
        print("GoogleNetworkGuard: blocked Google requests total=\(BlockGoogleURLProtocol.total) probes=\(BlockGoogleURLProtocol.probes) unexpected=\(unexpected)")
        if unexpected > 0 {
            fatalError("GoogleNetworkGuard: \(unexpected) live Google request(s) attempted during tests")
        }
    }

    private static func swizzleConfigurations() {
        let meta: AnyClass = object_getClass(URLSessionConfiguration.self)!
        for (original, replacement) in [
            (#selector(getter: URLSessionConfiguration.default), #selector(URLSessionConfiguration.guarded_default)),
            (#selector(getter: URLSessionConfiguration.ephemeral), #selector(URLSessionConfiguration.guarded_ephemeral)),
        ] {
            guard let a = class_getClassMethod(meta, original), let b = class_getClassMethod(meta, replacement) else { continue }
            method_exchangeImplementations(a, b)
        }
    }
}

extension URLSessionConfiguration {
    // After the exchange, calling these names runs the originals.
    @objc dynamic class func guarded_default() -> URLSessionConfiguration {
        let config = guarded_default()
        config.protocolClasses = [BlockGoogleURLProtocol.self] + (config.protocolClasses ?? [])
        return config
    }

    @objc dynamic class func guarded_ephemeral() -> URLSessionConfiguration {
        let config = guarded_ephemeral()
        config.protocolClasses = [BlockGoogleURLProtocol.self] + (config.protocolClasses ?? [])
        return config
    }
}

final class BlockGoogleURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hits: [String] = []
    nonisolated(unsafe) private static var _total = 0
    nonisolated(unsafe) private static var _unexpected = 0

    static var total: Int { lock.lock(); defer { lock.unlock() }; return _total }
    static var unexpectedTotal: Int { lock.lock(); defer { lock.unlock() }; return _unexpected }
    static func addUnexpected(_ n: Int) { lock.lock(); _unexpected += n; lock.unlock() }

    /// Google itself, or Kova's Google proxy (`/functions/v1/google` on any Supabase host),
    /// which bills the same key server-side.
    static func isGoogle(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
        // The Supabase `google` edge function: a miss there is a Google call on the server.
        if url?.path.lowercased().hasPrefix("/functions/v1/google") == true { return true }
        return host.hasSuffix("googleapis.com") || host == "maps.google.com" || host == "maps.googleapis.com"
    }

    @discardableResult
    static func reset() -> [String] {
        lock.lock(); defer { lock.unlock() }
        let h = hits
        hits = []
        return h
    }

    override class func canInit(with request: URLRequest) -> Bool { isGoogle(request.url) }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    /// The self-test's deliberate requests: counted apart, so they can't mask a real hit.
    nonisolated(unsafe) private static var _probes = 0
    static var probes: Int { lock.lock(); defer { lock.unlock() }; return _probes }

    override func startLoading() {
        Self.lock.lock()
        if request.url?.path.hasSuffix("/guard-probe") == true {
            Self._probes += 1
            Self.lock.unlock()
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        Self.hits.append("\(request.url?.host ?? "")\(request.url?.path ?? "")")
        Self._total += 1
        Self.lock.unlock()
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
