import AVFoundation
import Observation

/// Speaks navigation instructions aloud using the on-device speech synthesizer. This is real
/// spoken turn-by-turn — AVSpeechSynthesizer is a public API, not something Apple restricts to
/// its own Maps app; it just hadn't been wired up yet.
@Observable
@MainActor
final class VoiceGuidanceService {
    /// Starts from the Profile sheet's "Voice Guidance" choice on every trip (see
    /// `resetToPreference`); the speaker button during a trip changes it for that trip only.
    var isMuted = UserDefaults.standard.bool(forKey: Preferences.voiceMutedKey) {
        didSet {
            if isMuted { synthesizer.stopSpeaking(at: .immediate) }
        }
    }

    func resetToPreference() {
        isMuted = UserDefaults.standard.bool(forKey: Preferences.voiceMutedKey)
    }

    private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private let speechDelegate = SpeechDelegate()
    /// Every audio-session call goes through this one queue: `setActive` can block (so it stays
    /// off the main thread), and a serial queue keeps "activate for the next prompt" strictly
    /// after "deactivate for the last one" when prompts come back to back.
    @ObservationIgnored private let sessionQueue = DispatchQueue(label: "app.kova.voice-session", qos: .userInitiated)
    var alertsOnly = false

    init() {
        speechDelegate.onUtteranceEnded = { [weak self] in
            Task { @MainActor in self?.releaseSessionIfIdle() }
        }
        synthesizer.delegate = speechDelegate
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
    }

    func speak(_ text: String, isAlert: Bool = false) {
        // Switched off from Kova Tower: nothing is spoken; the banner and the map carry on.
        guard RemoteFlags.allows(.voiceGuidance) else { return }
        guard !isMuted, !alertsOnly || isAlert else { return }
        sessionQueue.async {
            let session = AVAudioSession.sharedInstance()
            // Duck music while the prompt plays, and pause spoken audio (podcasts, audiobooks)
            // rather than talk over it — the same thing Apple Maps does.
            try? session.setCategory(
                .playback, mode: .voicePrompt,
                options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers]
            )
            try? session.setActive(true)
        }

        let utterance = AVSpeechUtterance(string: text)
        // `Locale.current.identifier` is underscore-separated ("en_US") and doesn't reliably
        // match a voice; `currentLanguageCode()` returns the properly formatted BCP-47 tag
        // ("en-US") for the device's active speech language.
        utterance.voice = AVSpeechSynthesisVoice(language: AVSpeechSynthesisVoice.currentLanguageCode())
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(utterance)
    }

    /// Ducking lasts for as long as this app's session is active, not for as long as it is
    /// making sound — so once the last queued prompt ends, the session has to be handed back or
    /// the driver's music stays quiet for the rest of the trip.
    private func releaseSessionIfIdle() {
        guard !synthesizer.isSpeaking else { return }
        sessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

/// AVSpeechSynthesizerDelegate needs an NSObject; kept apart so the service stays a plain
/// `@Observable` class.
private final class SpeechDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onUtteranceEnded: (@Sendable () -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onUtteranceEnded?()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onUtteranceEnded?()
    }
}
