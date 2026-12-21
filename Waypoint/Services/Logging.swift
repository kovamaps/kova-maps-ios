import Foundation
import OSLog

/// Shared log categories. `print` doesn't reliably reach the unified log for processes launched
/// by the test runner, which made a couple of failures much harder to trace than they needed to
/// be — anything worth keeping should go through here instead.
extension Logger {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.danielguzman.waypoint"

    /// Google Places lookups and their MapKit fallbacks.
    static let places = Logger(subsystem: subsystem, category: "places")
    /// Speed limit sources (OpenStreetMap, NYC DOT).
    static let speedLimit = Logger(subsystem: subsystem, category: "speed-limit")
    /// Routing and active navigation.
    static let navigation = Logger(subsystem: subsystem, category: "navigation")
    /// Map style edits (the location puck's layers and images).
    static let mapStyle = Logger(subsystem: subsystem, category: "map-style")
    /// In-app feedback sends and the offline queue.
    static let feedback = Logger(subsystem: subsystem, category: "feedback")
    /// Public WZDx feed discovery, fetches and normalization.
    static let roadwork = Logger(subsystem: subsystem, category: "roadwork")
    /// Speed camera data (OpenStreetMap) and the alerts while navigating.
    static let speedCameras = Logger(subsystem: subsystem, category: "speed-cameras")
}

/// Signposters, for the things worth timing in Instruments rather than guessing at.
///
/// Separate from `Logger` on purpose: these are intervals and measurements to open a trace on,
/// not messages to read. Signposts cost effectively nothing when nothing is recording.
enum Signposts {
    private static let subsystem = Bundle.main.bundleIdentifier ?? "com.danielguzman.waypoint"

    /// Prefetching posted limits: how long a batch takes, how much comes back, how often the
    /// cache answers, and how often a reply arrives truncated. All of that was guessed at when
    /// the tile cache was written; this is what makes it measurable on a real drive.
    static let speedLimit = OSSignposter(subsystem: subsystem, category: "speed-limit")
}

extension Logger {
    /// Supabase configuration problems.
    static let supabase = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.danielguzman.waypoint", category: "supabase")
}
