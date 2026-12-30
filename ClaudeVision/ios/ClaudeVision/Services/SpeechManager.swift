import Foundation
import Speech
import AVFoundation

/// The audio tap runs off the main actor. Detach the request before ending it,
/// so preview audio cannot race an append into a closing recognition task.
private final class RecognitionInput {
    private let lock = NSLock()
    private var request: SFSpeechAudioBufferRecognitionRequest?

    func setRequest(_ next: SFSpeechAudioBufferRecognitionRequest?) {
        lock.lock()
        request = next
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        guard lock.try() else { return }
        defer { lock.unlock() }
        request?.append(buffer)
    }
}

// MARK: - Speech Manager

@MainActor
class SpeechManager: NSObject, ObservableObject {
    // STT state
    @Published var transcribedText: String = ""
    @Published var isListening: Bool = false
    @Published private(set) var isSpeaking: Bool = false

    // STT
    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionLanguage: SpeechLanguage?
    private let input = RecognitionInput()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest? {
        didSet { input.setRequest(recognitionRequest) }
    }
    private var recognitionTask: SFSpeechRecognitionTask?
    private var audioEngine = AVAudioEngine()

    private let appleSynthesizer = AVSpeechSynthesizer()
    private var characterEngine: CharacterVoiceEngine?
    @Published private(set) var voiceNotice: String?
    private var activeUtterance: AVSpeechUtterance?
    @Published private(set) var isPreviewing = false
    var onPreviewFinished: (() -> Void)?
    private var contextualStrings: [String] = []

    // Pause detection
    private var silenceTimer: Timer?
    private var pauseThreshold: TimeInterval = 2.0
    var onSpeechPause: ((String) -> Void)?
    var onSpeechFinished: (() -> Void)?
    /// Recognition stopped by itself (error/timeout), not because speech was handled.
    var onRecognitionEnded: (() -> Void)?

    override init() {
        super.init()
        appleSynthesizer.delegate = self
    }

    // MARK: - Authorization

    func requestAuthorization() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        return status == .authorized
    }

    // MARK: - STT (prefer on-device when supported)

    // The mic (audio engine + tap) stays on the whole time the app is connected; only the
    // recognition request starts and stops. While the phone is locked, iOS lets an app keep
    // recording but often refuses to start recording again, so the mic must never go off
    // between requests. While the reply is playing, buffers are simply dropped.
    private var micRunning = false
    private var engineObserver: NSObjectProtocol?

    /// What was heard before Apple's recognizer ended or finalized mid-request. Kept so a
    /// request isn't cut off: only a real pause (pauseThreshold of silence) ends it.
    private var carried = ""

    enum RecognitionError: Error { case unsupportedLanguage }

    func startListening(language: SpeechLanguage, wakeWord: String) throws {
        guard !isPreviewing else { return }
        if isSpeaking { stopSpeaking() }
        stopListening()
        if recognitionLanguage != language || speechRecognizer == nil {
            speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue))
            recognitionLanguage = language
        }
        guard speechRecognizer != nil else { throw RecognitionError.unsupportedLanguage }
        contextualStrings = language.recognitionHints(for: wakeWord)
        if !micRunning || !audioEngine.isRunning { try startMic() }
        beginRecognition()
        isListening = true
        transcribedText = ""
    }

    private func beginRecognition() {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.contextualStrings = contextualStrings
        if speechRecognizer?.supportsOnDeviceRecognition == true {
            request.requiresOnDeviceRecognition = true
        }
        recognitionRequest = request

        recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.recognitionRequest === request else { return }
                if let result {
                    let heard = result.bestTranscription.formattedString
                    if self.transcribedText.isEmpty && !heard.isEmpty {
                        print("[Speech] Hearing: \"\(heard.prefix(40))\"")
                    }
                    self.transcribedText = [self.carried, heard].filter { !$0.isEmpty }.joined(separator: " ")
                    if !heard.isEmpty { self.resetSilenceTimer() }
                    if result.isFinal { self.continueAfterRecognizerStopped(reason: "final") }
                    return
                }
                if let error {
                    let ns = error as NSError
                    print("[Speech] Recognition ended: \(ns.domain) \(ns.code)")
                    if !self.transcribedText.trimmingCharacters(in: .whitespaces).isEmpty {
                        // Mid-request: keep what was said and keep listening.
                        self.continueAfterRecognizerStopped(reason: "error \(ns.code)")
                    } else {
                        // Apple ends recognition on its own after silence ("no speech").
                        // Tell the owner so it restarts while waiting for the wake word.
                        self.stopListening()
                        self.onRecognitionEnded?()
                    }
                }
            }
        }
    }

    /// Apple's recognizer finished a segment or stopped while the user may still be talking.
    /// Keep the words so far, start a fresh recognition on the same (still running) mic, and
    /// leave the silence timer running: the request ends only after a real pause.
    private func continueAfterRecognizerStopped(reason: String) {
        carried = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        endRecognition()
        print("[Speech] Recognizer \(reason) mid-request; continuing (\(carried.count) chars kept)")
        beginRecognition()
        if silenceTimer == nil { resetSilenceTimer() }
    }

    /// Turn the mic on: audio session, engine, and a tap that feeds whichever request is current.
    private func startMic() throws {
        stopMic()
        try? AudioSessionManager.shared.configureForVoiceChat()
        audioEngine.reset()

        let inputNode = audioEngine.inputNode
        // The node's actual format follows the route (iPhone mic 48 kHz, glasses HFP 16 kHz).
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        guard recordingFormat.channelCount > 0, recordingFormat.sampleRate > 0 else {
            throw NSError(domain: "SpeechManager", code: -1,
                         userInfo: [NSLocalizedDescriptionKey: "Audio input not ready — try again"])
        }
        inputNode.installTap(onBus: 0, bufferSize: 4096, format: recordingFormat) { [input] buffer, _ in
            input.append(buffer)
        }
        audioEngine.prepare()
        try audioEngine.start()
        micRunning = true
        watchEngine()
        print("[Speech] Mic on (\(recordingFormat.sampleRate) Hz)")
    }

    private func stopMic() {
        if micRunning || audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        micRunning = false
    }

    /// The engine stops itself when the audio route changes (glasses reconnect etc.).
    /// Bring the mic straight back so it's never off for long.
    private func watchEngine() {
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                print("[Speech] Audio route changed; restarting mic")
                self.micRunning = false
                do { try self.startMic() } catch { print("[Speech] Mic restart after route change failed: \(error.localizedDescription)") }
            }
        }
    }

    /// Throw away the audio engine and make a new one (last resort when the mic won't start).
    func rebuildAudioEngine() {
        stopListening()
        stopMic()
        audioEngine = AVAudioEngine()
        try? AVAudioSession.sharedInstance().setActive(true)
        print("[Speech] Rebuilt audio engine")
    }

    /// Stop recognizing. The mic itself keeps running (see above).
    func stopListening() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        carried = ""
        endRecognition()
        isListening = false
    }

    /// Fully turn the mic off (disconnect, audio interruption).
    func shutdownMic() {
        stopListening()
        stopMic()
    }

    private func endRecognition() {
        let previous = recognitionRequest
        recognitionRequest = nil
        previous?.endAudio()
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: pauseThreshold, repeats: false) { [weak self] timer in
            Task { @MainActor in
                guard let self, self.silenceTimer === timer, self.isListening, !self.isPreviewing else { return }
                self.handleSpeechPause()
            }
        }
    }

    private func handleSpeechPause() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    // MARK: - TTS

    func speak(_ text: String, preferences: SpeechPreferences) {
        stopListening()
        if isSpeaking { stopSpeaking() }
        let utterance = preferences.utterance(for: text)
        activeUtterance = utterance
        isSpeaking = true
        voiceNotice = nil
        guard preferences.profile.usesEffects else {
            appleSynthesizer.speak(utterance)
            return
        }

        // Keep the original utterance for native fallback and callback identity.
        // Bound queued audio for long answers without truncating their text.
        guard text.utf8.count <= 1200, utterance.voice != nil,
              let source = utterance.copy() as? AVSpeechUtterance else {
            voiceNotice = "Last playback used direct Apple speech."
            appleSynthesizer.speak(utterance)
            return
        }
        let engine = CharacterVoiceEngine(profile: preferences.profile)
        characterEngine = engine
        engine.play(source) { [weak self] result in
            guard let self, self.activeUtterance === utterance else { return }
            self.characterEngine = nil
            switch result {
            case .unavailable:
                self.voiceNotice = "Effects unavailable for the last playback. Used direct Apple speech."
                self.appleSynthesizer.speak(utterance)
            case .interrupted:
                self.voiceNotice = "Playback interrupted. Check the audio route and preview again."
                self.playbackEnded(utterance)
            case .finished:
                self.playbackEnded(utterance)
            }
        }
    }

    func preview(_ preferences: SpeechPreferences) {
        guard !isSpeaking else { return }
        isPreviewing = true
        transcribedText = ""
        speak(preferences.spokenLanguage.sample, preferences: preferences)
    }

    func stopPreview() {
        guard isPreviewing, let utterance = activeUtterance else { return }
        characterEngine?.stop()
        characterEngine = nil
        appleSynthesizer.stopSpeaking(at: .immediate)
        playbackEnded(utterance)
    }

    /// Short two-note tone: rising = "I'm listening", falling = "stopped listening".
    private var earconPlayer: AVAudioPlayer?
    func playEarcon(up: Bool = true) {
        playTones(up ? [660.0, 990.0] : [990.0, 660.0], duration: 0.09, gap: 0)
    }

    /// "Got it, working on it": two quick taps at one pitch, after you stop talking and the request is sent.
    func playSentEarcon() {
        playTones([1175.0, 1175.0], duration: 0.05, gap: 0.06)
    }

    private func playTones(_ freqs: [Double], duration dur: Double, gap: Double) {
        let rate = 16000
        var pcm = [Int16]()
        for (k, f) in freqs.enumerated() {
            if k > 0 && gap > 0 { pcm.append(contentsOf: [Int16](repeating: 0, count: Int(Double(rate) * gap))) }
            let n = Int(Double(rate) * dur)
            for i in 0..<n {
                let env = min(1, Double(min(i, n - i)) / 160)
                pcm.append(Int16(sin(2 * .pi * f * Double(i) / Double(rate)) * 9000 * env))
            }
        }
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(UInt32(36 + pcm.count * 2)); d.append(contentsOf: Array("WAVEfmt ".utf8))
        u32(16); u16(1); u16(1); u32(UInt32(rate)); u32(UInt32(rate * 2)); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(UInt32(pcm.count * 2))
        pcm.withUnsafeBytes { d.append(contentsOf: $0) }
        earconPlayer = try? AVAudioPlayer(data: d)
        earconPlayer?.volume = 0.6
        earconPlayer?.play()
    }

    /// Disconnects and interruptions must cancel pending preview resumption too.
    func stopSpeaking() {
        activeUtterance = nil
        characterEngine?.stop()
        characterEngine = nil
        appleSynthesizer.stopSpeaking(at: .immediate)
        isPreviewing = false
        isSpeaking = false
    }

    private func playbackEnded(_ utterance: AVSpeechUtterance) {
        guard activeUtterance === utterance else { return }
        if isPreviewing {
            // Drop the tail of Bluetooth playback and the last mic tap buffer.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.activeUtterance === utterance else { return }
                self.activeUtterance = nil
                self.isPreviewing = false
                self.isSpeaking = false
                self.onPreviewFinished?()
            }
        } else {
            activeUtterance = nil
            isSpeaking = false
            onSpeechFinished?()
        }
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }
}

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.playbackEnded(utterance) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.playbackEnded(utterance) }
    }
}
