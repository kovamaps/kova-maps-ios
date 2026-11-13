import Foundation
import Testing
@testable import Waypoint

/// The car screen crashed the moment a drive started (builds 7 to 14). These pin the rules the
/// fix relies on.
struct CarPlayGuidanceTests {
    @Test func aBlankStepStillSaysSomething() {
        // MapKit's first step has no instruction; CarPlay requires at least one non-empty line.
        #expect(CarPlayController.instructionVariants(step: "", next: nil) == ["Continue"])
        #expect(CarPlayController.instructionVariants(step: "  ", next: "Turn left") == ["Continue — then Turn left", "Continue"])
        #expect(CarPlayController.instructionVariants(step: "Turn right", next: "") == ["Turn right"])
        #expect(CarPlayController.instructionVariants(step: "Turn right", next: nil).allSatisfy { !$0.isEmpty })
    }

    @Test func fixedBuildsAnswerToTheirOwnSwitch() throws {
        // Old builds read "carplay"; switching it off must leave this build's car screen on.
        let old = try JSONDecoder().decode(RemoteConfig.Features.self, from: Data(#"{"carplay":false}"#.utf8))
        #expect(old.isOn(.carPlay))
        let off = try JSONDecoder().decode(RemoteConfig.Features.self, from: Data(#"{"carplay_safe":false}"#.utf8))
        #expect(!off.isOn(.carPlay))
    }
}
