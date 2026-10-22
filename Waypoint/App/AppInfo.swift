import Foundation

/// The app's version and its public legal pages, in one place so the Profile sheet, the
/// App Store listing and the docs can't drift apart.
enum AppInfo {
    /// "1.0.0" — `MARKETING_VERSION` in project.yml, what the App Store shows.
    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    /// "142" — set per archive by `Scripts/archive.sh`; tells two uploads of one version apart.
    static var build: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    /// "v1.0.0 (142)", the form support asks for in a bug report.
    static var versionDescription: String { "v\(version) (\(build))" }

    // The pages are published from `docs/` with GitHub Pages; see RELEASE.md. The same three URLs
    // go into App Store Connect, so change them in both places together.
    private static let siteBase = "https://xdaniel1.github.io/waypoint"

    static let privacyPolicyURL = URL(string: "\(siteBase)/privacy")!
    static let termsURL = URL(string: "\(siteBase)/terms")!
    static let supportURL = URL(string: "\(siteBase)/support")!
}
