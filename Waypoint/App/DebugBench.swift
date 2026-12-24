#if DEBUG
import MapKit
@_spi(Experimental) import MapboxMaps
import QuartzCore
import UIKit

/// `-WaypointBench launch|sheets|storm|cities|flick|idle` measures one thing and appends a JSON
/// line per result to `Library/Caches/bench.jsonl`, so a change can be compared before and after.
/// Nothing here runs without the flag.
///
/// Used with `-WaypointDebugCamera`, which also keeps the run off Google.
@MainActor
final class DebugBench {
    static let shared = DebugBench()
    nonisolated static let scenario = UserDefaults.standard.string(forKey: "WaypointBench")

    /// What the map screen lets a run do, as its own buttons would.
    struct Actions {
        var search: (Bool) -> Void
        var layers: (Bool) -> Void
        var directory: (Bool) -> Void
        var place: (MKMapItem?) -> Void
        var floor: (Int) -> Void
        /// What is on screen at the end of a storm: search, layers, directory, the card's title.
        var state: () -> String
    }

    var actions: Actions?
    private var map: MapboxMap?
    private var started = false
    /// The view a sheet run is waiting for, and when it came up.
    private var waitingFor: String?
    private var appearedAt = 0.0
    private var mapFrameAt = 0.0
    private var seen: Set<String> = []
    /// Main-thread turns longer than a 50 ms hitch, and the longest.
    private var turnBegan = 0.0, stalled = 0.0, longestTurn = 0.0
    private var gaps: [Double] = [], lastFrame = 0.0
    private var link: CADisplayLink?
    private var foregroundAt = 0.0

    /// Seconds since the process was started, before `main`.
    private static let processStart: Double = {
        var info = kinfo_proc(), size = MemoryLayout<kinfo_proc>.stride
        var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        sysctl(&name, 4, &info, &size, nil, 0)
        let start = info.kp_proc.p_starttime
        return Double(start.tv_sec) + Double(start.tv_usec) / 1e6
    }()

    static func begin() {
        guard scenario != nil else { return }
        shared.watchMainThread()
        mark("appInit")
        NotificationCenter.default.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { shared.foregroundAt = CACurrentMediaTime() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                guard shared.foregroundAt > 0 else { return }
                let from = shared.foregroundAt
                shared.foregroundAt = 0
                Task { await shared.nextFrame(); shared.write("warm", ["ms": (CACurrentMediaTime() - from) * 1_000]) }
            }
        }
    }

    /// A moment in the launch, once each, in milliseconds since the process began.
    static func mark(_ name: String) {
        guard scenario != nil, shared.seen.insert(name).inserted else { return }
        shared.write("launch." + name, ["ms": (Date().timeIntervalSince1970 - processStart) * 1_000])
    }

    static func appeared(_ name: String) {
        guard shared.waitingFor == name else { return }
        shared.waitingFor = nil
        shared.appearedAt = CACurrentMediaTime()
    }

    static func mapFrame() {
        guard scenario != nil else { return }
        shared.mapFrameAt = CACurrentMediaTime()
        mark("firstMapFrame")
    }

    static func mapLoaded(_ map: MapboxMap) {
        guard let scenario, !shared.started else { return }
        shared.started = true
        shared.map = map
        mark("mapLoaded")
        Task { await shared.run(scenario) }
    }

    private func run(_ scenario: String) async {
        await pause(4)
        write("launch.main", ["stalledMs": stalled, "longestMs": longestTurn])
        memory("launch")
        switch scenario {
        case "sheets": await sheets()
        case "storm": await storm()
        case "cities": await cities(hold: 5)
        case "flick": await cities(hold: 0.3)
        case "idle": await idle()
        default: break
        }
        write("done", [:])
    }

    // MARK: Runs

    private func sheets() async {
        guard let actions else { return }
        await pause(4)
        let item = MKMapItem(location: CLLocation(latitude: 40.7527, longitude: -73.9772), address: nil)
        item.name = "Bench Place"
        for round in 0..<6 {
            await open("search", round) { actions.search(true) }
            actions.search(false); await pause(1)
            await open("layers", round) { actions.layers(true) }
            actions.layers(false); await pause(1)
            await open("directory", round) { actions.directory(true) }
            actions.directory(false); await pause(1)
            await open("place", round) { actions.place(item) }
            actions.place(nil); await pause(1.5)
            await floor(round, round % 2 == 0 ? 1 : -1)
            await pause(1)
        }
    }

    /// From the tap's action to the first frame with the view in it, and the longest frame after.
    private func open(_ name: String, _ round: Int, _ action: () -> Void) async {
        watchFrames()
        waitingFor = name
        appearedAt = 0
        let from = CACurrentMediaTime()
        action()
        while appearedAt == 0, CACurrentMediaTime() - from < 3 { await nextFrame() }
        guard appearedAt > 0 else { waitingFor = nil; write("open." + name, ["round": round, "ms": -1]); return }
        await nextFrame()
        let paint = (CACurrentMediaTime() - from) * 1_000
        await pause(0.8)
        write("open." + name, ["round": round, "ms": paint, "worstFrameMs": stopFrames().last ?? 0])
    }

    private func floor(_ round: Int, _ step: Int) async {
        guard let actions else { return }
        watchFrames()
        mapFrameAt = 0
        let from = CACurrentMediaTime()
        actions.floor(step)
        while mapFrameAt == 0, CACurrentMediaTime() - from < 3 { await nextFrame() }
        let paint = mapFrameAt == 0 ? -1 : (mapFrameAt - from) * 1_000
        await pause(0.8)
        write("open.floor", ["round": round, "ms": paint, "worstFrameMs": stopFrames().last ?? 0])
    }

    /// Everything at once for twelve seconds: the map swung every frame, a place, a floor or a
    /// sheet every eighth of a second.
    private func storm() async {
        guard let actions, let map else { return }
        await pause(4)
        let start = map.cameraState
        let places = (0..<4).map { index in
            let item = MKMapItem(location: CLLocation(latitude: start.center.latitude + 0.0004 * Double(index),
                                                      longitude: start.center.longitude), address: nil)
            item.name = "Storm \(index)"
            return item
        }
        watchFrames()
        let began = CACurrentMediaTime()
        var taps = 0
        while CACurrentMediaTime() - began < 12 {
            let t = CACurrentMediaTime() - began
            map.setCamera(to: CameraOptions(
                center: CLLocationCoordinate2D(latitude: start.center.latitude + 0.002 * sin(t * 2.1),
                                               longitude: start.center.longitude + 0.002 * cos(t * 1.7)),
                zoom: start.zoom + 1.2 * sin(t * 1.3), bearing: t * 40, pitch: 30 + 25 * sin(t)))
            if t > Double(taps) * 0.125 {
                switch taps % 8 {
                case 0, 4: actions.place(places[(taps / 4) % 4])
                case 1, 5: actions.floor(taps % 16 < 8 ? 1 : -1)
                case 2: actions.place(nil); actions.search(true)
                case 3: actions.search(false)
                case 6: actions.place(nil); actions.layers(true)
                default: actions.layers(false)
                }
                taps += 1
            }
            await nextFrame()
        }
        let frames = stopFrames()
        report("storm", frames)
        // The last thing asked for is what must be up once it all settles, however much was in flight.
        actions.search(false); actions.layers(false); actions.directory(false)
        actions.place(places[0]); actions.place(places[3])
        await pause(4)
        write("storm.end", ["state": actions.state(), "taps": taps])
        memory("storm")
    }

    private func cities(hold: Double) async {
        guard let map else { return }
        let stops = [(51.5074, -0.1278), (48.8566, 2.3522), (35.6812, 139.7671), (52.52, 13.405),
                     (41.3874, 2.1686), (43.6532, -79.3832), (40.7549, -73.984)]
        watchFrames()
        for (latitude, longitude) in stops {
            map.setCamera(to: CameraOptions(center: CLLocationCoordinate2D(latitude: latitude, longitude: longitude), zoom: 14.2))
            await pause(hold)
        }
        report("cities", stopFrames())
        await pause(8)
        memory("cities")
    }

    private func idle() async {
        await pause(12)
        let before = Self.cpuSeconds()
        await pause(30)
        write("idle", ["cpuPercent": (Self.cpuSeconds() - before) / 30 * 100])
        memory("idle")
    }

    // MARK: Measuring

    private func pause(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// The next time the screen is about to refresh, everything before it committed.
    private func nextFrame() async {
        await withCheckedContinuation { waiters.append($0); startLink() }
    }

    private func startLink() {
        guard link == nil else { return }
        link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link?.add(to: .main, forMode: .common)
    }

    private var countsFrames = false
    private func watchFrames() { gaps = []; lastFrame = 0; countsFrames = true; startLink() }
    /// The frame times seen since `watchFrames`, shortest first.
    private func stopFrames() -> [Double] { countsFrames = false; return gaps.sorted() }

    @objc private func tick(_ link: CADisplayLink) {
        if countsFrames {
            if lastFrame > 0 { gaps.append((link.timestamp - lastFrame) * 1_000) }
            lastFrame = link.timestamp
        }
        let ready = waiters
        waiters = []
        ready.forEach { $0.resume() }
        // Off when nobody is looking, so an idle run measures the app and not this.
        if ready.isEmpty, !countsFrames { link.invalidate(); self.link = nil }
    }

    private func report(_ name: String, _ frames: [Double]) {
        guard !frames.isEmpty else { return }
        write(name, ["frames": frames.count, "fps": Double(frames.count) / frames.reduce(0, +) * 1_000,
                     "p95Ms": frames[Int(Double(frames.count - 1) * 0.95)], "worstMs": frames.last ?? 0,
                     "over25": frames.filter { $0 > 25 }.count, "over100": frames.filter { $0 > 100 }.count])
    }

    private func watchMainThread() {
        let activities = CFRunLoopActivity([.afterWaiting, .beforeWaiting]).rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { [weak self] _, activity in
            MainActor.assumeIsolated {
                guard let self else { return }
                let now = CACurrentMediaTime()
                if activity == .beforeWaiting, self.turnBegan > 0 {
                    let turn = (now - self.turnBegan) * 1_000
                    if turn > 50 { self.stalled += turn - 50 }
                    self.longestTurn = max(self.longestTurn, turn)
                }
                self.turnBegan = now
            }
        }
        turnBegan = CACurrentMediaTime()
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private static func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec) + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1e6
    }

    private func memory(_ name: String) {
        var info = task_vm_info_data_t(), count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard result == KERN_SUCCESS else { return }
        let mb = 1_048_576.0
        write("memory." + name, ["footprintMB": Double(info.phys_footprint) / mb, "footprintPeakMB": Double(info.ledger_phys_footprint_peak) / mb,
                                 "rssMB": Double(info.resident_size) / mb, "rssPeakMB": Double(info.resident_size_peak) / mb])
    }

    private func write(_ name: String, _ values: [String: Any]) {
        var line = values
        line["name"] = name
        guard let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first,
              let data = try? JSONSerialization.data(withJSONObject: line) else { return }
        let url = folder.appendingPathComponent("bench.jsonl")
        if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
        guard let file = try? FileHandle(forWritingTo: url) else { return }
        defer { try? file.close() }
        _ = try? file.seekToEnd()
        try? file.write(contentsOf: data + Data("\n".utf8))
    }
}
#endif

import SwiftUI

extension View {
    /// Tells a `-WaypointBench` run this view has come up. Nothing in Release.
    @ViewBuilder
    func benchAppears(_ name: String) -> some View {
        #if DEBUG
        onAppear { DebugBench.appeared(name) }
        #else
        self
        #endif
    }
}
