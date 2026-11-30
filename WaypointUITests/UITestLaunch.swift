import XCTest

extension XCUIApplication {
    /// The app as every UI test launches it: marked with `-UITests`, so it skips paid work
    /// nobody looks at (the Discover prefetch's Google searches). Must match
    /// `ClientCheckIn.uiTestArgument` in the app, which the UI test target cannot import.
    static func underTest() -> XCUIApplication {
        let app = XCUIApplication()
        // As a key and value, like the other launch flags: user defaults read arguments in
        // pairs, so a bare flag would swallow the next one's key.
        app.launchArguments = ["-UITests", "YES"]
        return app
    }
}
