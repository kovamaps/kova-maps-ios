import CoreLocation
import Foundation
import Observation
import OSLog

/// What the Live Cameras layer shows: every camera as a count or a dot, the few whose pictures are
/// in the strip, and the one whose picture is open. Off until somebody turns it on in Layers.
@Observable
@MainActor
final class LiveCamerasModel {
    enum Scope: Equatable, Sendable {
        case off
        case browse
        /// A route's id and geometry revision stand for its line.
        case drive(id: UUID, revision: Int)

        var isDrive: Bool { if case .drive = self { true } else { false } }
    }

    /// What of the map can be seen.
    struct Window: Equatable, Sendable {
        var box: CameraBox
        var centre: CLLocationCoordinate2D
        var zoom: Double

        static func == (a: Self, b: Self) -> Bool {
            a.box == b.box && a.zoom == b.zoom && a.centre.latitude == b.centre.latitude && a.centre.longitude == b.centre.longitude
        }
    }

    enum Status: Equatable {
        case loading
        /// Too far out for pictures: the map has counts.
        case far
        case ready
        /// New York's list couldn't be had.
        case missing
    }

    /// Counts while a region fills the screen, pictures once a city does, and a dot for each camera
    /// once its streets do: midtown Manhattan alone has hundreds.
    nonisolated static let countsZoom = 6.0, picturesZoom = 12.0, dotsZoom = 13.0

    private(set) var scope: Scope = .off
    private(set) var status: Status = .loading
    /// The strip's cameras: nearest the middle of the map, or the rest of the drive's in order.
    private(set) var sites: [LiveCameraSite] = []
    /// How many cameras there are in view, or ahead on the drive.
    private(set) var count = 0
    /// The camera whose picture is open.
    private(set) var open: LiveCamera?
    /// Every camera known, for the map's counts and dots.
    private(set) var all: [LiveCamera] = [] { didSet { revision &+= 1 } }
    private(set) var revision = 0
    /// Tower's switch for toll points and traffic cameras.
    private(set) var isAllowed = RemoteFlags.allows(.tollTrafficCameras)

    let pictures: LiveCameraPictures

    @ObservationIgnored private var window: Window?
    @ObservationIgnored private var line: [CLLocationCoordinate2D] = []
    @ObservationIgnored private var along: [LiveCameraList.Along] = []
    @ObservationIgnored private var follower: RouteLineFollower?
    /// How many of `along` the car has gone by.
    @ObservationIgnored private var passed = 0
    @ObservationIgnored private var bundled: [LiveCamera] = []
    @ObservationIgnored private var nyc: [LiveCamera] = []
    @ObservationIgnored private var hasBundle = false
    @ObservationIgnored private var nycState: (isFresh: Bool, failures: Int, retryAt: Date) = (false, 0, .distantPast)
    @ObservationIgnored private(set) var bundleWork: Task<Void, Never>?
    @ObservationIgnored private(set) var nycWork: Task<Void, Never>?
    @ObservationIgnored private(set) var routeWork: Task<Void, Never>?
    @ObservationIgnored nonisolated(unsafe) private var flagObserver: NSObjectProtocol?

    @ObservationIgnored private let readBundle: @Sendable () -> [LiveCamera]
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let nycCache: DiskCache<[LiveCamera]>

    private static let nycList = URL(string: "https://webcams.nyctmc.org/api/cameras")!
    private static let nycKey = "all"

    init(readBundle: @escaping @Sendable () -> [LiveCamera] = { LiveCameraList.bundled() }, session: URLSession = .shared,
         pictures: LiveCameraPictures? = nil,
         // The list changes rarely: a day-old copy is fine, and a week-old one beats none.
         nycCache: DiskCache<[LiveCamera]> = DiskCache(name: "nyc-live-cameras", ttl: 24 * 3600, retention: 7 * 24 * 3600)) {
        self.readBundle = readBundle
        self.session = session
        self.pictures = pictures ?? LiveCameraPictures()
        self.nycCache = nycCache
        flagObserver = NotificationCenter.default.addObserver(forName: RemoteFlags.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.isAllowed = RemoteFlags.allows(.tollTrafficCameras) }
        }
    }

    deinit {
        if let flagObserver { NotificationCenter.default.removeObserver(flagObserver) }
    }

    // MARK: What to show

    /// The switch in Layers, or on a trip what was picked on the trip card, if anything was. That
    /// pick ends with the trip: cameras shown for a drive don't stay on the map afterwards.
    nonisolated static func isOn(layer: Bool, trip: Bool?, isNavigating: Bool) -> Bool {
        isNavigating ? trip ?? layer : layer
    }

    /// `line` is read only when the scope is a new route.
    func show(_ scope: Scope, line: @autoclosure () -> [CLLocationCoordinate2D] = []) {
        guard scope != self.scope else { return }
        let wasDrive = self.scope.isDrive
        self.scope = scope
        routeWork?.cancel()
        guard scope != .off else {
            clear()
            return
        }
        // A reroute keeps the picture that is open; a trip that starts or ends closes it.
        if wasDrive != scope.isDrive { open = nil }
        (along, passed, follower) = ([], 0, nil)
        if scope.isDrive {
            self.line = line()
            (sites, count, status) = ([], 0, .loading)
        } else {
            self.line = []
        }
        loadBundle()
        loadNYCIfNear()
        refresh()
    }

    private func clear() {
        (sites, count, status, open, line, along, passed, follower) = ([], 0, .loading, nil, [], [], 0, nil)
        pictures.clear()
    }

    /// The map came to rest somewhere.
    func mapMoved(to window: Window) {
        self.window = window
        guard scope == .browse else { return }
        loadNYCIfNear()
        browse()
    }

    /// The car's place on the route: a camera it has gone by leaves the strip.
    func drove(to place: CLLocationCoordinate2D) {
        guard scope.isDrive, !along.isEmpty, let fraction = follower?.fraction(at: place) else { return }
        let gone = along.count { $0.fraction < fraction }
        guard gone != passed else { return }
        passed = gone
        showAhead()
    }

    private func refresh() {
        if scope.isDrive { findAlong() } else { browse() }
    }

    private func browse() {
        guard scope == .browse, hasBundle, let window else { return }
        let inView = window.zoom < Self.countsZoom ? [] : all.filter { window.box.contains($0.coordinate) }
        count = inView.count
        status = window.zoom < Self.picturesZoom ? .far : inView.isEmpty && isNYCMissing ? .missing : .ready
        // The strip holds still under an open picture, so Previous and Next lead back the way they came.
        guard open == nil else { return }
        setSites(status == .far ? [] : LiveCameraList.nearest(inView, to: window.centre))
    }

    private func findAlong() {
        guard hasBundle else { return }
        routeWork?.cancel()
        let asked = scope, line = line, cameras = all
        routeWork = Task { [weak self] in
            let found = await Task.detached(priority: .userInitiated) { LiveCameraList.along(line, cameras: cameras) }.value
            guard !Task.isCancelled, let self, self.scope == asked else { return }
            along = found
            follower = RouteLineFollower(RouteLineMeasure(line))
            passed = min(passed, found.count)
            showAhead()
        }
    }

    private func showAhead() {
        let ahead = along.dropFirst(passed)
        count = ahead.count
        status = ahead.isEmpty && isNYCMissing ? .missing : .ready
        setSites(LiveCameraList.sites(ahead.lazy.map(\.camera), limit: LiveCameraList.maxAlong))
    }

    private func setSites(_ new: [LiveCameraSite]) {
        if sites != new { sites = new }
    }

    // MARK: The open picture

    func open(_ camera: LiveCamera) {
        // One picked on the map, away from the strip's: the strip becomes the ones around it.
        if scope == .browse, !sites.contains(where: { $0.camera.feed == camera.feed
            && LiveCameraList.metres(camera, $0.camera.coordinate) <= LiveCameraList.poleMetres }) {
            let box = CameraBox(around: camera.coordinate, metres: 5_000)
            setSites(LiveCameraList.nearest(all.filter { box.contains($0.coordinate) }, to: camera.coordinate))
        }
        open = camera
    }

    func camera(id: String) -> LiveCamera? { all.first { $0.id == id } }

    /// Where the middle of the map has to go for a camera to show above its own open picture, or
    /// nil where it already does. Framing is the app's 45 degree approximation (`MapboxCameraBridge`).
    nonisolated static func centre(showing camera: CLLocationCoordinate2D, from middle: CLLocationCoordinate2D, distance: Double,
                                   heading: Double, pitch: Double) -> CLLocationCoordinate2D? {
        let tall = max(distance, 1) * 2 * tan(.pi / 8), metres = 111_320.0, perEast = metres * max(cos(camera.latitude * .pi / 180), 0.01)
        let north = (camera.latitude - middle.latitude) * metres / tall
        let east = (camera.longitude - middle.longitude) * perEast / tall
        // In map heights from the middle: up the screen, and across it.
        let turn = heading * .pi / 180
        let up = north * cos(turn) + east * sin(turn), across = east * cos(turn) - north * sin(turn)
        if pitch < 2, (0.0...0.25).contains(up), abs(across) < 0.18 { return nil }
        let lift = 0.13 * tall
        return CLLocationCoordinate2D(latitude: camera.latitude - lift * cos(turn) / metres,
                                      longitude: camera.longitude - lift * sin(turn) / perEast)
    }

    func close() {
        open = nil
        if scope == .browse { browse() }
    }

    /// The other ways the open camera's pole looks, itself among them.
    var views: [LiveCamera] { open.map { LiveCameraList.views(at: $0, in: all) } ?? [] }

    /// The strip's card before or after the open picture's.
    func neighbour(_ step: Int) -> LiveCamera? {
        guard let open, let at = sites.firstIndex(where: {
            $0.camera.feed == open.feed && LiveCameraList.metres(open, $0.camera.coordinate) <= LiveCameraList.poleMetres
        }), sites.indices.contains(at + step) else { return nil }
        return sites[at + step].camera
    }

    // MARK: Loading

    private func loadBundle() {
        guard !hasBundle, bundleWork == nil else { return }
        let read = readBundle
        bundleWork = Task { [weak self] in
            let cameras = await Task.detached(priority: .userInitiated) { read() }.value
            guard let self else { return }
            bundled = cameras
            hasBundle = true
            bundleWork = nil
            publish()
        }
    }

    private func publish() {
        all = bundled + nyc
        refresh()
    }

    private var isNYCMissing: Bool { nyc.isEmpty && nycState.failures > 0 && isNearNYC }

    private var isNearNYC: Bool {
        let area = LiveCameraList.nycArea
        let box = scope.isDrive ? CameraBox(line: line, margin: 200) : window?.box
        guard let box else { return false }
        return box.south <= area.north && box.north >= area.south && box.west <= area.east && box.east >= area.west
    }

    /// New York's list comes from the city, and only when the map or the drive reaches it.
    private func loadNYCIfNear() {
        guard !nycState.isFresh, nycWork == nil, Date() >= nycState.retryAt, isNearNYC else { return }
        nycWork = Task { [weak self] in
            await self?.loadNYC()
            self?.nycWork = nil
        }
    }

    private func loadNYC() async {
        if let cached = await nycCache.cached(forKey: Self.nycKey) {
            nyc = cached.value
            publish()
            if cached.isFresh { nycState.isFresh = true; return }
        }
        var request = URLRequest(url: Self.nycList)
        request.timeoutInterval = 20
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let cameras = try? LiveCameraList.decodeNYC(data), !cameras.isEmpty else {
            Logger.speedCameras.error("NYC traffic camera list unavailable")
            // The next try waits a minute, then ten.
            nycState = (false, nycState.failures + 1, Date().addingTimeInterval(nycState.failures == 0 ? 60 : 600))
            refresh()
            return
        }
        nycState = (true, 0, .distantPast)
        nyc = cameras
        await nycCache.store(cameras, forKey: Self.nycKey)
        publish()
    }
}
