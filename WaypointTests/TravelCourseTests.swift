import Testing
@testable import Waypoint

/// The direction the navigation arrow and the heading-up map are drawn at.
@MainActor
struct TravelCourseTests {
    @Test func routeCourseWinsWhileMatched() {
        #expect(NavigationViewModel.travelCourse(matched: 200, fixCourse: 120, speed: 12, previous: 90) == 200)
    }

    @Test func fixCourseIsUsedOffTheLineWhileMoving() {
        #expect(NavigationViewModel.travelCourse(matched: nil, fixCourse: 120, speed: 12, previous: 90) == 120)
    }

    /// A red light, or a driveway off the route: the last direction is kept, not the compass.
    @Test func lastCourseIsHeldAtAStandstill() {
        #expect(NavigationViewModel.travelCourse(matched: nil, fixCourse: 300, speed: 0.4, previous: 90) == 90)
        #expect(NavigationViewModel.travelCourse(matched: nil, fixCourse: -1, speed: 10, previous: 90) == 90)
        #expect(NavigationViewModel.travelCourse(matched: nil, fixCourse: 120, speed: -1, previous: 90) == 90)
    }

    @Test func nothingKnownYetIsNil() {
        #expect(NavigationViewModel.travelCourse(matched: nil, fixCourse: -1, speed: 0, previous: nil) == nil)
        #expect(NavigationViewModel.travelCourse(matched: .nan, fixCourse: .nan, speed: .nan, previous: nil) == nil)
    }
}
