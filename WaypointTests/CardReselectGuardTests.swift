import Foundation
import Testing
@testable import Waypoint

/// A touch that closes a place card must not reopen one through the map underneath.
struct CardReselectGuardTests {
    @Test func aMapTapRightAfterClosingIsIgnored() {
        let closed = Date()
        #expect(SearchViewModel.isWithinReselectGuard(clearedAt: closed, now: closed))
        #expect(SearchViewModel.isWithinReselectGuard(clearedAt: closed, now: closed.addingTimeInterval(0.2)))
    }

    @Test func aDeliberateTapAfterwardsStillOpensAPlace() {
        let closed = Date()
        #expect(!SearchViewModel.isWithinReselectGuard(clearedAt: closed, now: closed.addingTimeInterval(0.6)))
        #expect(!SearchViewModel.isWithinReselectGuard(clearedAt: .distantPast, now: closed))
    }
}
