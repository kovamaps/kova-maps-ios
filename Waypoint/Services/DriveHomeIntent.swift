import AppIntents

/// The widget's "Drive Home" button. Compiled into the app and the widget extension: the widget
/// needs the type for its button, and the system runs `perform` in the app (it opens the app).
///
/// An App Intent rather than a `kovamaps://home` link: a custom URL can be opened by any app,
/// and another app can register the same scheme and receive (or replay) whatever a link carries.
/// An intent is only run by the system, for a tap on Kova's own widget. It's hidden from
/// Shortcuts (`GoHomeIntent` is the one people use there).
struct DriveHomeIntent: AppIntent {
    static let title: LocalizedStringResource = "Drive Home"
    static let description = IntentDescription("Directions to your saved Home, from Kova's widget.")
    static let openAppWhenRun: Bool = true
    static let isDiscoverable: Bool = false

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        try DriveHome.start()
        #endif
        return .result()
    }
}
