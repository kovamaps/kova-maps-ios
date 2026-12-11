import XCTest

extension XCUIApplication {
    /// The app as every UI test launches it: marked with `-UITests`, so it skips paid work
    /// nobody looks at (the Discover prefetch's Google searches), and with
    /// `-WaypointDebugFreshState`, so it forgets what an earlier test left behind (a trip cut off
    /// mid-navigation, a map mode). Must match `ClientCheckIn.uiTestArgument` and
    /// `DebugFreshState.argument` in the app, which the UI test target cannot import.
    static func underTest() -> XCUIApplication {
        let app = XCUIApplication()
        // As a key and value, like the other launch flags: user defaults read arguments in
        // pairs, so a bare flag would swallow the next one's key.
        app.launchArguments = ["-UITests", "YES", "-WaypointDebugFreshState", "YES"]
        return app
    }
}

extension XCUIElement {
    /// Waits for the element to carry the selected trait, which SwiftUI sets a beat after the
    /// tap that causes it.
    func waitForSelected(timeout: TimeInterval = 5) -> Bool {
        let predicate = NSPredicate(format: "selected == true")
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: self)], timeout: timeout) == .completed
    }
}
