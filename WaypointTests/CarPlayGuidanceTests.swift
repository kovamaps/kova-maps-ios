import Foundation
import Testing
@testable import Waypoint

/// The car screen crashed the moment a drive started (builds 7 to 14). These pin the rules the
/// fix relies on.
struct CarPlayGuidanceTests {
    @Test func aBlankStepStillSaysSomething() {
        // MapKit's first step has no instruction; CarPlay requires at least one non-empty line.
        #expect(CarPlayController.instructionVariants(step: "", next: nil) == ["Continue"])
        #expect(CarPlayController.instructionVariants(step: "  ", next: "Turn left") == ["Continue"])
        // The arrow says which way; the card names the road, as Apple's does.
        #expect(CarPlayController.instructionVariants(step: "Turn left onto CR-474", next: "Turn right onto US-27 S") == ["CR-474"])
        #expect(CarPlayController.instructionVariants(step: "Take exit 12 toward Tampa", next: nil) == ["Exit 12 · Tampa", "Exit 12"])
        // Miles for a driver who reads miles: the car printed "12,083 m" and "45,575 meter".
        #expect(CarPlayDistance.measurement(metres: 12_083, usesMiles: true) == Measurement(value: 7.5, unit: UnitLength.miles))
        #expect(CarPlayDistance.measurement(metres: 45_575, usesMiles: true) == Measurement(value: 28, unit: UnitLength.miles))
        #expect(CarPlayDistance.measurement(metres: 90, usesMiles: true) == Measurement(value: 300, unit: UnitLength.feet))
        #expect(CarPlayDistance.measurement(metres: 2, usesMiles: true) == Measurement(value: 0, unit: UnitLength.feet))
        #expect(CarPlayDistance.measurement(metres: 12_083, usesMiles: false) == Measurement(value: 12, unit: UnitLength.kilometers))
        #expect(CarPlayDistance.measurement(metres: 444, usesMiles: false) == Measurement(value: 440, unit: UnitLength.meters))
        #expect(CarPlayDistance.measurement(metres: .nan, usesMiles: true).value == 0)
        #expect(CarPlayController.instructionVariants(step: "Turn right", next: "") == ["Turn right"])
        #expect(CarPlayController.instructionVariants(step: "Turn right", next: nil).allSatisfy { !$0.isEmpty })
    }

    @Test func fixedBuildsAnswerToTheirOwnSwitch() throws {
        // Old builds read "carplay"; switching it off must leave this build's car screen on.
        let old = try JSONDecoder().decode(RemoteConfig.Features.self, from: Data(#"{"carplay":false}"#.utf8))
        #expect(old.isOn(.carPlay))
        // Builds 15 and 16 read "carplay_safe" and still had the crash, so that switch must not
        // reach this build either.
        let older = try JSONDecoder().decode(RemoteConfig.Features.self, from: Data(#"{"carplay_safe":false}"#.utf8))
        #expect(older.isOn(.carPlay))
        let off = try JSONDecoder().decode(RemoteConfig.Features.self, from: Data(#"{"carplay_b17":false}"#.utf8))
        #expect(!off.isOn(.carPlay))
    }

    /// Build 14 closed every time a trip was started with the car connected: CarPlay raises an
    /// exception when a template change fails and the app gave it no completion handler. No
    /// call in the CarPlay code may pass `completion: nil` again.
    @Test func everyTemplateChangeListensForItsResult() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Waypoint/CarPlay")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            #expect(!source.contains("completion: nil"), "\(file.lastPathComponent) changes a template without listening for failure")
        }
    }

    @Test func aFailedTemplateChangeIsHandledWithoutRaising() {
        CarPlayTemplateResult.logged("test")(false, NSError(domain: "CarPlay", code: 1))
        CarPlayTemplateResult.logged("test")(true, nil)
    }
}
