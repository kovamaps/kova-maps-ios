import AVFoundation
import CoreLocation
import XCTest
@testable import Waypoint

/// The trip's one mute state (`CarScreen.isVoiceMuted`) shared by the phone's voice and the
/// car's: a tap on either screen is what the other one speaks by, a voice made mid-trip takes it
/// over, and a new trip starts again from Settings' Voice Guidance.
@MainActor
final class VoiceMuteSyncTests: XCTestCase {
    private var savedPreference: Any?
    private var savedCarMute = false

    override func setUp() async throws {
        savedPreference = UserDefaults.standard.object(forKey: Preferences.voiceMutedKey)
        savedCarMute = CarScreen.shared.isVoiceMuted
        NavigationViewModel.shared.end()
    }

    override func tearDown() async throws {
        NavigationViewModel.shared.end()
        UserDefaults.standard.set(savedPreference, forKey: Preferences.voiceMutedKey)
        CarScreen.shared.isVoiceMuted = savedCarMute
    }

    private func startTrip() {
        let a = CLLocationCoordinate2D(latitude: 40.7, longitude: -74.0)
        let b = CLLocationCoordinate2D(latitude: 40.71, longitude: -74.0)
        let route = RouteOption(coordinates: [a, b], travelTime: 120, distanceMeters: 1100,
                                summary: "Test", transitSteps: [])
        NavigationViewModel.shared.start(route: route, destinationName: "Test", destinationCoordinate: b)
    }

    /// Turn prompts are not voiced with `alertsOnly` set, so nothing reaches the synthesizer
    /// (whose first use took two minutes on the simulator); the mute handling runs as ever.
    private func silentVoice() -> VoiceGuidanceService {
        let voice = VoiceGuidanceService()
        voice.alertsOnly = true
        return voice
    }

    func testClosingGateKeepsCurrentTurnAndQueuedToll() {
        var queue = VoiceGuidanceService.PromptQueue()
        let turn = AVSpeechUtterance(string: "Turn left")
        let toll = AVSpeechUtterance(string: "Toll plaza ahead")
        queue.append(turn, isEnforcement: false)
        queue.append(AVSpeechUtterance(string: "Camera"), isEnforcement: NavigationAlert.camera(.redLight).isEnforcement)
        queue.append(toll, isEnforcement: NavigationAlert.camera(.tollBooth).isEnforcement)
        queue.append(AVSpeechUtterance(string: "Trap"), isEnforcement: NavigationAlert.speedTrapReport.isEnforcement)
        XCTAssertFalse(queue.dropEnforcement())
        XCTAssertTrue(queue.current === turn)
        XCTAssertTrue(queue.finish(ObjectIdentifier(turn)))
        XCTAssertTrue(queue.current === toll)
        XCTAssertTrue(queue.finish(ObjectIdentifier(toll)))
        XCTAssertNil(queue.current)
    }

    func testCancellingCurrentEnforcementSpeechCannotSkipTheFollowingTurn() {
        var queue = VoiceGuidanceService.PromptQueue()
        let camera = AVSpeechUtterance(string: "Camera ahead")
        let turn = AVSpeechUtterance(string: "Turn right")
        queue.append(camera, isEnforcement: NavigationAlert.camera(.fixedRadar).isEnforcement)
        queue.append(turn, isEnforcement: false)
        XCTAssertTrue(queue.dropEnforcement())
        XCTAssertFalse(queue.finish(ObjectIdentifier(camera)))
        XCTAssertTrue(queue.current === turn)
    }

    private func setVoiceGuidance(on: Bool) {
        UserDefaults.standard.set(!on, forKey: Preferences.voiceMutedKey)
    }

    func testCarMuteIsHeardByTheBackgroundedPhoneVoiceAtTheNextPrompt() {
        setVoiceGuidance(on: true)
        startTrip()
        let phone = silentVoice()
        phone.speak("first prompt, read from the setting")
        XCTAssertFalse(phone.isMuted)
        // The car's speaker button, with the phone's screen not rendering to pass it on.
        CarScreen.shared.isVoiceMuted = true
        phone.speak("next turn")
        XCTAssertTrue(phone.isMuted, "the next prompt follows the car's mute")
        XCTAssertTrue(CarScreen.shared.isVoiceMuted, "and the car's icon stays muted")
    }

    func testPhoneSpeakerButtonWritesTheTripMuteAtOnce() {
        setVoiceGuidance(on: true)
        startTrip()
        let phone = silentVoice()
        phone.speak("first prompt")
        phone.isMuted = true
        XCTAssertTrue(CarScreen.shared.isVoiceMuted)
        phone.isMuted = false
        XCTAssertFalse(CarScreen.shared.isVoiceMuted)
    }

    func testVoiceMadeMidTripTakesTheTripMuteNotTheSetting() {
        setVoiceGuidance(on: true)
        startTrip()
        let first = silentVoice()
        first.speak("first prompt")
        first.isMuted = true
        // CarPlay reconnecting mid-trip makes a new voice: it keeps the trip's mute.
        let reconnected = silentVoice()
        XCTAssertTrue(reconnected.isMuted)
        reconnected.speak("next turn")
        XCTAssertTrue(reconnected.isMuted, "its first prompt does not reread the setting")
        XCTAssertTrue(CarScreen.shared.isVoiceMuted)
    }

    func testNewTripStartsFromVoiceGuidanceAndTheFirstTapTurnsSoundOn() {
        setVoiceGuidance(on: true)
        startTrip()
        let voice = silentVoice()
        voice.speak("first prompt")
        voice.isMuted = false
        NavigationViewModel.shared.end()
        // Voice Guidance turned off on the phone between trips; the car starts the next one,
        // as `CarPlayController.startTrip` does: the shared start sets the trip mute from the
        // setting, and the car's voice adopts it.
        setVoiceGuidance(on: false)
        startTrip()
        voice.adoptTripMute()
        XCTAssertTrue(voice.isMuted)
        XCTAssertTrue(CarScreen.shared.isVoiceMuted, "speaker-off icon")
        voice.speak("first prompt, silent")
        XCTAssertTrue(voice.isMuted)
        // The car's button: toggle the trip mute and set its voice at once.
        CarScreen.shared.isVoiceMuted.toggle()
        voice.isMuted = CarScreen.shared.isVoiceMuted
        XCTAssertFalse(voice.isMuted, "the first tap turns sound on")
        voice.speak("next turn")
        XCTAssertFalse(voice.isMuted)
    }

    func testAPhoneVoiceFromAnEarlierTripRereadsTheSettingOnTheNewTrip() {
        setVoiceGuidance(on: true)
        startTrip()
        let phone = silentVoice()
        phone.speak("first prompt")
        phone.isMuted = true
        NavigationViewModel.shared.end()
        startTrip()
        phone.speak("new trip's first prompt")
        XCTAssertFalse(phone.isMuted, "the last trip's tap is not carried over")
        XCTAssertFalse(CarScreen.shared.isVoiceMuted)
    }

    /// A trip started on the car and muted there before the phone's trip observer ran: the
    /// phone takes the trip's mute, and doesn't write the setting back over the tap.
    func testACarTapBeforeThePhoneCatchesUpIsKept() {
        setVoiceGuidance(on: true)
        let phone = silentVoice()
        startTrip()
        XCTAssertFalse(CarScreen.shared.isVoiceMuted, "the trip starts from the setting")
        CarScreen.shared.isVoiceMuted = true
        phone.adoptTripMute()
        XCTAssertTrue(phone.isMuted)
        XCTAssertTrue(CarScreen.shared.isVoiceMuted, "the car's tap is not undone")
        let late = silentVoice()
        late.speak("first prompt from a voice that hadn't read this trip")
        XCTAssertTrue(late.isMuted)
        XCTAssertTrue(CarScreen.shared.isVoiceMuted)
    }

    func testATapBeforeTheOtherScreenCatchesUpIsKept() {
        setVoiceGuidance(on: true)
        startTrip()
        let phone = silentVoice()
        phone.adoptTripMute()
        // The phone mutes; the car's voice, made or reset after that, adopts the trip's mute
        // rather than rereading Voice Guidance, so the tap isn't undone.
        phone.isMuted = true
        let car = silentVoice()
        car.adoptTripMute()
        XCTAssertTrue(car.isMuted)
        car.speak("next turn")
        XCTAssertTrue(car.isMuted)
        XCTAssertTrue(CarScreen.shared.isVoiceMuted)
    }

    func testTheCarsMuteAndUnmuteReachThePhoneVoiceWithoutAPrompt() async {
        setVoiceGuidance(on: true)
        startTrip()
        let phone = silentVoice()
        phone.adoptTripMute()
        CarScreen.shared.isVoiceMuted = true
        for _ in 0..<5 { await Task.yield() }
        XCTAssertTrue(phone.isMuted, "the car's mute shows on the phone without waiting for a prompt")
        CarScreen.shared.isVoiceMuted = false
        for _ in 0..<5 { await Task.yield() }
        XCTAssertFalse(phone.isMuted, "and the unmute right after it")
    }
}
