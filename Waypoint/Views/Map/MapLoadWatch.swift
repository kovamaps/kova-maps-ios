import MapboxMaps
import Observation

/// Sees to it that a map gets its dot, route line, pins and Transit lines even when nobody hears
/// that it loaded.
///
/// Mapbox's SwiftUI map drops and re-adds its listeners on every update, and "style loaded" and
/// "map loaded" are each said once: said in between, `MapboxMapSurface` never hears them. This
/// listens on the map itself, where no update can take the listener away, and asks the surface to
/// catch up on what it missed. The surface's own listeners always go first, so nothing changes
/// when they work.
///
/// Twice in testing neither "loaded" nor "idle" came at all, though the map was drawn. So a map
/// whose style is up is given what belongs on it after `patience`, whatever it says.
@MainActor
@Observable
final class MapLoadWatch {
    enum Recovery: Hashable {
        /// The surface missed a new style, which dropped every layer added by hand.
        case style
        /// It missed "map loaded".
        case loaded
        /// Nothing has said the map loaded: its overlays go on, but it doesn't count as loaded.
        case overlays
    }

    /// Goes up whenever there is something in `takeOwed`.
    private(set) var recoveries = 0
    /// Whether the style on the map still has its "map loaded" to come.
    @ObservationIgnored private(set) var isWaiting = true

    @ObservationIgnored private var owed: Set<Recovery> = []
    @ObservationIgnored private var hasStyle = false
    @ObservationIgnored private var hasOverlays = false
    @ObservationIgnored private var styleWasHandled = false
    @ObservationIgnored private weak var map: MapboxMap?
    @ObservationIgnored private var listeners: [AnyCancelable] = []
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private let patience: Duration

    /// Longer than a launch takes to load with a working connection.
    init(patience: Duration = .seconds(10)) {
        self.patience = patience
    }

    deinit { timeout?.cancel() }

    /// Safe to call at every camera change: a map already followed is left alone.
    func follow(_ map: MapboxMap?) {
        guard let map, map !== self.map else { return }
        self.map = map
        styleWasHandled = false
        listeners = [
            map.onStyleLoaded.observe { [weak self] _ in self?.styleHeard() },
            map.onMapLoaded.observe { [weak self] _ in self?.loadHeard() },
            map.onMapIdle.observe { [weak self] _ in self?.loadHeard() },
        ]
        if map.isStyleLoaded { hasStyle = true }
        startTimeout()
    }

    // MARK: What the map says

    func styleHeard() {
        styleBegan()
        // Next turn: by then the surface has heard it too, if it was going to.
        Task { [weak self] in
            guard let self else { return }
            if !styleWasHandled { owe(.style) }
            styleWasHandled = false
        }
    }

    func loadHeard() {
        guard isWaiting else { return }
        Task { [weak self] in
            guard let self, isWaiting else { return }
            owe(.loaded)
        }
    }

    // MARK: What the surface did

    func styleHandled() {
        styleWasHandled = true
        styleBegan()
    }

    /// Returns whether the overlays are still to go on: not when `overlays` was already seen to.
    func loadHandled() -> Bool {
        isWaiting = false
        timeout?.cancel()
        defer { hasOverlays = true }
        return !hasOverlays
    }

    /// The overlays went on without a "loaded". It may still come.
    func overlaysAttached() { hasOverlays = true }

    /// What to catch up on, once. What has been seen to in the meantime is left out.
    func takeOwed() -> Set<Recovery> {
        defer { owed = [] }
        guard isWaiting else { return owed.intersection([.style]) }
        return hasOverlays ? owed.subtracting([.overlays]) : owed
    }

    private func styleBegan() {
        hasStyle = true
        isWaiting = true
        hasOverlays = false
        startTimeout()
    }

    private func startTimeout() {
        timeout?.cancel()
        guard isWaiting, hasStyle else { return }
        timeout = Task { [weak self, patience] in
            try? await Task.sleep(for: patience)
            guard !Task.isCancelled, let self, isWaiting, !hasOverlays else { return }
            owe(.overlays)
        }
    }

    private func owe(_ recovery: Recovery) {
        owed.insert(recovery)
        recoveries += 1
    }
}
