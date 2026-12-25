import AVFoundation
import Observation
@preconcurrency import Speech

struct SpeechSession {
    private(set) var id: UUID?

    mutating func begin() -> UUID? {
        guard id == nil else { return nil }
        let token = UUID()
        id = token
        return token
    }

    mutating func finish(_ token: UUID) {
        if id == token { id = nil }
    }

    static func usable(rate: Double, channels: UInt32) -> Bool {
        rate.isFinite && rate > 0 && channels > 0
    }
}

@Observable
@MainActor
final class SpeechRecognitionService {
    private(set) var isRecording = false
    private(set) var transcript = ""
    private(set) var errorMessage: String?

    /// Made for the first recording. `stop` never makes them: it only goes this far after one began.
    @ObservationIgnored private lazy var recognizer = SFSpeechRecognizer(locale: .current) ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    @ObservationIgnored private lazy var audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    var isSessionActive: Bool { session.id != nil }

    private var session = SpeechSession()
    private var installedTap = false

    private var authorization: Task<Void, Never>?

    @discardableResult
    func start(speech: @escaping @MainActor () async -> Bool = requestSpeechAuthorization,
               microphone: @escaping @MainActor () async -> Bool = requestMicrophoneAuthorization) -> Task<Void, Never>? {
        guard let token = session.begin() else { return nil }
        let pending = Task { await authorizeAndRecord(token, speech: speech, microphone: microphone) }
        authorization = pending
        return pending
    }

    private func authorizeAndRecord(_ token: UUID, speech: () async -> Bool, microphone: () async -> Bool) async {
        guard session.id == token, !Task.isCancelled else { return }
        defer { if !isRecording { session.finish(token) } }
        errorMessage = nil

        let speechAuthorized = await speech()
        guard session.id == token, !Task.isCancelled else { return }
        guard speechAuthorized else {
            errorMessage = "Speech recognition isn't authorized."
            return
        }

        let micAuthorized = await microphone()
        guard session.id == token, !Task.isCancelled else { return }
        guard micAuthorized else {
            errorMessage = "Microphone access isn't authorized."
            return
        }

        guard let recognizer, recognizer.isAvailable else {
            errorMessage = "Speech recognition isn't available right now."
            return
        }

        let audioSession = AVAudioSession.sharedInstance()
        do {
            try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            errorMessage = "Couldn't start the audio session."
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.request = request

        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        guard SpeechSession.usable(rate: recordingFormat.sampleRate, channels: recordingFormat.channelCount) else {
            errorMessage = "Microphone input is unavailable."
            stop()
            return
        }
        installedTap = true
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { @Sendable buffer, _ in
            request.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            errorMessage = "Couldn't start the audio engine."
            stop()
            return
        }

        transcript = ""
        isRecording = true

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.session.id == token else { return }
                if let result {
                    self.transcript = result.bestTranscription.formattedString
                }
                if error != nil || (result?.isFinal ?? false) {
                    self.stop()
                }
            }
        }
    }

    func stop() {
        authorization?.cancel()
        authorization = nil
        guard let token = session.id else { return }
        session.finish(token)
        guard request != nil else { return }
        audioEngine.stop()
        if installedTap {
            audioEngine.inputNode.removeTap(onBus: 0)
            installedTap = false
        }
        request?.endAudio()
        task?.cancel()
        task = nil
        request = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private static func requestSpeechAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private static func requestMicrophoneAuthorization() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}
