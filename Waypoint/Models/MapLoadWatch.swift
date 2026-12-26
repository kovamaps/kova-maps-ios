import Foundation

/// Whether the style on the map still has its setup to come (`MapboxMapSurface.mapDidLoad`), and
/// the way out when Mapbox's "loaded" and the first idle were both said while nobody listened.
///
/// Armed when the map comes on screen, so it depends on no event of Mapbox's at all, and again by
/// each style load. Looks every moment until the style is up; stops as soon as the setup has run
/// or the map leaves the screen, which also lets go of the view the closures hold.
@MainActor
final class MapLoadWatch {
    private(set) var isWaiting = true
    var isWatching: Bool { overdue != nil }
    private let interval: Duration
    private var overdue: Task<Void, Never>?

    init(interval: Duration = .seconds(1.5)) {
        self.interval = interval
    }

    /// A new style is on: its setup is still to come.
    func styleLoaded() { isWaiting = true }

    /// The setup has run.
    func finish() {
        isWaiting = false
        cancel()
    }

    /// Calls `rescue` once if the setup is still owed when the style is up.
    func watch(isReady: @escaping @MainActor () -> Bool, rescue: @escaping @MainActor () -> Void) {
        guard isWaiting, overdue == nil else { return }
        overdue = Task { [weak self, interval] in
            while true {
                try? await Task.sleep(for: interval)
                // Cancelled: whatever watches now is another task, not this one's to end.
                guard !Task.isCancelled else { return }
                guard isReady() else { continue }
                self?.overdue = nil
                return rescue()
            }
        }
    }

    func cancel() {
        overdue?.cancel()
        overdue = nil
    }

    deinit { overdue?.cancel() }
}
