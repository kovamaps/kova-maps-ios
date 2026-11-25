import Foundation
import ObjectiveC
import XCTest

/// Test-host guard: no test may reach a paid Google endpoint.
///
/// Loaded as the test bundle's `NSPrincipalClass`, so it is installed before the first test.
/// It intercepts every request to `*.googleapis.com` / `maps.google.com` made through
/// `URLSession.shared` or any session built from `.default` / `.ephemeral` configurations,
/// answers it with an error without touching the network, and fails the test that made it.
@objc(GoogleNetworkGuard)
final class GoogleNetworkGuard: NSObject, XCTestObservation {
    override init() {
        super.init()
        URLProtocol.registerClass(BlockGoogleURLProtocol.self)
        Self.swizzleConfigurations()
        XCTestObservationCenter.shared.addTestObserver(self)
    }

    func testCaseWillStart(_ testCase: XCTestCase) {
        BlockGoogleURLProtocol.reset()
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        let hits = BlockGoogleURLProtocol.reset()
        guard !hits.isEmpty, !testCase.name.contains("GoogleNetworkGuardTests") else { return }
        testCase.record(XCTIssue(type: .assertionFailure,
                                 compactDescription: "Live Google call attempted: \(hits.joined(separator: ", "))"))
    }

    func testBundleDidFinish(_ testBundle: Bundle) {
        print("GoogleNetworkGuard: total blocked Google requests = \(BlockGoogleURLProtocol.total)")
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
    nonisolated(unsafe) private(set) static var total = 0

    static func isGoogle(_ url: URL?) -> Bool {
        guard let host = url?.host?.lowercased() else { return false }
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

    override func startLoading() {
        Self.lock.lock()
        Self.hits.append("\(request.url?.host ?? "")\(request.url?.path ?? "")")
        Self.total += 1
        Self.lock.unlock()
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
