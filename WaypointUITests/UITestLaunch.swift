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

/// SpringBoard's location prompt ("Allow While Using App"). It belongs to SpringBoard, not the
/// app, so tapping inside the app doesn't dismiss it, and anything that needs an origin
/// (directions, recenter) stalls behind it.
enum LocationPrompt {
    /// The prompt comes once per install, on the first launch, and a cold simulator can take
    /// several seconds to raise it. So the first launch in a run waits the long time; later ones
    /// only glance, since the answer has stuck by then.
    /// Only touched from the test methods, which XCTest runs one at a time on the main thread.
    nonisolated(unsafe) private static var waitedOnce = false

    /// Once per test, in setUp: a prompt that turns up after `answer()` stopped waiting is
    /// answered when the test next touches the app.
    static func watch(in testCase: XCTestCase) {
        testCase.addUIInterruptionMonitor(withDescription: "Location permission") { alert in
            let allow = alert.buttons["Allow While Using App"]
            guard allow.exists else { return false }
            allow.tap()
            return true
        }
    }

    /// After each launch.
    static func answer() {
        let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow While Using App"]
        if allow.waitForExistence(timeout: waitedOnce ? 2 : 8) { allow.tap() }
        waitedOnce = true
    }
}
