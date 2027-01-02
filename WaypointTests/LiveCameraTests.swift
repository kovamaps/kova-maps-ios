import CoreLocation
import SwiftUI
import UIKit
import XCTest
@testable import Waypoint

final class LiveCameraListTests: XCTestCase {
    private func camera(_ key: String, _ lat: Double, _ lon: Double, feed: LiveCameraFeed = .austin) -> LiveCamera {
        LiveCamera(feed: feed, key: key, latitude: lat, longitude: lon, name: "Camera \(key)")
    }

    /// The agencies whose terms are settled, and none that are held (docs/traffic-cameras.md).
    func testTheBundledListHasOnlyTheClearedAgencies() throws {
        let url = try XCTUnwrap(Bundle.main.url(forResource: "LiveTrafficCameras", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let feeds = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(feeds.keys), Set(LiveCameraFeed.allCases.map(\.rawValue)).subtracting(["nyc"]))
        XCTAssertTrue(Set(feeds.keys).isDisjoint(with: ["london", "hongkong", "iowa"]))

        let cameras = LiveCameraList.decode(data)
        let rows = feeds.values.compactMap { ($0 as? [String: Any])?["cameras"] as? [Any] }.reduce(0) { $0 + $1.count }
        XCTAssertGreaterThan(cameras.count, 6_000)
        XCTAssertEqual(cameras.count, rows, "every row's key passes its agency's check")
        XCTAssertEqual(Set(cameras.map(\.id)).count, cameras.count)
        for camera in cameras where camera.feed != .singapore {
            XCTAssertEqual(camera.feed.address(key: camera.key)?.scheme, "https", camera.id)
        }
    }

    func testAKeyThatCouldPointElsewhereIsLeftOut() {
        let list = """
        {"austin":{"cameras":[[3026000,-9774000,"12","Good"],[3026000,-9774000,"12/../x","Path"],[3026000,-9774000,"12\\n","Line"],[9900000,0,"13","Off the globe"]]},
         "caltrans":{"cameras":[[3400000,-11800000,"7/i5-at-main","Good","Looking north"],[3400000,-11800000,"7/a/b","Deep"]]},
         "london":{"cameras":[[5150000,0,"1","Not one of ours"]]}, "nyc":{"cameras":[[4075000,-7398000,"1","Not bundled"]]}}
        """
        let cameras = LiveCameraList.decode(Data(list.utf8))
        XCTAssertEqual(cameras.map(\.id).sorted(), ["austin-12", "caltrans-7/i5-at-main"])
        XCTAssertEqual(cameras.first { $0.feed == .caltrans }?.view, "Looking north")
        XCTAssertEqual(LiveCameraFeed.caltrans.address(key: "7/i5-at-main")?.absoluteString,
                       "https://cwwp2.dot.ca.gov/data/d7/cctv/image/i5-at-main/i5-at-main.jpg")
    }

    func testNewYorksListKeepsOnlineCamerasInTheCity() throws {
        func row(_ n: Int, lat: String = "40.75", lon: String = "-73.94", online: String = "true", host: String = "https://webcams.nyctmc.org/x") -> String {
            #"{"id":"0b0c1a2e-0000-4000-8000-00000000000\#(n)","name":"\#(n)","latitude":\#(lat),"longitude":\#(lon),"isOnline":"\#(online)","imageUrl":"\#(host)"}"#
        }
        let rows = [row(1), row(2, online: "false"), row(3, lat: "1e300"), row(4, lon: "-500"), row(5, host: "http://insecure.example/x"),
                    #"{"id":"not-a-uuid","name":"6","latitude":40.75,"longitude":-73.94,"isOnline":"true","imageUrl":"https://webcams.nyctmc.org/x"}"#]
        XCTAssertEqual(try LiveCameraList.decodeNYC(Data("[\(rows.joined(separator: ","))]".utf8)).map(\.name), ["1"])
    }

    func testTheStripIsTheNearestPolesOneCardEach() {
        let centre = CLLocationCoordinate2D(latitude: 30, longitude: -97)
        // Twenty poles going away to the north, the nearest with a second camera on it.
        var cameras = (0..<20).map { camera("\($0)", 30 + Double($0) * 0.01, -97) }
        cameras.append(camera("100", 30.00005, -97))
        let sites = LiveCameraList.nearest(cameras.shuffled(), to: centre)
        XCTAssertEqual(sites.count, LiveCameraList.maxShown)
        XCTAssertEqual(sites.map(\.camera.key), (0..<12).map(String.init))
        XCTAssertEqual(sites.map(\.views), [2] + Array(repeating: 1, count: 11))
        XCTAssertEqual(Set(LiveCameraList.views(at: cameras[0], in: cameras).map(\.key)), ["0", "100"])
    }

    func testARoutesCamerasComeInTheOrderYouMeetThem() {
        // East, then north.
        let line = [CLLocationCoordinate2D(latitude: 30, longitude: -97.10), .init(latitude: 30, longitude: -97.00), .init(latitude: 30.10, longitude: -97.00)]
        let cameras = [camera("3", 30.05, -97.0003), camera("1", 30.0003, -97.08), camera("2", 30.0003, -97.02),
                       camera("9", 30.0020, -97.05) /* 220 m off */, camera("8", 31, -97)]
        let along = LiveCameraList.along(line, cameras: cameras)
        XCTAssertEqual(along.map(\.camera.key), ["1", "2", "3"])
        XCTAssertTrue(LiveCameraList.along([], cameras: cameras).isEmpty)
        XCTAssertEqual(LiveCameraList.along(line.reversed(), cameras: cameras).map(\.camera.key), ["3", "2", "1"])
    }

    func testAFlatCardIsNotAPicture() {
        func pixels(flat share: Double, _ colour: [UInt8]) -> [UInt8] {
            let same = Int(share * 1_000)
            var rgba: [UInt8] = []
            for i in 0..<1_000 {
                let pixel: [UInt8] = i < same ? colour : [UInt8(i % 251), UInt8(i % 83), UInt8(i % 47)]
                rgba += pixel + [255]
            }
            return rgba
        }
        XCTAssertTrue(LiveCameraList.isNotice(rgba: pixels(flat: 0.95, [30, 60, 120])))
        XCTAssertTrue(LiveCameraList.isNotice(rgba: pixels(flat: 0.65, [255, 255, 255])), "a white one with more writing")
        XCTAssertFalse(LiveCameraList.isNotice(rgba: pixels(flat: 0.72, [4, 4, 4])), "a street at night")
        XCTAssertFalse(LiveCameraList.isNotice(rgba: pixels(flat: 0.2, [120, 120, 120])))
        XCTAssertFalse(LiveCameraList.isNotice(rgba: []))
    }

    func testSingaporesPicturesComeOnlyFromItsOwnServer() {
        let answer = """
        {"items":[{"cameras":[{"camera_id":"1001","image":"https://images.data.gov.sg/a.jpg"},{"camera_id":"1002","image":"https://elsewhere.example/b.jpg"}]}]}
        """
        XCTAssertEqual(LiveCameraPictures.singaporeAddresses(Data(answer.utf8)).mapValues(\.absoluteString), ["1001": "https://images.data.gov.sg/a.jpg"])
        XCTAssertTrue(LiveCameraPictures.singaporeAddresses(Data("nonsense".utf8)).isEmpty)
    }

    func testAnOpenCameraIsBroughtAboveItsPicture() throws {
        let middle = CLLocationCoordinate2D(latitude: 34, longitude: -118)
        let tall = 10_000 * 2 * tan(Double.pi / 8)
        func north(_ share: Double) -> CLLocationCoordinate2D { .init(latitude: 34 + share * tall / 111_320, longitude: -118) }
        func centre(_ at: CLLocationCoordinate2D, heading: Double = 0) -> CLLocationCoordinate2D? {
            LiveCamerasModel.centre(showing: at, from: middle, distance: 10_000, heading: heading, pitch: 0)
        }
        XCTAssertNil(centre(north(0.1)), "already in the clear")
        // Under the dock: the map moves, and the camera is then in the clear.
        let moved = try XCTUnwrap(centre(north(-0.3)))
        XCTAssertNil(LiveCamerasModel.centre(showing: north(-0.3), from: moved, distance: 10_000, heading: 0, pitch: 0))
        // Turned half round, south is up the screen.
        XCTAssertNil(centre(north(-0.1), heading: 180))
        XCTAssertNotNil(centre(north(0.1), heading: 180))
    }
}

@MainActor
final class LiveCamerasModelTests: XCTestCase {
    private func camera(_ key: Int, _ lat: Double, _ lon: Double = -97) -> LiveCamera {
        LiveCamera(feed: .austin, key: "\(key)", latitude: lat, longitude: lon, name: "Camera \(key)")
    }

    private func model(_ cameras: [LiveCamera]) -> LiveCamerasModel {
        LiveCamerasModel(readBundle: { cameras }, session: BlockedSession.make(), pictures: LiveCameraPictures(session: BlockedSession.make()),
                         nycCache: DiskCache(name: "live-camera-tests-\(UUID().uuidString)", ttl: 1, retention: 1))
    }

    private func window(_ lat: Double = 30, zoom: Double, reach: Double = 20_000) -> LiveCamerasModel.Window {
        let centre = CLLocationCoordinate2D(latitude: lat, longitude: -97)
        return .init(box: CameraBox(around: centre, metres: reach), centre: centre, zoom: zoom)
    }

    func testATripsPickIsForThatTripOnly() {
        XCTAssertFalse(LiveCamerasModel.isOn(layer: false, trip: nil, isNavigating: false), "a clean map to begin with")
        XCTAssertFalse(LiveCamerasModel.isOn(layer: false, trip: nil, isNavigating: true))
        XCTAssertTrue(LiveCamerasModel.isOn(layer: false, trip: true, isNavigating: true))
        XCTAssertFalse(LiveCamerasModel.isOn(layer: false, trip: true, isNavigating: false), "not on the map afterwards")
        XCTAssertFalse(LiveCamerasModel.isOn(layer: true, trip: false, isNavigating: true))
        XCTAssertTrue(LiveCamerasModel.isOn(layer: true, trip: nil, isNavigating: true))
    }

    func testOffItReadsNothing() {
        let model = model([camera(1, 30)])
        model.mapMoved(to: window(zoom: 14))
        XCTAssertNil(model.bundleWork)
        XCTAssertTrue(model.all.isEmpty)
        XCTAssertTrue(model.sites.isEmpty)
    }

    func testCountsFarOutPicturesCloseIn() async {
        let model = model((0..<30).map { camera($0, 30 + Double($0) * 0.002) })
        model.mapMoved(to: window(zoom: 9))
        model.show(.browse)
        XCTAssertEqual(model.status, .loading)
        await model.bundleWork?.value
        XCTAssertEqual(model.status, .far)
        XCTAssertEqual(model.count, 30)
        XCTAssertTrue(model.sites.isEmpty)
        model.mapMoved(to: window(zoom: 13))
        XCTAssertEqual(model.status, .ready)
        XCTAssertEqual(model.sites.count, 12)
        XCTAssertEqual(model.sites.first?.camera.key, "0")
        model.show(.off)
        XCTAssertTrue(model.sites.isEmpty)
        XCTAssertEqual(model.count, 0)
    }

    func testTheStripHoldsStillUnderAnOpenPicture() async throws {
        let model = model((0..<30).map { camera($0, 30 + Double($0) * 0.002) })
        model.mapMoved(to: window(zoom: 13))
        model.show(.browse)
        await model.bundleWork?.value
        model.open(model.sites[3].camera)
        XCTAssertEqual(model.neighbour(1)?.key, "4")
        XCTAssertEqual(model.neighbour(-1)?.key, "2")
        model.mapMoved(to: window(30.05, zoom: 13))
        XCTAssertEqual(model.sites.first?.camera.key, "0")
        model.close()
        XCTAssertEqual(model.sites.first?.camera.key, "25")
        // One tapped away from the strip: the strip becomes those around it.
        model.open(try XCTUnwrap(model.camera(id: "austin-2")))
        XCTAssertEqual(model.sites.first?.camera.key, "2")
    }

    func testACameraGoneByLeavesTheDrivesStrip() async {
        let model = model((1...5).map { camera($0, 30 + Double($0) * 0.01) } + [camera(9, 30.03, -96.9)])
        let line = [CLLocationCoordinate2D(latitude: 30, longitude: -97), .init(latitude: 30.1, longitude: -97)]
        model.show(.drive(id: UUID(), revision: 0), line: line)
        await model.bundleWork?.value
        await model.routeWork?.value
        XCTAssertEqual(model.sites.map(\.camera.key), ["1", "2", "3", "4", "5"])
        model.drove(to: .init(latitude: 30.025, longitude: -97))
        XCTAssertEqual(model.sites.map(\.camera.key), ["3", "4", "5"])
        XCTAssertEqual(model.count, 3)
        model.show(.browse)
        XCTAssertNil(model.open)
    }
}

/// A camera's picture on screen: what it asks an agency for as the phone is locked and unlocked.
@MainActor
final class LiveCameraPictureTests: XCTestCase {
    private var window: UIWindow?
    private var scene: UIWindowScene!
    private let realScenes = PhoneScreen.scenes
    private let camera = LiveCamera(feed: .austin, key: "1", latitude: 30, longitude: -97, name: "Test")

    override func setUp() async throws {
        AgencyPictures.reset()
        for _ in 0..<300 where scene == nil {
            scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
            if scene == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        try XCTSkipIf(scene == nil, "The test app has no window scene")
    }

    override func tearDown() async throws {
        PhoneScreen.scenes = realScenes
        window?.isHidden = true
        window = nil
    }

    private func show(every seconds: TimeInterval) -> LiveCameraPictures {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AgencyPictures.self]
        let pictures = LiveCameraPictures(session: URLSession(configuration: configuration))
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: LiveCameraImage(camera: camera, pictures: pictures, seconds: seconds, fills: true))
        window.makeKeyAndVisible()
        self.window = window
        return pictures
    }

    func testPutUpInTheBackgroundItLoadsNothingThenOnePictureOnReturn() async {
        PhoneScreen.scenes = { [(true, .background)] }
        let pictures = show(every: 60)
        await pause(300)
        XCTAssertEqual(AgencyPictures.asked.count, 0)
        unlock()
        await wait("a picture on return") { pictures.frames[self.camera.id]?.image != nil }
        await pause(300)
        XCTAssertEqual(AgencyPictures.asked.count, 1)
        XCTAssertEqual(AgencyPictures.asked.first?.host, "cctv.austinmobility.io")
        XCTAssertTrue(AgencyPictures.asked.first?.query?.hasPrefix("t=") == true, "a new address each time")
    }

    func testLockedWithCarPlayInFrontItStopsUntilTheReturn() async {
        PhoneScreen.scenes = { [(true, .foregroundActive), (false, .foregroundActive)] }
        _ = show(every: 0.1)
        await wait("a picture per interval") { AgencyPictures.asked.count >= 3 }
        PhoneScreen.scenes = { [(true, .background), (false, .foregroundActive)] }
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: scene)
        await pause(150)
        let count = AgencyPictures.asked.count
        await pause(400)
        XCTAssertEqual(AgencyPictures.asked.count, count)
        unlock()
        await wait("a new picture on return") { AgencyPictures.asked.count > count }
    }

    func testAFailedRefreshKeepsTheLastPicture() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [AgencyPictures.self]
        let pictures = LiveCameraPictures(session: URLSession(configuration: configuration))
        await pictures.load(camera)
        XCTAssertEqual(pictures.frames[camera.id]?.failed, false)
        AgencyPictures.fails = true
        await pictures.load(camera)
        XCTAssertEqual(pictures.frames[camera.id]?.failed, true)
        XCTAssertNotNil(pictures.frames[camera.id]?.image)
    }

    private func unlock() {
        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: scene)
        PhoneScreen.scenes = { [(true, .foregroundActive)] }
        NotificationCenter.default.post(name: UIScene.didActivateNotification, object: scene)
    }

    private func pause(_ milliseconds: Int) async { try? await Task.sleep(for: .milliseconds(milliseconds)) }

    private func wait(_ what: String, file: StaticString = #filePath, line: UInt = #line, until isTrue: () -> Bool) async {
        for _ in 0..<500 where !isTrue() { await pause(10) }
        XCTAssertTrue(isTrue(), what, file: file, line: line)
    }
}

/// No network at all.
private enum BlockedSession {
    static func make() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [Refuses.self]
        return URLSession(configuration: configuration)
    }

    private final class Refuses: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
        override func stopLoading() {}
    }
}

/// An agency's server: a picture with something in it, or an error.
private final class AgencyPictures: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var urls: [URL] = []
    nonisolated(unsafe) private static var failing = false

    static var asked: [URL] { lock.withLock { urls } }
    static var fails: Bool {
        get { lock.withLock { failing } }
        set { lock.withLock { failing = newValue } }
    }
    static func reset() { lock.withLock { urls = []; failing = false } }

    private static let picture: Data = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48)).pngData { context in
        for x in 0..<16 { for y in 0..<12 {
            UIColor(hue: CGFloat(x * 12 + y) / 192, saturation: 0.8, brightness: 0.7, alpha: 1).setFill()
            context.fill(CGRect(x: x * 4, y: y * 4, width: 4, height: 4))
        } }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        Self.lock.withLock { Self.urls.append(url) }
        let response = HTTPURLResponse(url: url, statusCode: Self.fails ? 503 : 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.picture)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
