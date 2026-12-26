import CoreLocation
import SwiftUI
import UIKit
import XCTest
@testable import Waypoint

/// The camera's sheet, up in the test app's own window, with its pictures served from here: what
/// it asks for as the phone is locked and unlocked, scene notifications and all.
@MainActor
final class TrafficCameraSheetTests: XCTestCase {
    private var window: UIWindow?
    private var scene: UIWindowScene!
    private let realScenes = PhoneScreen.scenes
    private let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CameraPictures.self, BlockGoogleURLProtocol.self]
        return URLSession(configuration: configuration)
    }()

    override func setUp() async throws {
        guard #available(iOS 27, *) else { throw XCTSkip("AsyncImage takes a session from iOS 27") }
        CameraPictures.reset()
        for _ in 0..<300 where scene == nil {
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            if scene == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        try XCTSkipIf(scene == nil, "The test app has no window scene")
    }

    override func tearDown() async throws {
        PhoneScreen.scenes = realScenes
        window?.rootViewController?.dismiss(animated: false)
        window?.isHidden = true
        window = nil
    }

    func testPutUpInTheBackgroundItLoadsNothingThenOnePictureOnReturn() async throws {
        PhoneScreen.scenes = { [(true, .background)] }
        let sheet = try await present(refreshSeconds: 60)
        await pause(milliseconds: 300)
        XCTAssertNotNil(sheet.view.window)
        XCTAssertEqual(CameraPictures.asked.count, 0)

        let returned = unlock()
        await wait("a picture on return") { !CameraPictures.asked.isEmpty }
        await pause(milliseconds: 300)
        XCTAssertEqual(CameraPictures.asked.count, 1, "One return, though the scene comes forward and then activates")
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(CameraPictures.asked.first), returned)
    }

    func testLockedWithCarPlayInFrontItStopsUntilTheReturn() async throws {
        PhoneScreen.scenes = { [(true, .foregroundActive), (false, .foregroundActive)] }
        _ = try await present(refreshSeconds: 0.1)
        await wait("a picture per interval") { CameraPictures.asked.count >= 3 }

        // The phone's scene goes. The car's comes forward: not a window scene, and a real one can't
        // be made here, so its notification names none.
        PhoneScreen.scenes = { [(true, .background), (false, .foregroundActive)] }
        let locked = Self.stamp()
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: nil)
        // Five intervals. A picture asked for before the lock may still be on its way at first.
        await pause(milliseconds: 100)
        let count = CameraPictures.asked.count
        await pause(milliseconds: 400)
        XCTAssertEqual(CameraPictures.asked.count, count)
        XCTAssertTrue(CameraPictures.asked.allSatisfy { $0 <= locked }, "Nothing newer than the lock")

        let returned = unlock()
        await wait("a new picture on return") { CameraPictures.asked.count > count }
        let sinceReturn = CameraPictures.asked.dropFirst(count)
        XCTAssertTrue(sinceReturn.allSatisfy { $0 >= returned }, "not the one from before the lock")
    }

    // MARK: Helpers

    private func present(refreshSeconds: Double) async throws -> UIViewController {
        let camera = SpeedCamera(id: UUID(), coordinate: .init(latitude: 40.75, longitude: -73.98), headingDegrees: 0,
                                 beamAngle: 360, rangeMeters: 100, type: .trafficCamera, name: "Test",
                                 liveImageURL: CameraPictures.address)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        self.window = window
        guard #available(iOS 27, *) else { throw XCTSkip("AsyncImage takes a session from iOS 27") }
        let sheet = UIHostingController(rootView: TrafficCameraSheet(camera: camera, refreshSeconds: refreshSeconds)
            .asyncImageURLSession(session))
        window.rootViewController?.present(sheet, animated: false)
        await wait("the sheet") { sheet.viewIfLoaded?.window != nil }
        return sheet
    }

    /// The scene's two notifications, in the order iOS sends them. Returns the time, as a stamp.
    private func unlock() -> Int {
        let now = Self.stamp()
        // The scene still reads as in the background while the first is posted.
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        PhoneScreen.scenes = { [(true, .foregroundActive), (false, .foregroundActive)] }
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: scene)
        return now
    }

    private static func stamp() -> Int { Int(Date().timeIntervalSince1970 * 1_000) }

    private func pause(milliseconds: Int) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                      until isTrue: @escaping () -> Bool) async {
        for _ in 0..<500 where !isTrue() { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(isTrue(), what, file: file, line: line)
    }
}

/// Answers for the test's camera, and keeps the `t` of every picture asked for.
private final class CameraPictures: URLProtocol {
    static let host = "camera.invalid"
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stamps: [Int] = []
    nonisolated(unsafe) private static var path = "/"

    static var asked: [Int] { lock.withLock { stamps } }
    static var address: URL? { lock.withLock { URL(string: "https://\(host)\(path)") } }
    /// A new address too, so a sheet still closing from the last test isn't counted.
    static func reset() {
        lock.withLock {
            stamps = []
            path = "/\(UUID().uuidString).png"
        }
    }

    private static let png = Data(base64Encoded:
        "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==")!

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                                    headerFields: ["Content-Type": "image/png"]) else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        Self.lock.withLock {
            guard url.path == Self.path else { return }
            Self.stamps.append(items?.first { $0.name == "t" }?.value.flatMap(Int.init) ?? 0)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.png)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
