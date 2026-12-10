#if DEBUG
import Foundation
@_spi(Experimental) import MapboxMaps
import QuartzCore

/// `-WaypointPerfSweep 1` runs one scripted camera sweep a few seconds after the map loads: zoom
/// in two levels, step a floor up and back, tilt to 3D, zoom out past the venue and back, then
/// flatten. It logs frame pacing (from a display link) and Mapbox's own render times as one
/// `PERF` line, so a change to the map's layers can be compared on the same path before and after.
@MainActor
final class DebugPerfSweep {
    static var isRequested: Bool { UserDefaults.standard.bool(forKey: "WaypointPerfSweep") }
    /// Posted to step the floor button one floor up (`object` 1) or down (-1).
    static let stepFloor = Notification.Name("WaypointDebugStepFloor")

    private static var running: DebugPerfSweep?
    /// Once per launch: a style reload mustn't run it again.
    private static var hasRun = false

    private var intervals: [CFTimeInterval] = []
    private var last: CFTimeInterval = 0
    private var link: CADisplayLink?
    private var stats: AnyCancelable?
    private var renderMedians: [Double] = []
    private var renderMax = 0.0

    static func start(on map: MapboxMap) {
        guard isRequested, !hasRun else { return }
        hasRun = true
        let sweep = DebugPerfSweep()
        running = sweep
        Task { @MainActor in await sweep.run(on: map) }
    }

    private func run(on map: MapboxMap) async {
        try? await Task.sleep(for: .seconds(6))
        let start = map.cameraState
        link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link?.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 120, preferred: 120)
        link?.add(to: .main, forMode: .common)
        stats = map.collectPerformanceStatistics(
            PerformanceStatisticsOptions([.perFrame], samplingDurationMillis: 1_000)) { [weak self] value in
            MainActor.assumeIsolated {
                self?.renderMedians.append(value.mapRenderDurationStatistics.medianMillis)
                self?.renderMax = max(self?.renderMax ?? 0, value.mapRenderDurationStatistics.maxMillis)
            }
        }
        // Stepped once a frame with `setCamera`, as a pinch drives the map.
        func ease(zoom: Double? = nil, pitch: Double? = nil, seconds: Double) async {
            let from = map.cameraState
            let toZoom = zoom ?? Double(from.zoom), toPitch = pitch ?? Double(from.pitch)
            let began = CACurrentMediaTime()
            while true {
                let t = min(1, (CACurrentMediaTime() - began) / seconds)
                let k = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
                map.setCamera(to: CameraOptions(center: start.center,
                                                zoom: CGFloat(Double(from.zoom) + (toZoom - Double(from.zoom)) * k),
                                                pitch: CGFloat(Double(from.pitch) + (toPitch - Double(from.pitch)) * k)))
                if t >= 1 { break }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
        await ease(zoom: Double(start.zoom) + 2, seconds: 2.5)
        NotificationCenter.default.post(name: Self.stepFloor, object: 1)
        try? await Task.sleep(for: .seconds(1.2))
        NotificationCenter.default.post(name: Self.stepFloor, object: -1)
        try? await Task.sleep(for: .seconds(1.2))
        await ease(pitch: 60, seconds: 1.5)
        await ease(zoom: Double(start.zoom) - 1.5, seconds: 2.5)
        await ease(zoom: Double(start.zoom) + 1, seconds: 2.5)
        await ease(zoom: Double(start.zoom), pitch: Double(start.pitch), seconds: 1.5)
        link?.invalidate()
        stats?.cancel()
        report()
        Self.running = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        if last > 0 { intervals.append(link.timestamp - last) }
        last = link.timestamp
    }

    private func report() {
        let total = intervals.reduce(0, +)
        let fps = total > 0 ? Double(intervals.count) / total : 0
        let hitches = intervals.filter { $0 > 1.0 / 40 }.count
        let sorted = intervals.sorted()
        let p95 = sorted.isEmpty ? 0 : sorted[Int(Double(sorted.count - 1) * 0.95)] * 1_000
        let render = renderMedians.isEmpty ? 0 : renderMedians.reduce(0, +) / Double(renderMedians.count)
        NSLog("PERF frames=%d fps=%.1f p95=%.1fms hitches(>25ms)=%d renderMedian=%.2fms renderMax=%.1fms",
              intervals.count, fps, p95, hitches, render, renderMax)
    }
}
#endif
