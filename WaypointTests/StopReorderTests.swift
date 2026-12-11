import SwiftUI
import Testing
@testable import Waypoint

struct StopReorderTests {
    @Test func movesInBothDirectionsKeepIdentity() throws {
        let a = UUID(), b = UUID(), c = UUID()
        for (source, target, expected) in [(a, c, [b, c, a]), (c, a, [c, a, b]),
                                           (a, b, [b, a, c]), (c, b, [a, c, b])] {
            var ids = [a, b, c]
            let move = try #require(StopMove.resolve(source, onto: target, in: ids))
            ids.move(fromOffsets: IndexSet(integer: move.from), toOffset: move.offset)
            #expect(ids == expected)
        }
    }

    @Test func onlyCurrentStopFramesAcceptDrops() {
        let a = UUID(), b = UUID(), removed = UUID()
        let frames = [a: CGRect(x: 0, y: 40, width: 300, height: 48),
                      b: CGRect(x: 0, y: 89, width: 300, height: 80),
                      removed: CGRect(x: 0, y: 170, width: 300, height: 48)]
        func target(_ x: CGFloat, _ y: CGFloat) -> UUID? {
            StopMove.target(at: CGPoint(x: x, y: y), ids: [a, b], frames: frames)
        }
        #expect(target(280, 150) == b)
        #expect(target(280, 20) == nil)
        #expect(target(280, 180) == nil)
        #expect(target(350, 150) == nil)
    }

    @Test func ignoresSameRowAndMissingStops() {
        let a = UUID(), b = UUID()
        #expect(StopMove.resolve(a, onto: a, in: [a, b]) == nil)
        #expect(StopMove.resolve(a, onto: b, in: [a]) == nil)
        #expect(StopMove.resolve(a, onto: b, in: [b]) == nil)
    }
}
