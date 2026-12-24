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
            if isMuted { stop() }
            // The speaker button during a trip is that trip's choice: not undone by the reread.
            // Written to the trip's one mute state at once, not on the next render, so the other
            // screen's voice reads it right away (see `speak`).
            if NavigationViewModel.shared.isActive {
                trip = NavigationViewModel.shared.tripGeneration
                if CarScreen.shared.isVoiceMuted != isMuted { CarScreen.shared.isVoiceMuted = isMuted }
            }
        }
    }

    func resetToPreference() {
        isMuted = UserDefaults.standard.bool(forKey: Preferences.voiceMutedKey)
        trip = NavigationViewModel.shared.tripGeneration
    }

    /// Takes the running trip's mute as it stands (`CarScreen.isVoiceMuted`, set from the
    /// setting when the trip started), not the setting: a speaker tap on the other screen
    /// since then is kept.
    func adoptTripMute() {
        isMuted = CarScreen.shared.isVoiceMuted
        trip = NavigationViewModel.shared.tripGeneration
    }

    /// The trip the mute state was last taken for. A new trip's first prompt reads the trip's
    /// mute again, whichever screen started it (that trip's start set it from the setting):
    /// CarPlay's start announced the first step before the phone's trip observer had caught up,
    /// so a Voice Guidance change made in Settings with the car connected was missed.
    @ObservationIgnored private var trip: Int?

    /// Only the first prompt is handed to AVSpeechSynthesizer. Its built-in queue can
    /// only be stopped wholesale, which would lose turns behind an enforcement warning.
    struct PromptQueue {
        private var prompts: [(utterance: AVSpeechUtterance, isEnforcement: Bool)] = []
        var current: AVSpeechUtterance? { prompts.first?.utterance }

        mutating func append(_ utterance: AVSpeechUtterance, isEnforcement: Bool) {
            prompts.append((utterance, isEnforcement))
        }

        /// A cancellation callback for a prompt already removed mustn't advance the next one.
        mutating func finish(_ id: ObjectIdentifier) -> Bool {
            guard let current, ObjectIdentifier(current) == id else { return false }
            prompts.removeFirst()
            return true
        }

        /// Returns whether the synthesizer itself needs stopping.
        mutating func dropEnforcement() -> Bool {
            let interrupt = prompts.first?.isEnforcement == true
            prompts.removeAll { $0.isEnforcement }
            return interrupt
        }
    }

    @ObservationIgnored private var queue = PromptQueue()
    @ObservationIgnored nonisolated(unsafe) private var gateObserver: NSObjectProtocol?
    /// Made for the first prompt spoken, so a launch or a muted trip never starts the speech system.
    /// Everything that stops it first checks a prompt was queued.
    @ObservationIgnored private lazy var synthesizer = {
        let made = AVSpeechSynthesizer()
        made.delegate = speechDelegate
        return made
    }()
    @ObservationIgnored private let speechDelegate = SpeechDelegate()
    /// Every audio-session call goes through this one queue: `setActive` can block (so it stays
    /// off the main thread), and a serial queue keeps "activate for the next prompt" strictly
    /// after "deactivate for the last one" when prompts come back to back.
    @ObservationIgnored private let sessionQueue = VoiceGuidanceService.audioSessionQueue
    /// The one queue for every audio-session call in the app, trip voice and Settings' sample
    /// alike, so a sample's hand-back can never land after a trip prompt's activation.
    nonisolated static let audioSessionQueue = DispatchQueue(label: "app.kova.voice-session", qos: .userInitiated)
    var alertsOnly = false

    init() {
        speechDelegate.onUtteranceEnded = { [weak self] id in
            Task { @MainActor in
                guard let self, self.queue.finish(id) else { return }
                self.speakNext()
            }
        }
        gateObserver = NotificationCenter.default.addObserver(forName: CameraWarningRegion.gateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !CameraWarningRegion.enforcementWarningsAllowedNow,
                      self.queue.dropEnforcement() else { return }
                self.synthesizer.stopSpeaking(at: .immediate)
                self.speakNext()
            }
        }
        // Made mid-trip (CarPlay reconnecting, the phone's map opened for the first time): it
        // takes over the trip's mute as it stands (`CarScreen.isVoiceMuted`, kept in step by
        // both screens), not the setting, and that trip counts as already read.
        if NavigationViewModel.shared.isActive {
            isMuted = CarScreen.shared.isVoiceMuted
            trip = NavigationViewModel.shared.tripGeneration
        }
        observeTripMute()
    }

    /// The other screen's speaker taps reach this voice, and the icon drawn from it, as they
    /// happen. A render-time `onChange` compared against what the screen last drew, so a mute
    /// and unmute on the car between two phone renders left the phone's icon showing muted.
    private func observeTripMute() {
        withObservationTracking {
            _ = CarScreen.shared.isVoiceMuted
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.isMuted != CarScreen.shared.isVoiceMuted { self.isMuted = CarScreen.shared.isVoiceMuted }
                self.observeTripMute()
            }
        }
    }

    deinit {
        if let gateObserver { NotificationCenter.default.removeObserver(gateObserver) }
    }

    func stop() {
        guard queue.current != nil else { return }
        queue = PromptQueue()
        synthesizer.stopSpeaking(at: .immediate)
        releaseSession()
    }

    func speak(_ text: String, isAlert: Bool = false, isEnforcement: Bool = false) {
        guard !isEnforcement || CameraWarningRegion.enforcementWarningsAllowedNow else { return }
        // Switched off from Kova Tower: nothing is spoken; the banner and the map carry on.
        guard RemoteFlags.allows(.voiceGuidance) else { return }
        if NavigationViewModel.shared.isActive {
            if trip != NavigationViewModel.shared.tripGeneration {
                adoptTripMute()
            } else if isMuted != CarScreen.shared.isVoiceMuted {
                // The trip's mute as the other screen last set it, read here rather than waiting
                // for this screen to render: a backgrounded phone still owns the prompts.
                isMuted = CarScreen.shared.isVoiceMuted
            }
        }
        let speaks = !isMuted && (!alertsOnly || isAlert)
        // A Settings voice sample never talks over a real prompt, muted or not.
        VoicePreview.cutOff(handingOver: speaks)
        guard speaks else { return }
        let idle = queue.current == nil
        queue.append(Self.utterance(for: text), isEnforcement: isEnforcement)
        if idle { speakNext() }
    }

    @ObservationIgnored private var pendingSpeech = UUID()

    private func speakNext() {
        guard let utterance = queue.current else { releaseSession(); return }
        let options = Self.sessionOptions(pausesSpokenAudio: Preferences.pausesSpokenAudio())
        // The queue may be busy releasing a previous prompt. Never speak before
        // activation returns, or resurrect a prompt cancelled while waiting.
        let id = ObjectIdentifier(utterance)
        let token = UUID()
        pendingSpeech = token
        sessionQueue.async { [weak self] in
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .voicePrompt, options: options)
            try? session.setActive(true)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingSpeech == token,
                      let current = self.queue.current, ObjectIdentifier(current) == id else { return }
                self.synthesizer.speak(current)
            }
        }
    }

    /// Music is always ducked under a prompt. Spoken audio (podcasts, audiobooks) is paused
    /// rather than talked over, as Apple Maps does, unless that's switched off in Settings.
    nonisolated static func sessionOptions(pausesSpokenAudio: Bool) -> AVAudioSession.CategoryOptions {
        pausesSpokenAudio ? [.duckOthers, .interruptSpokenAudioAndMixWithOthers] : [.duckOthers]
    }

    /// A prompt in the chosen voice at the chosen volume. Also what Settings' preview speaks.
    static func utterance(for text: String, defaults: UserDefaults = .standard) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice(defaults)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        utterance.volume = Preferences.voiceVolume(defaults).utteranceVolume
        return utterance
    }

    /// The voice picked in Settings while it's still installed and speaks the phone's language
    /// (a phone switched to Spanish shouldn't read Spanish street names in an English voice), else
    /// the phone's voice for its speech language. `Locale.current.identifier` is
    /// underscore-separated ("en_US") and doesn't reliably match a voice; `currentLanguageCode()`
    /// is the BCP-47 tag ("en-US").
    static func voice(_ defaults: UserDefaults = .standard) -> AVSpeechSynthesisVoice? {
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        if let id = Preferences.voiceIdentifier(defaults), let chosen = AVSpeechSynthesisVoice(identifier: id),
           sameLanguage(chosen.language, language) {
            return chosen
        }
        return AVSpeechSynthesisVoice(language: language)
    }

    /// "en-GB" and "en-US" are both English.
    nonisolated static func sameLanguage(_ a: String, _ b: String) -> Bool {
        a.split(separator: "-").first == b.split(separator: "-").first
    }

    /// Ducking lasts for as long as this app's session is active, not for as long as it is
    /// making sound — so once the last queued prompt ends, the session has to be handed back or
    /// the driver's music stays quiet for the rest of the trip.
    private func releaseSession() {
        sessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

/// AVSpeechSynthesizerDelegate needs an NSObject; kept apart so the service stays a plain
/// `@Observable` class.
private final class SpeechDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    var onUtteranceEnded: (@Sendable (ObjectIdentifier) -> Void)?

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        onUtteranceEnded?(ObjectIdentifier(utterance))
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        onUtteranceEnded?(ObjectIdentifier(utterance))
    }
}
