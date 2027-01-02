import AVFoundation
import SwiftUI

/// How trips start and what they say and show: route options, the voice, the driving screen,
/// camera and toll alerts, units, and parking. Each row is the default for every trip; the
/// speaker button and Options menu on a trip still change it for that trip only.
struct NavigationSettingsView: View {
    @AppStorage(Preferences.preferredTravelModeKey) private var preferredTravelMode = DirectionsViewModel.Mode.automobile.rawValue
    @AppStorage(Preferences.avoidTollsKey) private var avoidTolls = false
    @AppStorage(Preferences.avoidHighwaysKey) private var avoidHighways = false

    @AppStorage(Preferences.voiceMutedKey) private var voiceMuted = false
    @AppStorage(Preferences.voiceVolumeKey) private var voiceVolume = VoiceVolume.normal.rawValue
    @AppStorage(Preferences.voiceIdentifierKey) private var voiceIdentifier = ""
    @AppStorage(Preferences.pausesSpokenAudioKey) private var pausesSpokenAudio = true

    @AppStorage(Preferences.showsSpeedLimitKey) private var showsSpeedLimit = true
    @AppStorage(Preferences.laneGuidanceKey) private var laneGuidance = true
    @AppStorage(Preferences.autoZoomKey) private var autoZoom = true
    @AppStorage(Preferences.navigationNorthUpKey) private var navigationNorthUp = false
    @AppStorage(Preferences.keepsScreenAwakeKey) private var keepsScreenAwake = true

    @AppStorage(Preferences.speedCameraAlertsKey) private var speedCameraAlerts = true
    @AppStorage(Preferences.tollAlertsKey) private var tollAlerts = true
    @AppStorage(Preferences.liveCamerasKey) private var showsLiveCameras = false

    @AppStorage(Preferences.distanceUnitKey) private var distanceUnit = DistanceUnit.automatic.rawValue
    @AppStorage(Preferences.temperatureUnitKey) private var temperatureUnit = TemperatureUnit.automatic.rawValue

    @AppStorage(ParkedCarStore.rememberParkingKey) private var rememberParking = true
    private let parkedCar = ParkedCarStore.shared

    @State private var preview = VoicePreview()
    @State private var warningRegion = CameraWarningRegion.shared

    static let driverAlertsHeader = "Driver Alerts"

    /// The Driver Alerts footer, a paragraph per entry. Where camera warnings are illegal
    /// (`CameraWarningLaw`) it says why the Speed Cameras switch is missing.
    static func driverAlertsFooter(enforcementAllowed: Bool, banConfirmed: Bool = true) -> [String] {
        let what = enforcementAllowed
            ? "Warnings for speed cameras, red-light cameras and tolls appear on the map as you approach them, and are spoken when Voice Guidance is on. Coverage varies. Live traffic cameras appear on the map only."
            : banConfirmed
            ? "Speed camera and speed trap warnings are off here, because the law where you're driving forbids them. Toll warnings appear on the map as you approach, and are spoken when Voice Guidance is on. Live traffic cameras appear on the map only."
            : "Speed camera and speed trap warnings are paused until Kova Maps can confirm which country you're in, because some countries nearby forbid them. Toll warnings appear on the map as you approach, and are spoken when Voice Guidance is on. Live traffic cameras appear on the map only."
        return [
            what,
            "Your iPhone matches your location against nearby cameras and tolls. To find them, Kova Maps sends the surrounding area, a few kilometers across, to OpenStreetMap's Overpass servers and to Kova's server. Map and routing services may receive your precise location. You can get alerts without filing a report.",
        ]
    }

    var body: some View {
        Form {
            Section {
                Picker("Preferred Travel", selection: $preferredTravelMode) {
                    ForEach(DirectionsViewModel.Mode.preferable, id: \.rawValue) { mode in
                        Label(mode.label, systemImage: mode.symbolName).tag(mode.rawValue)
                    }
                }
                Toggle("Avoid Tolls", isOn: $avoidTolls)
                Toggle("Avoid Highways", isOn: $avoidHighways)
            } header: {
                Text("Directions")
            } footer: {
                Text("Which way the directions card opens, and the roads every drive starts out avoiding. The Avoid menu on a route changes them too.")
            }

            Section {
                Toggle("Voice Guidance", isOn: Binding(get: { !voiceMuted }, set: { voiceMuted = !$0 }))
                    .accessibilityIdentifier("voiceGuidanceToggle")
                Group {
                    Picker("Volume", selection: $voiceVolume) {
                        ForEach(VoiceVolume.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    NavigationLink {
                        VoicePickerView(selection: $voiceIdentifier, preview: preview)
                    } label: {
                        LabeledContent("Voice", value: VoicePickerView.name(for: voiceIdentifier))
                    }
                    Toggle("Pause Spoken Audio", isOn: $pausesSpokenAudio)
                    Button("Play Sample", systemImage: "play.circle") { preview.speak() }
                        .tint(.settingsAction)
                        .disabled(!VoicePreview.isAvailable)
                        .tint(.settingsAction)
                }
                // Left open with Voice Guidance off: a trip's speaker button can still turn the
                // voice on, and it speaks with the voice and volume chosen here.
            } header: {
                Text("Voice")
            } footer: {
                Text("Music is turned down under each prompt. Pause Spoken Audio also pauses podcasts and audiobooks until the prompt ends. Volume is relative to your phone's volume; use its volume buttons during a prompt for louder. Voice Guidance sets how each trip starts; during a trip, use its speaker button. Samples play when no trip is under way.")
            }

            Section {
                Toggle("Speed Limit", isOn: $showsSpeedLimit)
                Toggle("Lane Guidance", isOn: $laneGuidance)
                Toggle("Auto-Zoom", isOn: $autoZoom)
                Toggle("Keep Map North Up", isOn: $navigationNorthUp)
                Toggle("Keep Screen Awake", isOn: $keepsScreenAwake)
            } header: {
                Text("While Driving")
            } footer: {
                Text("Auto-Zoom pulls the map back as you speed up and in as a turn nears; off, it holds one distance. Speed Limit, Lane Guidance and Auto-Zoom apply in CarPlay too.")
            }

            Section {
                // Hidden only once the geocoder confirms a country where warning of cameras is
                // illegal (the stored choice comes back across the border). While the country is
                // only guessed from the rough outlines it stays, so it never vanishes under a tap.
                if !warningRegion.countryConfirmedBanned {
                    Toggle(isOn: $speedCameraAlerts) {
                        Label("Speed Cameras", systemImage: "camera.fill")
                    }
                    .accessibilityIdentifier("speedCameraAlertsToggle")
                }
                Toggle(isOn: $tollAlerts) {
                    Label("Tolls", systemImage: "dollarsign.circle.fill")
                }
                Toggle(isOn: $showsLiveCameras) {
                    Label("Live Cameras on Map", systemImage: "video.fill")
                }
                .accessibilityIdentifier("liveCamerasSettingToggle")
            } header: {
                Text(Self.driverAlertsHeader)
                    .accessibilityIdentifier("driverAlertsHeader")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Self.driverAlertsFooter(enforcementAllowed: warningRegion.allowsEnforcementWarnings,
                                                    banConfirmed: warningRegion.countryConfirmedBanned), id: \.self) {
                        Text($0)
                    }
                }
            }

            Section {
                Picker("Distances", selection: $distanceUnit) {
                    ForEach(DistanceUnit.allCases) { Text($0.title).tag($0.rawValue) }
                }
                .accessibilityIdentifier("distanceUnitPicker")
                Picker("Temperature", selection: $temperatureUnit) {
                    ForEach(TemperatureUnit.allCases) { Text($0.title).tag($0.rawValue) }
                }
            } header: {
                Text("Units")
            } footer: {
                Text("Automatic follows your phone's region: miles and mph in the US, kilometers and km/h elsewhere.")
            }

            Section {
                Toggle("Remember Where I Park", isOn: $rememberParking)
                if let car = parkedCar.parkedCar {
                    Button(role: .destructive) { parkedCar.forget() } label: {
                        LabeledContent("Forget Parked Car", value: car.parkedText)
                    }
                }
            } header: {
                Text("Parking")
            } footer: {
                Text("When a drive ends, Kova Maps pins where you parked so you can walk back to it.")
            }
        }
        .navigationTitle("Navigation & Voice")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { preview.stop() }
    }
}

/// Speaks a sample prompt with the voice, volume and audio choices as they stand, on its own
/// synthesizer so a trip's queue is never cut off. The audio session is handed back when the
/// sample ends or is cut short, as the trip's voice does, so music comes back up; never while a
/// trip is under way, since the trip's voice shares the session and hands it back itself.
@MainActor
final class VoicePreview: NSObject, AVSpeechSynthesizerDelegate {
    /// Made on the first sample, not with the page: `@State` builds a VoicePreview each time
    /// the page's view is rebuilt and keeps only the first.
    private var madeSynthesizer: AVSpeechSynthesizer?
    private var synthesizer: AVSpeechSynthesizer {
        if let madeSynthesizer { return madeSynthesizer }
        let made = AVSpeechSynthesizer()
        made.delegate = self
        madeSynthesizer = made
        return made
    }
    private var isSpeaking: Bool { madeSynthesizer?.isSpeaking ?? false }
    /// Session calls can block, so they stay off the main thread, in order.
    private let sessionQueue = VoiceGuidanceService.audioSessionQueue
    private var holdsSession = false
    /// Bumped by each tap and by `stop()`, so a sample asked for and then abandoned never plays.
    private var generation = 0
    /// Between a tap and the sample starting, while the session is being set up. The cancel of
    /// the sample it replaces must not hand the session back in that gap.
    private var isStarting = false

    /// The sample playing now, if any, so trip guidance can silence it (see `cutOff()`).
    private static weak var active: VoicePreview?

    /// Called by the trip's voice before each prompt: a sample still playing, or about to start,
    /// stops at once and leaves the audio session to the trip.
    /// `handingOver`: a trip prompt is about to speak and takes the session as it is. Otherwise
    /// (a trip starting muted, say) the sample hands the session back itself, or music would
    /// stay ducked: its own cancel skips that once a trip is under way.
    static func cutOff(handingOver: Bool = true) {
        guard let active, active.holdsSession || active.isStarting || active.isSpeaking else { return }
        active.generation += 1
        active.isStarting = false
        let held = active.holdsSession
        active.holdsSession = false
        active.madeSynthesizer?.stopSpeaking(at: .immediate)
        if held, !handingOver {
            active.sessionQueue.async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    static var sampleText: String {
        "In \(Units.spokenDistance(meters: 150)), turn right onto Main Street."
    }

    /// Not during a trip: the sample would talk over a turn and fight the trip's voice for the
    /// shared audio session.
    static var isAvailable: Bool { !NavigationViewModel.shared.isActive }

    func speak() {
        guard Self.isAvailable else { return }
        synthesizer.stopSpeaking(at: .immediate)
        let options = VoiceGuidanceService.sessionOptions(pausesSpokenAudio: Preferences.pausesSpokenAudio())
        holdsSession = true
        isStarting = true
        Self.active = self
        generation += 1
        let asked = generation
        // Spoken only once the session is set up, so the first sample ducks music instead of
        // starting under the default category, which would stop it.
        sessionQueue.async { [weak self] in
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .voicePrompt, options: options)
            try? session.setActive(true)
            DispatchQueue.main.async {
                guard let self, self.generation == asked else { return }
                self.isStarting = false
                guard Self.isAvailable else { self.release(); return }
                self.synthesizer.speak(VoiceGuidanceService.utterance(for: Self.sampleText))
            }
        }
    }

    /// Leaving the page. The cancel arrives through `didCancel`, which releases the session.
    func stop() {
        generation += 1
        isStarting = false
        if isSpeaking {
            madeSynthesizer?.stopSpeaking(at: .immediate)
        } else {
            release()
        }
    }

    private func release() {
        guard holdsSession else { return }
        holdsSession = false
        guard !NavigationViewModel.shared.isActive else { return }
        sessionQueue.async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseIfIdle() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.releaseIfIdle() }
    }

    /// A sample replaced by the next one (another voice tapped) cancels the first: only the
    /// last one to end hands the session back.
    private func releaseIfIdle() {
        guard !isSpeaking, !isStarting else { return }
        release()
    }
}

/// The voices installed for the phone's speech language, best quality first. Enhanced and
/// Premium voices are downloaded in the Settings app (Accessibility → Spoken Content → Voices).
struct VoicePickerView: View {
    @Binding var selection: String
    let preview: VoicePreview

    /// Listed once: `speechVoices()` walks every installed voice and is slow to call per render.
    @State private var voices: [AVSpeechSynthesisVoice] = []

    var body: some View {
        List {
            Section {
                row(title: "Automatic", detail: "Your phone's voice for its language", id: "",
                    isSelected: Self.name(for: selection) == "Automatic" && !voices.contains { $0.identifier == selection })
                ForEach(voices, id: \.identifier) { voice in
                    row(title: voice.name, detail: Self.detail(for: voice), id: voice.identifier,
                        isSelected: selection == voice.identifier)
                }
            } footer: {
                Text("More natural Enhanced and Premium voices can be downloaded in the Settings app under Accessibility → Spoken Content → Voices.")
            }
        }
        .navigationTitle("Voice")
        .navigationBarTitleDisplayMode(.inline)
        .task { if voices.isEmpty { voices = Self.availableVoices() } }
        .onDisappear { preview.stop() }
    }

    private func row(title: String, detail: String, id: String, isSelected: Bool) -> some View {
        Button {
            selection = id
            preview.speak()
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    // `Color.primary`/`Color.secondary`, not `.primary`/`.secondary`: inside a
                    // Button those resolve against the tint and the rows read as faint teal.
                    Text(title).foregroundStyle(Color.primary)
                    Text(detail).font(.caption).foregroundStyle(Color.secondary)
                }
                Spacer()
                if isSelected {
                    Image(systemName: "checkmark").foregroundStyle(Color.settingsAction).accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        // Names in the label colour, as Settings' own voice lists draw them, not the link tint.
        .foregroundStyle(Color.primary)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    static func availableVoices(language: String = AVSpeechSynthesisVoice.currentLanguageCode()) -> [AVSpeechSynthesisVoice] {
        // Same language by its code, not a text prefix: "fi" must not match "fil" (Filipino).
        AVSpeechSynthesisVoice.speechVoices()
            .filter { VoiceGuidanceService.sameLanguage($0.language, language) && !$0.voiceTraits.contains(.isNoveltyVoice) }
            .sorted { ($0.quality.rawValue, $1.name) > ($1.quality.rawValue, $0.name) }
    }

    static func detail(for voice: AVSpeechSynthesisVoice) -> String {
        let region = Locale.current.localizedString(forIdentifier: voice.language) ?? voice.language
        switch voice.quality {
        case .premium: return "\(region) · Premium"
        case .enhanced: return "\(region) · Enhanced"
        default: return region
        }
    }

    /// What trips will actually speak in: "Automatic" when the stored voice is gone or is for
    /// another language than the phone's now (see `VoiceGuidanceService.voice`).
    static func name(for identifier: String) -> String {
        guard !identifier.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: identifier),
              VoiceGuidanceService.sameLanguage(voice.language, AVSpeechSynthesisVoice.currentLanguageCode())
        else { return "Automatic" }
        return voice.name
    }
}
