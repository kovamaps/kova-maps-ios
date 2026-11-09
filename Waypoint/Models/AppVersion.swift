import Foundation

/// The shared Kova version (the same number on iOS, Android and the web) and this platform's
/// build number, which goes up with every upload. See docs/VERSIONING.md.
struct AppVersion: Equatable {
    let version: String
    let build: String

    static let current = AppVersion(info: Bundle.main.infoDictionary)

    init(version: String, build: String) {
        self.version = version
        self.build = build
    }

    init(info: [String: Any]?) {
        version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        build = info?["CFBundleVersion"] as? String ?? "unknown"
    }

    /// "1.0.0 (5)", the way TestFlight and the App Store write it.
    var display: String { "\(version) (\(build))" }
}
