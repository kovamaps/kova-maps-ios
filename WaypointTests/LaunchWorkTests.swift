import MapKit
import XCTest
@testable import Waypoint

/// What the app must not do until it is asked for: each of these held up every launch.
@MainActor
final class LaunchWorkTests: XCTestCase {
    /// Whether a `lazy` property has been made yet.
    private func isMade(_ name: String, in object: Any) throws -> Bool {
        let found = try XCTUnwrap(Mirror(reflecting: object).children.first { $0.label?.hasSuffix("_storage_$_" + name) == true }, name)
        return Mirror(reflecting: found.value).children.first != nil
    }

    func testSearchCompletionsStartWithTheFirstLetter() {
        let service = SearchCompleterService()
        service.updateRegion(MKCoordinateRegion(center: .init(latitude: 40.75, longitude: -73.98), latitudinalMeters: 5_000, longitudinalMeters: 5_000))
        service.updateQuery("")
        XCTAssertFalse(service.hasCompleter, "a map settling and an empty field need no suggestions")
        service.updateQuery("gra")
        XCTAssertTrue(service.hasCompleter)
    }

    func testSpeechIsNotSetUpUntilUsed() throws {
        let listening = SpeechRecognitionService()
        listening.stop()
        XCTAssertFalse(try isMade("audioEngine", in: listening))
        XCTAssertFalse(try isMade("recognizer", in: listening))

        let voice = VoiceGuidanceService()
        voice.stop()
        XCTAssertFalse(try isMade("synthesizer", in: voice))
    }
}
